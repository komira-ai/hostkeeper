# =============================================================================
# test_loopback.mojo -- the plumbing the stand-in servers share, on a real loopback connection.
# =============================================================================
#
# A job on the I/O lane accepts one client, handshakes and reads one request with the helpers under test, and the client
# is komira's `HttpClient`. Every wait of a helper has a cap, so the error paths run with a cap of a few tries and no
# test waits for a clock.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.io_lane import IoTicket, IoWork, submit_blocking
from async_rt.runtime.runtime import PerCoreAsyncRuntime
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from http_core.tls import ServerTls, tls_init

from hostkeeper_testkit.loopback import (
    RawRequest,
    SPIN_CAP,
    Stop,
    accept_one,
    bind_loopback,
    closed_port,
    handshake,
    lane,
    read_request,
    send_all,
)
from hostkeeper_testkit.tls_client import TlsClient
from hostkeeper_testkit.tls_pki import ServerIdentity, TestPki

comptime _ANSWER = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var src = text.as_bytes()
    for i in range(len(src)):
        out.append(src[i])
    return out^


struct _Reader(IoWork):
    """Accepts one client and reads its request, with the caps it is given; answers when `answer` is set."""

    var listener: TcpListener
    var tls: ServerTls
    var handshake_cap: Int
    var read_cap: Int
    var send_cap: Int
    var answer: Bool
    var got: Optional[RawRequest]
    var handshook: Bool

    def __init__(
        out self,
        var listener: TcpListener,
        var tls: ServerTls,
        handshake_cap: Int,
        read_cap: Int,
        send_cap: Int,
        answer: Bool,
    ):
        self.listener = listener^
        self.tls = tls^
        self.handshake_cap = handshake_cap
        self.read_cap = read_cap
        self.send_cap = send_cap
        self.answer = answer
        self.got = Optional[RawRequest]()
        self.handshook = False

    def run(mut self) raises:
        var accepted = accept_one(self.listener, Stop(), SPIN_CAP)
        var fd = accepted.value()
        var socket = TcpStream(fd)
        var conn = self.tls.connection()
        conn.bind_fd(fd)
        self.handshook = handshake(conn, self.handshake_cap)
        if not self.handshook:
            _ = conn^
            _ = socket^
            return
        self.got = Optional[RawRequest](read_request(conn, self.read_cap))
        if self.answer:
            var reply = _bytes(_ANSWER)
            send_all(conn, Span(reply), self.send_cap)
            _ = conn.shutdown()
        _ = conn^
        _ = socket^


struct _Started(Movable):
    var port: Int
    var ticket: IoTicket[_Reader]

    def __init__(out self, port: Int, var ticket: IoTicket[_Reader]):
        self.port = port
        self.ticket = ticket^

    def into_ticket(deinit self) -> IoTicket[_Reader]:
        return self.ticket^


def _start(
    mut rt: PerCoreAsyncRuntime[NoopSink],
    identity: ServerIdentity,
    handshake_cap: Int,
    read_cap: Int,
    send_cap: Int,
    answer: Bool,
) raises -> _Started:
    tls_init()
    var bound = bind_loopback()
    var port = bound.port
    var listener = bound^.into_listener()
    var alpn: List[String] = ["http/1.1"]
    var tls = ServerTls(identity.cert_pem, identity.key_pem, alpn)
    var sub = submit_blocking(
        rt.dispatcher(), _Reader(listener^, tls^, handshake_cap, read_cap, send_cap, answer)
    )
    return _Started(port, sub.take_ticket())


def _localhost() -> List[String]:
    var out = List[String]()
    out.append("localhost")
    return out^


# Proves the closed port refuses a connection and is a real port. Catches a "closed" port some server listens on.
def test_the_closed_port_refuses_a_connection() raises:
    var pki = TestPki()
    var port = closed_port()
    assert_true(port > 0)
    var client = TlsClient(pki.ca_pem())
    var refused = False
    try:
        _ = client.get("https://localhost:" + String(port) + "/")
    except:
        refused = True
    assert_true(refused)


# Proves the stop flag is raised for every copy of it and by no one else. Catches copies with a flag each.
def test_a_stop_flag_is_shared_by_its_copies() raises:
    var stop = Stop()
    var copy = stop.copy()
    var other = Stop()
    assert_false(copy.is_set())
    stop.set()
    assert_true(copy.is_set())
    assert_true(stop.is_set())
    assert_false(other.is_set())


# Proves accept gives nothing once the flag is raised, and raises the testkit's text when no client came in the tries
# it was given. Catches a server nobody calls that never ends.
def test_accept_ends_on_the_flag_and_gives_up_at_the_cap() raises:
    var bound = bind_loopback()
    var stop = Stop()
    var refused = String()
    try:
        _ = accept_one(bound.listener, stop, 100)
    except e:
        refused = String(e)
    assert_equal(refused, "stand-in: no client connected")
    stop.set()
    var none = accept_one(bound.listener, stop, 100)
    assert_false(Bool(none))
    assert_true(bound.port > 0)


# Proves a request is read whole: its head up to the blank line (case-insensitive header lookup, the request line) and
# the body its Content-Length gives, and that the answer reaches the client. Catches a body cut short, a head that
# keeps the blank line, or a header lookup that cares about case.
def test_a_request_head_and_body_are_split_at_the_blank_line_and_content_length() raises:
    var pki = TestPki()
    var identity = pki.server_identity(_localhost())
    var rt = lane()
    var started = _start(rt, identity, SPIN_CAP, SPIN_CAP, SPIN_CAP, True)
    var client = TlsClient(pki.ca_pem())
    var answer = client.post("https://localhost:" + String(started.port) + "/path?x=1", "hello")
    var reader = started^.into_ticket().wait()
    rt.shutdown()
    assert_equal(answer.status, 200)
    assert_equal(answer.body, "ok")
    assert_true(reader.handshook)
    var request = reader.got.take()
    assert_equal(request.request_line(), "POST /path?x=1 HTTP/1.1")
    assert_equal(request.header("content-length"), "5")
    assert_equal(request.header("CONTENT-TYPE"), "application/json")
    assert_equal(request.header("x-nothing-of-the-kind"), "")
    assert_false(request.head_text().endswith("\r\n"))
    assert_true(request.body == _bytes("hello"))


# Proves a request with no body has an empty one, and a head with no header line has a request line only. Catches a GET
# that waits for a body.
def test_a_request_with_no_content_length_has_no_body() raises:
    var empty = RawRequest(_bytes("GET / HTTP/1.1"), List[UInt8]())
    assert_equal(empty.request_line(), "GET / HTTP/1.1")
    assert_equal(empty.header("host"), "")
    var spaced = RawRequest(_bytes("GET / HTTP/1.1\r\nHost:   example.com  \r\nnocolon"), List[UInt8]())
    assert_equal(spaced.header("HOST"), "example.com")
    assert_equal(spaced.header("nocolon"), "")


# Proves a handshake that is not given enough tries ends false, without a server job that fails. Catches a handshake
# helper that reports a handshake that never completed as done.
def test_a_handshake_that_runs_out_of_tries_is_not_done() raises:
    var pki = TestPki()
    var identity = pki.server_identity(_localhost())
    var rt = lane()
    var started = _start(rt, identity, 1, SPIN_CAP, SPIN_CAP, False)
    var client = TlsClient(pki.ca_pem())
    try:
        _ = client.get("https://localhost:" + String(started.port) + "/")
    except:
        pass
    var reader = started^.into_ticket().wait()
    rt.shutdown()
    assert_false(reader.handshook)


# Proves a request that does not end in the tries given, and an answer that cannot be sent in them, raise the testkit's
# texts. Catches a read or a send that returns as if it were done.
def test_a_read_or_a_send_that_runs_out_of_tries_raises() raises:
    var pki = TestPki()
    var identity = pki.server_identity(_localhost())
    var rt = lane()
    var slow = _start(rt, identity, SPIN_CAP, 1, SPIN_CAP, False)
    var client = TlsClient(pki.ca_pem())
    try:
        _ = client.get("https://localhost:" + String(slow.port) + "/")
    except:
        pass
    var read_failure = String()
    try:
        _ = slow^.into_ticket().wait()
    except e:
        read_failure = String(e)
    assert_equal(read_failure, "stand-in: the request never ended")

    var mute = _start(rt, identity, SPIN_CAP, SPIN_CAP, 0, True)
    var other = TlsClient(pki.ca_pem())
    try:
        _ = other.get("https://localhost:" + String(mute.port) + "/")
    except:
        pass
    var send_failure = String()
    try:
        _ = mute^.into_ticket().wait()
    except e:
        send_failure = String(e)
    rt.shutdown()
    assert_equal(send_failure, "stand-in: the answer was never sent")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
