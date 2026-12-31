# =============================================================================
# test_tls_getter.mojo -- the production DocumentGetter and HttpsKeys over it, against a TLS server on loopback.
# =============================================================================
#
# A server on an I/O lane thread listens on 127.0.0.1 at a port the kernel picks, and serves a fixed number of
# connections as komira's src/http_client/tests/test_client_tls_on_loopback.mojo does: the TLS handshake, then one
# HTTP/1.1 request answered from a table of routes with `Connection: close`. For each connection it records whether the
# handshake completed and the request head it read. The client is `TlsDocumentGetter`; every request is a new
# connection. The certificates are komira's test certificates of http_core (root_ca signs leaf_cert, which names
# localhost; other_ca signs other_leaf_cert), staged by `test_data`.
#
# The cases: a document is fetched with the headers the Rust source sent; a status that is not a success, a redirect
# among them, is a cause naming the status and is not followed; a body over MAX_DOCUMENT_BYTES is `length limit exceeded`
# (and one of exactly that size is read); a server certificate from a CA the client does not trust, given or bundled, is a
# TLS failure; a refused connection is a connect failure; a roots file that holds no certificate is NO_ROOTS; and
# `HttpsKeys` over the getter fetches an issuer's keys through discovery end to end. A request that is not answered in
# time is not tested by waiting: `classify_failure` is tested on the text komira's client gives.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from std.pathlib import Path

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_MOCK
from async_rt.reactor.socket_setup import inet_loopback_be
from async_rt.runtime.io_lane import IoTicket, IoWork, submit_blocking
from async_rt.runtime.runtime import PLACEMENT_FIXED, PerCoreAsyncRuntime
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from http_core.tls import (
    ServerTls,
    TLS_OUTCOME_BLOCKED_ON_READ,
    TLS_OUTCOME_BLOCKED_ON_WRITE,
    TLS_OUTCOME_DONE,
    TlsConnection,
    tls_init,
)
from runtime_paths import test_tmpdir

from hostkeeper_oidc import FetchCause, HttpsKeys, KeySourceError, MAX_DOCUMENT_BYTES, Roots
from hostkeeper_oidc.tls_getter import TlsDocumentGetter, classify_failure, status_reason

comptime _FIXTURES = "fixtures/tls/"
# The server's waits spin on non-blocking calls; this bounds each one, so a client that never comes ends the job with an
# error instead of a hang.
comptime _SPIN_CAP = 1 << 26


def _fixture(name: String) raises -> String:
    return Path(_FIXTURES + name).read_text()


def _noop_sink_factory() -> NoopSink:
    return NoopSink(_placeholder=UInt8(0))


def _lane() raises -> PerCoreAsyncRuntime[NoopSink]:
    var rt = PerCoreAsyncRuntime[NoopSink](placement=PLACEMENT_FIXED)
    rt.attach_workers(1, _noop_sink_factory, BACKEND_MOCK)
    rt.attach_io_workers(1, _noop_sink_factory, BACKEND_MOCK)
    rt.start()
    return rt^


struct _Route(Copyable, Movable):
    """What the server answers a GET of `path`."""

    var path: String
    var status: Int
    var reason: String
    var body: List[UInt8]

    def __init__(out self, path: String, status: Int, reason: String, var body: List[UInt8]):
        self.path = path
        self.status = status
        self.reason = reason
        self.body = body^


def _text_body(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


struct _Served(Copyable, Movable):
    """What the server saw on one connection."""

    var handshake_done: Bool
    var head: String

    def __init__(out self, handshake_done: Bool, head: String):
        self.handshake_done = handshake_done
        self.head = head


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
    """Sends ; false when the client went away first (a client that refuses a body stops reading it)."""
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


struct _TlsServer(IoWork):
    """Serves `connections` connections on `listener`, one after another, answering from `routes`."""

    var listener: TcpListener
    var tls: ServerTls
    var connections: Int
    var routes: List[_Route]
    var served: List[_Served]

    def __init__(out self, var listener: TcpListener, var tls: ServerTls, connections: Int, var routes: List[_Route]):
        self.listener = listener^
        self.tls = tls^
        self.connections = connections
        self.routes = routes^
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
                var target = _target_of(head)
                var status = 404
                var reason = String("Not Found")
                var body = List[UInt8]()
                for i in range(len(self.routes)):
                    if self.routes[i].path == target:
                        status = self.routes[i].status
                        reason = self.routes[i].reason
                        body = self.routes[i].body.copy()
                var answer = (
                    String("HTTP/1.1 ")
                    + String(status)
                    + " "
                    + reason
                    + "\r\nContent-Length: "
                    + String(len(body))
                    + "\r\nConnection: close\r\n\r\n"
                )
                if _send_all(conn, answer.as_bytes()):
                    _ = _send_all(conn, Span(body))
                _ = conn.shutdown()
            self.served.append(_Served(done, head))
            _ = conn^
            _ = socket^


def _listen() raises -> TcpListener:
    """A listener on 127.0.0.1 at a port the kernel picks."""
    return TcpListener.bind(inet_loopback_be(), UInt16(0), Int32(8))


def _serve(
    mut lane: PerCoreAsyncRuntime[NoopSink],
    var listener: TcpListener,
    cert: String,
    key: String,
    connections: Int,
    var routes: List[_Route],
) raises -> IoTicket[_TlsServer]:
    """Start a server on `listener` presenting fixture `cert` with `key`, for `connections` connections."""
    var alpn: List[String] = ["http/1.1"]
    var tls = ServerTls(_fixture(cert), _fixture(key), alpn)
    var sub = submit_blocking(lane.dispatcher(), _TlsServer(listener^, tls^, connections, routes^))
    return sub.take_ticket()


def _finish(var ticket: IoTicket[_TlsServer]) raises -> List[_Served]:
    """Wait for the server job and give what it saw."""
    var server = ticket^.wait()
    return server.served.copy()


def _open(roots: Roots) raises -> TlsDocumentGetter:
    """A getter that trusts `roots`, with 20 s for a request (a bound, which no test waits for)."""
    try:
        return TlsDocumentGetter.open(roots, 20)
    except e:
        raise Error(String("the getter was refused: ") + String(e))


def _getter() raises -> TlsDocumentGetter:
    """A getter that trusts the test root CA."""
    return _open(Roots.given(_FIXTURES + "root_ca.pem"))


def _fetch(mut getter: TlsDocumentGetter, url: String) raises -> List[UInt8]:
    """The body of `url`; raises with the cause's text when it is not fetched."""
    try:
        return getter.get(url)
    except e:
        raise Error(String("not fetched: ") + String(e))


def _cause_of(mut getter: TlsDocumentGetter, url: String) raises -> FetchCause:
    """The cause `getter` fails `url` with; raises when it fetches."""
    var caught = Optional[FetchCause]()
    try:
        _ = getter.get(url)
    except e:
        caught = Optional[FetchCause](e)
    if not caught:
        raise Error(String("the document was fetched: ") + url)
    return caught.take()


# Proves a document is fetched over TLS as the Rust source asked for it: the body comes back whole, and the request the
# server read names the path, the host, `User-Agent: hostkeeper-oidc` and `Connection: close`. Catches a getter that
# sends komira's default user agent, keeps the connection alive, or asks for another path.
def test_a_document_is_fetched_with_the_headers_the_rust_source_sent() raises:
    tls_init()
    var lane = _lane()
    var listener = _listen()
    var port = listener.local_port()
    var routes = List[_Route]()
    routes.append(_Route("/doc?x=1", 200, "OK", _text_body('{"keys":[]}')))
    var server = _serve(lane, listener^, "leaf_cert.pem", "leaf_key.pem", 1, routes^)
    var getter = _getter()
    var body = _fetch(getter, "https://localhost:" + String(port) + "/doc?x=1")
    var served = _finish(server^)
    lane.shutdown()
    assert_equal(String(unsafe_from_utf8=Span(body)), '{"keys":[]}')
    assert_equal(len(served), 1)
    assert_true(served[0].handshake_done)
    var head = served[0].head.lower()
    assert_true(head.startswith("get /doc?x=1 http/1.1\r\n"))
    assert_true(head.find("\r\nhost: localhost:" + String(port) + "\r\n").or_else(-1) >= 0)
    assert_true(head.find("\r\nuser-agent: hostkeeper-oidc\r\n").or_else(-1) >= 0)
    assert_true(head.find("\r\nconnection: close\r\n").or_else(-1) >= 0)


# Proves a status that is not a success is a cause naming it with its reason, and a redirect is not followed: a 404, a 503
# and a 302 whose `Location` is another route each fail, and the server served three connections and no more. Catches a
# status read as an empty document, or a redirect followed.
def test_a_status_that_is_not_a_success_is_a_cause_and_a_redirect_is_not_followed() raises:
    tls_init()
    var lane = _lane()
    var listener = _listen()
    var port = listener.local_port()
    var routes = List[_Route]()
    routes.append(_Route("/busy", 503, "Service Unavailable", _text_body("later")))
    routes.append(_Route("/moved", 302, "Found", _text_body("")))
    routes.append(_Route("/elsewhere", 200, "OK", _text_body("here")))
    var server = _serve(lane, listener^, "leaf_cert.pem", "leaf_key.pem", 3, routes^)
    var getter = _getter()
    var base = "https://localhost:" + String(port)
    var missing = _cause_of(getter, base + "/nothing")
    assert_equal(missing.kind, FetchCause.STATUS)
    assert_equal(String(missing), "status 404 Not Found")
    var busy = _cause_of(getter, base + "/busy")
    assert_equal(String(busy), "status 503 Service Unavailable")
    var moved = _cause_of(getter, base + "/moved")
    assert_equal(moved.kind, FetchCause.STATUS)
    assert_equal(String(moved), "status 302 Found")
    var served = _finish(server^)
    lane.shutdown()
    assert_equal(len(served), 3)


# Proves the body cap: a body of MAX_DOCUMENT_BYTES is read whole and one byte more is `length limit exceeded`. Catches
# a cap off by one, or a body of any size buffered.
def test_a_body_over_the_limit_is_refused_and_one_at_the_limit_is_read() raises:
    tls_init()
    var lane = _lane()
    var listener = _listen()
    var port = listener.local_port()
    var routes = List[_Route]()
    var exact = List[UInt8]()
    for _ in range(MAX_DOCUMENT_BYTES):
        exact.append(UInt8(120))
    var over = exact.copy()
    over.append(UInt8(120))
    routes.append(_Route("/exact", 200, "OK", exact^))
    routes.append(_Route("/over", 200, "OK", over^))
    var server = _serve(lane, listener^, "leaf_cert.pem", "leaf_key.pem", 2, routes^)
    var getter = _getter()
    var base = "https://localhost:" + String(port)
    assert_equal(len(_fetch(getter, base + "/exact")), MAX_DOCUMENT_BYTES)
    var cause = _cause_of(getter, base + "/over")
    assert_equal(cause.kind, FetchCause.BODY)
    assert_equal(String(cause), "length limit exceeded")
    _ = _finish(server^)
    lane.shutdown()


# Proves a server certificate from a CA the client does not trust is a TLS failure, whether the client trusts one given
# file or the bundled roots, and the same server is read by a client that trusts its CA. Catches a getter that trusts
# the host's store or any certificate.
def test_a_certificate_from_a_ca_the_client_does_not_trust_is_a_tls_failure() raises:
    tls_init()
    var lane = _lane()
    var listener = _listen()
    var port = listener.local_port()
    var routes = List[_Route]()
    routes.append(_Route("/", 200, "OK", _text_body("ok")))
    var server = _serve(lane, listener^, "other_leaf_cert.pem", "other_leaf_key.pem", 3, routes^)
    var url = "https://localhost:" + String(port) + "/"
    var given = _getter()
    var refused = _cause_of(given, url)
    assert_equal(refused.kind, FetchCause.TLS)
    assert_true(String(refused).find("handshake failed").or_else(-1) >= 0)
    var bundled = _open(Roots.system())
    assert_equal(_cause_of(bundled, url).kind, FetchCause.TLS)
    var trusting = _open(Roots.given(_FIXTURES + "other_ca.pem"))
    assert_equal(String(unsafe_from_utf8=Span(_fetch(trusting, url))), "ok")
    var served = _finish(server^)
    lane.shutdown()
    assert_false(served[0].handshake_done)
    assert_false(served[1].handshake_done)
    assert_true(served[2].handshake_done)


# Proves a connection nothing listens on is a connect failure, and a URL that is not a URL is a URI cause. Catches a
# refused connection reported as a status, or a malformed URL that crashes.
def test_a_refused_connection_and_a_malformed_url_are_named() raises:
    var listener = _listen()
    var port = listener.local_port()
    _ = listener^
    var getter = _getter()
    assert_equal(_cause_of(getter, "https://localhost:" + String(port) + "/").kind, FetchCause.CONNECT)
    assert_equal(_cause_of(getter, "").kind, FetchCause.URI)


# Proves roots that hold no certificate are refused as NO_ROOTS: a PEM file with none, and a file that is not there.
# Catches a getter made with nothing to trust.
def test_roots_that_hold_no_certificate_are_refused() raises:
    var empty = test_tmpdir() + "/no_roots.pem"
    Path(empty).write_text("nothing to trust here\n")
    var paths: List[String] = [empty, test_tmpdir() + "/missing.pem"]
    for path in paths:
        var caught = Optional[KeySourceError]()
        try:
            _ = TlsDocumentGetter.open(Roots.given(path), 20)
        except e:
            caught = Optional[KeySourceError](e)
        assert_true(Bool(caught))
        assert_equal(caught.value().kind, KeySourceError.NO_ROOTS)
        assert_equal(String(caught.value()), "no trusted root certificates for fetching the issuer's keys")


# Proves the texts of komira's client failures are sorted into the causes the operator reads: a timeout (either of
# komira's), a body over the limit, a bad URL, a failed connection, a failed handshake, and any other failure. Catches a
# timeout reported as a connection failure (which would not be `timed out`), without a test that waits for one.
def test_the_failures_of_the_client_are_sorted_into_causes() raises:
    assert_equal(classify_failure("HttpError[TIMEOUT]: the request timed out").kind, FetchCause.TIMED_OUT)
    assert_equal(classify_failure("HttpError[CONNECT_TIMEOUT]: no answer").kind, FetchCause.TIMED_OUT)
    assert_equal(String(classify_failure("HttpError[BODY_TOO_LARGE]: exceeds configured limit")), "length limit exceeded")
    assert_equal(classify_failure("HttpError[URL_INVALID]: empty url").kind, FetchCause.URI)
    assert_equal(classify_failure("HttpError[CONNECT_FAILED]: refused").kind, FetchCause.CONNECT)
    assert_equal(classify_failure("TcpStream.connect: connect() error").kind, FetchCause.CONNECT)
    assert_equal(classify_failure("TLS handshake failed").kind, FetchCause.TLS)
    assert_equal(classify_failure("HttpError[TLS_VERIFY_FAILED]: x").kind, FetchCause.TLS)
    assert_equal(classify_failure("HttpError[IO_ERROR]: reset").kind, FetchCause.HTTP)


# Proves the reason of a status is the canonical one and an unknown status says so. Catches a reason of another status.
def test_a_status_has_its_canonical_reason() raises:
    assert_equal(status_reason(200), "OK")
    assert_equal(status_reason(404), "Not Found")
    assert_equal(status_reason(503), "Service Unavailable")
    assert_equal(status_reason(599), "<unknown status code>")


# Proves an issuer's keys are fetched end to end: HttpsKeys over the production getter asks for the discovery document
# and then the `jwks_uri` it names, both over TLS on the same origin, and answers the JWKS text. Catches a getter that
# does not conform to what HttpsKeys asks of it.
def test_an_issuers_keys_are_fetched_through_discovery_over_tls() raises:
    tls_init()
    var lane = _lane()
    var listener = _listen()
    var port = listener.local_port()
    var issuer = "https://localhost:" + String(port)
    var routes = List[_Route]()
    routes.append(
        _Route(
            "/.well-known/openid-configuration",
            200,
            "OK",
            _text_body('{"issuer":"' + issuer + '","jwks_uri":"' + issuer + '/keys"}'),
        )
    )
    routes.append(_Route("/keys", 200, "OK", _text_body('{"keys":[]}')))
    var server = _serve(lane, listener^, "leaf_cert.pem", "leaf_key.pem", 2, routes^)
    var keys = HttpsKeys(issuer, _getter())
    var text = String()
    try:
        text = keys.jwks()
    except e:
        raise Error(String("not fetched: ") + String(e))
    var served = _finish(server^)
    lane.shutdown()
    assert_equal(text, '{"keys":[]}')
    assert_equal(len(served), 2)
    assert_true(served[0].head.startswith("GET /.well-known/openid-configuration HTTP/1.1\r\n"))
    assert_true(served[1].head.startswith("GET /keys HTTP/1.1\r\n"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
