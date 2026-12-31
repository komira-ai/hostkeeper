# =============================================================================
# test_net_tls.mojo -- the host's transport `HttpsTransport`, and `NetFetcher` over it, against hermetic TLS servers on
# 127.0.0.1 in the test process: the committed test CA of tests/fixtures/tls (see its README), a server on a port the kernel
# picks, one connection at a time on an I/O lane thread. Nothing leaves the machine and nothing waits on a clock: each
# server records the request head of every connection it serves, and a test reads the heads after the server has ended.
# =============================================================================
#
# The port of crates/hostkeeper-package/src/net_tls_tests.rs, with the names of its tests (`ureq` is `https`), and of the
# store rules that the Rust rows test over an in-memory transport (tests/fetch/network.rs and net_request_tests.rs) once over a
# real connection. The server is komira's `ServerTls` over a loopback listener as in hostkeeper_oidc's test_tls_getter.mojo;
# Rust's thread per connection is one job on the lane that serves a fixed number of connections in order, and its channel of
# heads is the list of what each connection read. The roots are DER (`pem_decode` of the PEM fixtures), as the Rust test gives
# them.
#
# New in the Mojo port, each over a real connection: a credential sent to its own origin and kept by a redirect inside it, a
# credential dropped by a redirect to another origin (a second server on another port is another origin), a token challenge
# answered by the same server, and that a request carries no compression.
# =============================================================================

from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_MOCK
from async_rt.reactor.socket_setup import inet_loopback_be
from async_rt.runtime.io_lane import IoTicket, IoWork, submit_blocking
from async_rt.runtime.runtime import PLACEMENT_FIXED, PerCoreAsyncRuntime
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from encoding import pem_decode
from http_core.tls import (
    ServerTls,
    TLS_OUTCOME_BLOCKED_ON_READ,
    TLS_OUTCOME_BLOCKED_ON_WRITE,
    TLS_OUTCOME_DONE,
    TlsConnection,
    tls_init,
)

from hostkeeper_package.fakes import stamp_at
from hostkeeper_package.net import CHUNK_BYTES, BufferedBody, HttpsTransport, NetFetcher, Timeouts
from hostkeeper_package.ports import Got, Limit, NetError, Request, Sink, Stop, Url
from hostkeeper_steps.fakes import FakeClock

comptime _FIXTURES = "fixtures/tls/"
# The server's waits spin on non-blocking calls; this bounds each one, so a client that never comes ends the job with an error
# instead of a hang.
comptime _SPIN_CAP = 1 << 26


def _fixture(name: String) raises -> String:
    return Path(_FIXTURES + name).read_text()


def _der_of(name: String) raises -> List[UInt8]:
    """The DER of the one certificate in the PEM fixture `name`."""
    return pem_decode(_fixture(name), "CERTIFICATE")


def _roots(name: String) raises -> List[List[UInt8]]:
    var out = List[List[UInt8]]()
    out.append(_der_of(name))
    return out^


def _noop_sink_factory() -> NoopSink:
    return NoopSink(_placeholder=UInt8(0))


def _lane(io_workers: Int = 1) raises -> PerCoreAsyncRuntime[NoopSink]:
    var rt = PerCoreAsyncRuntime[NoopSink](placement=PLACEMENT_FIXED)
    rt.attach_workers(1, _noop_sink_factory, BACKEND_MOCK)
    rt.attach_io_workers(io_workers, _noop_sink_factory, BACKEND_MOCK)
    rt.start()
    return rt^


def _accept(listener: TcpListener) raises -> Int32:
    for _ in range(_SPIN_CAP):
        var r = listener.try_accept()
        if r.is_ready():
            return Int32(r.value())
        if r.is_error():
            raise Error("test server: accept failed, errno " + String(r.value()))
    raise Error("test server: no client connected")


def _handshake(mut conn: TlsConnection) -> Bool:
    for _ in range(_SPIN_CAP):
        var outcome = conn.handshake()
        if outcome == TLS_OUTCOME_DONE:
            return True
        if outcome != TLS_OUTCOME_BLOCKED_ON_READ and outcome != TLS_OUTCOME_BLOCKED_ON_WRITE:
            return False
    return False


def _read_request_head(mut conn: TlsConnection) raises -> String:
    var got = String()
    for _ in range(_SPIN_CAP):
        if got.find("\r\n\r\n").or_else(-1) >= 0:
            return got
        var buf = List[UInt8](capacity=4096)
        var r = conn.recv(buf, 4096)
        if r[0] == TLS_OUTCOME_DONE:
            if r[1] == 0:
                raise Error("test server: the client closed before its request")
            got += String(unsafe_from_utf8=Span(buf)[0 : r[1]])
        elif r[0] != TLS_OUTCOME_BLOCKED_ON_READ:
            raise Error("test server: the request could not be read")
    raise Error("test server: the request never ended")


def _send_all(mut conn: TlsConnection, data: Span[UInt8, _]) -> Bool:
    var sent = 0
    for _ in range(_SPIN_CAP):
        if sent == len(data):
            return True
        var r = conn.send(data[sent:])
        if r[0] == TLS_OUTCOME_DONE:
            sent += r[1]
        elif r[0] != TLS_OUTCOME_BLOCKED_ON_WRITE:
            return False
    return False


def _target_of(head: String) -> String:
    """The request target of the request line of `head`."""
    var first = head.find(" ").or_else(-1)
    var second = head.find(" ", first + 1).or_else(-1)
    return String(head[byte = first + 1 : second])


def _reply(port: Int, path: String, lowered: String) -> String:
    """The raw answer of the server on `port` to a GET of `path` whose request head, in lower case, is `lowered`: a body with a
    cookie for any path, a redirect to another host for `/moved-away`, one to this server for `/moved-here`, one to this
    server over plain `http://` for `/moved-to-http`, one to `/moved-here` for `/moved-again`, one to the server on port N for
    `/to-port/N`, a challenge with a realm on another host for `/challenge`, and a challenge on this server's own origin for
    `/protected` (answered by `Bearer tok` from `/token`, which gives that token)."""
    var here = "https://127.0.0.1:" + String(port)
    var status = String("200 OK\r\nSet-Cookie: session=1\r\nContent-Length: 5")
    var body = String("hello")
    if path == "/moved-away":
        status = "302 Found\r\nLocation: https://other.example/pkg/1.tar"
    elif path == "/moved-here":
        status = "302 Found\r\nLocation: " + here + "/pkg/1.tar"
    elif path == "/moved-to-http":
        status = "302 Found\r\nLocation: http://127.0.0.1:" + String(port) + "/pkg/1.tar"
    elif path == "/moved-again":
        status = "302 Found\r\nLocation: " + here + "/moved-here"
    elif path.startswith("/to-port/"):
        status = "302 Found\r\nLocation: https://127.0.0.1:" + String(path[byte=9:]) + "/pkg/1.tar"
    elif path == "/challenge":
        status = '401 Unauthorized\r\nWWW-Authenticate: Bearer realm="https://r.example/t"'
    elif path == "/protected" and lowered.find("\r\nauthorization: bearer tok\r\n").or_else(-1) < 0:
        status = (
            '401 Unauthorized\r\nWWW-Authenticate: Bearer realm="'
            + here
            + '/token",service="s",scope="repository:app:pull"'
        )
    elif path.startswith("/token"):
        body = '{"token":"tok"}'
        status = "200 OK\r\nContent-Length: " + String(body.byte_length())
    if path.startswith("/moved") or path.startswith("/to-port/") or status.startswith("401"):
        body = ""
    return "HTTP/1.1 " + status + "\r\nConnection: close\r\n\r\n" + body


struct _Served(Copyable, Movable):
    """What the server saw on one connection."""

    var handshake_done: Bool
    var head: String

    def __init__(out self, handshake_done: Bool, head: String):
        self.handshake_done = handshake_done
        self.head = head


struct _TlsServer(IoWork):
    """Serves `connections` connections on `listener` one after another with the fixture certificate."""

    var listener: TcpListener
    var tls: ServerTls
    var connections: Int
    var port: Int
    var served: List[_Served]

    def __init__(out self, var listener: TcpListener, var tls: ServerTls, connections: Int, port: Int):
        self.listener = listener^
        self.tls = tls^
        self.connections = connections
        self.port = port
        self.served = List[_Served]()

    def run(mut self) raises:
        for _ in range(self.connections):
            var fd = _accept(self.listener)
            var socket = TcpStream(fd)
            var conn = self.tls.connection()
            conn.bind_fd(fd)
            var done = _handshake(conn)
            var head = String()
            if done:
                head = _read_request_head(conn)
                var answer = _reply(self.port, _target_of(head), head.lower())
                _ = _send_all(conn, answer.as_bytes())
                _ = conn.shutdown()
            self.served.append(_Served(done, head))
            _ = conn^
            _ = socket^


struct _Running(Movable):
    """A server that was started: the port it listens on and its job."""

    var port: Int
    var ticket: Optional[IoTicket[_TlsServer]]

    def __init__(out self, port: Int, var ticket: IoTicket[_TlsServer]):
        self.port = port
        self.ticket = Optional[IoTicket[_TlsServer]](ticket^)

    def url(self, path: String) -> String:
        return "https://127.0.0.1:" + String(self.port) + path

    def origin(self) -> String:
        return "https://127.0.0.1:" + String(self.port)


def _start(mut lane: PerCoreAsyncRuntime[NoopSink], connections: Int) raises -> _Running:
    """A TLS server on a free loopback port that serves `connections` connections."""
    var listener = TcpListener.bind(inet_loopback_be(), UInt16(0), Int32(8))
    var port = Int(listener.local_port())
    var alpn: List[String] = ["http/1.1"]
    var tls = ServerTls(_fixture("server.pem"), _fixture("server.key"), alpn)
    var sub = submit_blocking(lane.dispatcher(), _TlsServer(listener^, tls^, connections, port))
    return _Running(port, sub.take_ticket())


def _finish(var running: _Running) raises -> List[_Served]:
    """Waits for the server's job and gives what it saw on each connection."""
    var held = running.ticket.take()
    var server = held^.wait()
    return server.served.copy()


def _heads(served: List[_Served]) -> List[String]:
    """The request heads of the connections whose handshake was completed, in the order they were served."""
    var out = List[String]()
    for i in range(len(served)):
        if served[i].handshake_done:
            out.append(served[i].head.copy())
    return out^


def _header(head: String, name: String) -> Optional[String]:
    """The value of the header `name` (any case) of a request head, or none."""
    var lines = head.split("\r\n")
    for i in range(1, len(lines)):
        var line = String(lines[i])
        var colon = line.find(":").or_else(-1)
        if colon > 0 and String(line[byte=:colon]).lower() == name:
            return Optional[String](String(String(line[byte = colon + 1 :]).strip()))
    return None


def _names(head: String) -> List[String]:
    """The lower-cased header names of a request head."""
    var out = List[String]()
    var lines = head.split("\r\n")
    for i in range(1, len(lines)):
        var line = String(lines[i])
        var colon = line.find(":").or_else(-1)
        if colon > 0:
            out.append(String(line[byte=:colon]).lower())
    return out^


def _has(names: List[String], name: String) -> Bool:
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False


def _request_line(head: String) -> String:
    var end = head.find("\r\n").or_else(-1)
    return String(head[byte=:end])


def _timeouts() -> Timeouts:
    return Timeouts(UInt64(30), UInt64(60))


def _read_all(mut body: BufferedBody) raises -> String:
    var out = String()
    while True:
        var part = body.read(CHUNK_BYTES)
        if len(part) == 0:
            break
        for i in range(len(part)):
            out += chr(Int(part[i]))
    return out^


struct _Collect(Sink, Movable):
    """A sink that keeps what it is given."""

    var announced: List[Optional[UInt64]]
    var body: String

    def __init__(out self):
        self.announced = List[Optional[UInt64]]()
        self.body = String()

    def begin(mut self, content_length: Optional[UInt64]) raises Stop:
        self.announced.append(content_length.copy())

    def chunk(mut self, bytes: List[UInt8]) raises Stop:
        for i in range(len(bytes)):
            self.body += chr(Int(bytes[i]))


def _limit(clock: FakeClock) -> Limit:
    return Limit(UInt64(30), stamp_at(clock, clock.mono_secs() + 990))


def _error_of(transport: HttpsTransport, url: String) raises -> NetError:
    try:
        _ = transport.open(url, _timeouts())
    except e:
        return e.copy()
    raise Error("taken: the request was answered: " + url)


# Proves that with the test CA as its root the transport completes the handshake with the server's certificate for 127.0.0.1
# and returns the status, the announced length and the body. Catches a client that does not use the roots it is given, and one
# that reads status, length or body from the wrong place over a real TLS connection.
def test_https_tls_trusted_root_gives_status_length_and_body() raises:
    tls_init()
    var lane = _lane()
    var server = _start(lane, 1)
    var url = server.url("/pkg/1.tar")
    var transport = HttpsTransport.new(_roots("ca.pem"))
    var response = transport.open(url, _timeouts())
    assert_equal(response.status, UInt16(200))
    assert_equal(response.content_length.value(), UInt64(5))
    assert_false(Bool(response.location))
    assert_equal(_read_all(response.body), "hello")
    var served = _finish(server^)
    lane.shutdown()
    assert_equal(len(served), 1)
    assert_true(served[0].handshake_done)


# Proves that with no roots, or only a root that did not sign the server's certificate, the handshake is refused as no connection
# and the server never sees a request. Catches a client that trusts the system's or any root when it is given none, and a
# certificate accepted without a chain to a given root.
def test_https_tls_untrusted_server_is_no_connection_and_gets_no_request() raises:
    tls_init()
    var lane = _lane()
    for round in range(2):
        var server = _start(lane, 1)
        var roots = List[List[UInt8]]()
        if round == 1:
            roots = _roots("other-ca.pem")
        var transport = HttpsTransport.new(roots)
        assert_true(_error_of(transport, server.url("/pkg/1.tar")) == NetError.connect())
        var served = _finish(server^)
        assert_equal(len(_heads(served)), 0)
        assert_false(served[0].handshake_done)
    lane.shutdown()


# Proves a 302 with a `Location` header, to another host or to this server, comes back as the 302 and the server saw exactly one
# request: the redirect is not followed. Catches a client that follows a redirect header, to another host or to the same one.
def test_https_tls_redirect_headers_are_returned_and_not_followed() raises:
    tls_init()
    var lane = _lane()
    var paths = List[String]()
    paths.append("/moved-away")
    paths.append("/moved-here")
    for i in range(len(paths)):
        var server = _start(lane, 1)
        var transport = HttpsTransport.new(_roots("ca.pem"))
        var response = transport.open(server.url(paths[i]), _timeouts())
        assert_equal(response.status, UInt16(302), paths[i])
        var heads = _heads(_finish(server^))
        assert_equal(len(heads), 1, paths[i])
        assert_equal(_request_line(heads[0]), "GET " + paths[i] + " HTTP/1.1")
    lane.shutdown()


# Proves two requests through one transport, after a response that set a cookie, ask for their path with GET and carry no
# `Cookie`, `Authorization` or `Proxy-Authorization` header, and ask for no compression (no `Accept-Encoding`, or `identity`).
# Catches a client that keeps cookies, sends credentials, goes through a proxy-style request, or asks for compressed bytes.
def test_https_tls_requests_carry_no_cookie_or_credentials() raises:
    tls_init()
    var lane = _lane()
    var server = _start(lane, 2)
    var transport = HttpsTransport.new(_roots("ca.pem"))
    for _ in range(2):
        var response = transport.open(server.url("/pkg/1.tar"), _timeouts())
        _ = _read_all(response.body)
    var heads = _heads(_finish(server^))
    lane.shutdown()
    assert_equal(len(heads), 2)
    for i in range(len(heads)):
        assert_equal(_request_line(heads[i]), "GET /pkg/1.tar HTTP/1.1")
        var names = _names(heads[i])
        assert_true(_has(names, "host"), heads[i])
        assert_false(_has(names, "cookie"), heads[i])
        assert_false(_has(names, "authorization"), heads[i])
        assert_false(_has(names, "proxy-authorization"), heads[i])
        var encoding = _header(heads[i], "accept-encoding")
        assert_true(not encoding or encoding.value() == "identity", heads[i])


# Proves that sent with `open_with`, a request carries the `Authorization` value it was given (and none when it was given
# none), a 302 comes back unfollowed with its `Location` although the transport was made to follow redirects, and a 401 comes
# back with its `WWW-Authenticate` value. Catches a credential not sent, one sent when none was given, a redirect followed
# behind the fetcher's back (so a credential could cross origins), and the two headers not read.
def test_https_tls_open_with_sends_the_header_and_returns_redirects_and_challenges() raises:
    tls_init()
    var lane = _lane()
    var server = _start(lane, 2)
    var transport = HttpsTransport.following_redirects(_roots("ca.pem"), UInt32(3))
    var moved = transport.open_with(server.url("/moved-here"), Optional[String](String("Basic dTpz")), _timeouts())
    assert_equal(moved.status, UInt16(302))
    assert_equal(moved.location.value(), server.url("/pkg/1.tar"))
    assert_false(Bool(moved.www_authenticate))
    var challenged = transport.open_with(server.url("/challenge"), Optional[String](), _timeouts())
    assert_equal(challenged.status, UInt16(401))
    assert_equal(challenged.www_authenticate.value(), 'Bearer realm="https://r.example/t"')
    assert_false(Bool(challenged.location))
    var heads = _heads(_finish(server^))
    lane.shutdown()
    assert_equal(len(heads), 2)
    assert_equal(_header(heads[0], "authorization").value(), "Basic dTpz")
    assert_false(_has(_names(heads[1]), "authorization"), heads[1])


# Proves end to end through `NetFetcher` that the body of a 200 reaches the sink after its announced length, and a 302 is the
# status 302 and gives the sink nothing. Catches an adapter and transport that do not work together over TLS: a body lost, a
# length not announced, or a redirect delivered as a package.
def test_net_fetcher_over_tls_delivers_a_body_and_refuses_a_redirect() raises:
    tls_init()
    var lane = _lane()
    var server = _start(lane, 2)
    var clock = FakeClock()
    var fetcher = NetFetcher(HttpsTransport.new(_roots("ca.pem")), clock.copy())
    var sink = _Collect()
    var got = fetcher.get(Url.new(server.url("/pkg/1.tar")), sink, _limit(clock))
    assert_true(got == Got.complete())
    assert_equal(len(sink.announced), 1)
    assert_equal(sink.announced[0].value(), UInt64(5))
    assert_equal(sink.body, "hello")
    var other = _Collect()
    var refused = Optional[NetError]()
    try:
        _ = fetcher.get(Url.new(server.url("/moved-here")), other, _limit(clock))
    except e:
        refused = Optional[NetError](e.copy())
    assert_true(Bool(refused) and refused.value() == NetError.status(302))
    assert_equal(other.body, "")
    assert_equal(len(other.announced), 0)
    var served = _finish(server^)
    lane.shutdown()
    assert_equal(len(served), 2)


# Proves that made with `following_redirects`, a 302 to this server is followed: the body of the second request comes back and
# the server saw both requests; a redirect to an `http://` URL is no connection and the server saw only the first request; a
# chain longer than the bound comes back as its last redirect, unfollowed. Catches a release-asset download that stops at a
# GitHub redirect, one that follows a redirect off HTTPS, and one that follows redirects without bound.
def test_https_tls_following_redirects_follows_https_only_and_within_its_bound() raises:
    tls_init()
    var lane = _lane()
    var server = _start(lane, 5)
    var transport = HttpsTransport.following_redirects(_roots("ca.pem"), UInt32(1))
    var response = transport.open(server.url("/moved-here"), _timeouts())
    assert_equal(response.status, UInt16(200))
    assert_equal(_read_all(response.body), "hello")
    assert_true(_error_of(transport, server.url("/moved-to-http")) == NetError.connect())
    var bounded = transport.open(server.url("/moved-again"), _timeouts())
    assert_equal(bounded.status, UInt16(302))
    var heads = _heads(_finish(server^))
    lane.shutdown()
    var targets = List[String]()
    targets.append("GET /moved-here HTTP/1.1")
    targets.append("GET /pkg/1.tar HTTP/1.1")
    targets.append("GET /moved-to-http HTTP/1.1")
    targets.append("GET /moved-again HTTP/1.1")
    targets.append("GET /moved-here HTTP/1.1")
    assert_equal(len(heads), len(targets))
    for i in range(len(targets)):
        assert_equal(_request_line(heads[i]), targets[i])


# Proves a store's credential reaches its own origin and stays through a redirect inside that origin: the request and the
# request it was redirected to both carry `Authorization` exactly, and the body comes back. Catches a credential not sent over
# a real connection, or lost on a hop that stays on the origin.
def test_the_credential_is_sent_to_its_own_origin_and_kept_by_a_redirect_inside_it() raises:
    tls_init()
    var lane = _lane()
    var server = _start(lane, 2)
    var clock = FakeClock()
    var fetcher = NetFetcher(HttpsTransport.new(_roots("ca.pem")), clock.copy())
    var sink = _Collect()
    var request = Request(
        Url.new(server.url("/moved-here")), Optional[String](String("Basic dTpz")), server.origin(), UInt32(3), False
    )
    var got = fetcher.get_request(request, sink, _limit(clock))
    assert_true(got == Got.complete())
    assert_equal(sink.body, "hello")
    var heads = _heads(_finish(server^))
    lane.shutdown()
    assert_equal(len(heads), 2)
    assert_equal(_request_line(heads[0]), "GET /moved-here HTTP/1.1")
    assert_equal(_request_line(heads[1]), "GET /pkg/1.tar HTTP/1.1")
    assert_equal(_header(heads[0], "authorization").value(), "Basic dTpz")
    assert_equal(_header(heads[1], "authorization").value(), "Basic dTpz")


# Proves a store's credential is not sent to another origin: a redirect to the server on another port (another origin) is
# followed with no `Authorization`, the first server saw it, the second did not. Catches a credential leaked to the host a
# registry redirects its blobs to.
def test_the_credential_is_dropped_by_a_redirect_to_another_origin() raises:
    tls_init()
    var lane = _lane(2)
    var first = _start(lane, 1)
    var second = _start(lane, 1)
    var clock = FakeClock()
    var fetcher = NetFetcher(HttpsTransport.new(_roots("ca.pem")), clock.copy())
    var sink = _Collect()
    var request = Request(
        Url.new(first.url("/to-port/" + String(second.port))),
        Optional[String](String("Basic dTpz")),
        first.origin(),
        UInt32(3),
        False,
    )
    var got = fetcher.get_request(request, sink, _limit(clock))
    assert_true(got == Got.complete())
    assert_equal(sink.body, "hello")
    var at_first = _heads(_finish(first^))
    var at_second = _heads(_finish(second^))
    lane.shutdown()
    assert_equal(len(at_first), 1)
    assert_equal(len(at_second), 1)
    assert_equal(_header(at_first[0], "authorization").value(), "Basic dTpz")
    assert_equal(_request_line(at_second[0]), "GET /pkg/1.tar HTTP/1.1")
    assert_false(_has(_names(at_second[0]), "authorization"), at_second[0])


# Proves a token challenge whose realm is the server's own origin is answered over a real connection: the first request and
# the token request carry the basic credential, the token request names the realm's path with `service` and `scope` encoded,
# and the request is sent again with `Bearer tok`, and the body comes back. Catches a challenge not answered, a token request
# without the credential, or a retry without the token.
def test_a_token_challenge_on_the_servers_own_origin_is_answered_over_tls() raises:
    tls_init()
    var lane = _lane()
    var server = _start(lane, 3)
    var clock = FakeClock()
    var fetcher = NetFetcher(HttpsTransport.new(_roots("ca.pem")), clock.copy())
    var sink = _Collect()
    var request = Request(
        Url.new(server.url("/protected")), Optional[String](String("Basic dTpz")), server.origin(), UInt32(3), True
    )
    var got = fetcher.get_request(request, sink, _limit(clock))
    assert_true(got == Got.complete())
    assert_equal(sink.body, "hello")
    var heads = _heads(_finish(server^))
    lane.shutdown()
    assert_equal(len(heads), 3)
    assert_equal(_request_line(heads[0]), "GET /protected HTTP/1.1")
    assert_equal(_header(heads[0], "authorization").value(), "Basic dTpz")
    assert_equal(_request_line(heads[1]), "GET /token?service=s&scope=repository%3Aapp%3Apull HTTP/1.1")
    assert_equal(_header(heads[1], "authorization").value(), "Basic dTpz")
    assert_equal(_request_line(heads[2]), "GET /protected HTTP/1.1")
    assert_equal(_header(heads[2], "authorization").value(), "Bearer tok")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
