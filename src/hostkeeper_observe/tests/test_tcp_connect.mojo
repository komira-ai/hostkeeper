# =============================================================================
# test_tcp_connect.mojo -- the real transport of the health probe, `TcpConnect`, with the real `HttpHealthClient` over it,
# against a peer on 127.0.0.1 in this process.
# =============================================================================
#
# New in the Mojo port: the Rust tests drive the probe over the in-memory transport only (tests/health.rs and
# tests/health_body.rs, ported in test_health.mojo and test_health_body.mojo), and the Rust transport is `std::net`'s. Here
# the transport of komira is held to what the probe needs of it, once with a real socket:
#
# - a GET answered 200, with the request the peer received held to the bytes of `HealthUrl.request()`;
# - a 503 with a body: the body is kept, and bounded at 160 bytes;
# - a refused connection (a port that was bound and then closed): unreachable, with the system's text;
# - an IPv6 URL: the probe is not made (komira dials IPv4 only), and the error says so.
#
# The peer is a listener on 127.0.0.1 with port 0 (the kernel picks the port), served by a second thread of komira's
# `fork_join`: the thread polls for the connection, reads the request up to its blank line and writes the reply the test
# gives it, looking again after `yield_now` and never sleeping. The probe's deadlines (five seconds) are bounds only: no test
# asserts a time, and no test passes by one.
# =============================================================================

from std.memory import ArcPointer
from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.reactor.socket_io import try_io_read, try_io_write
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from atomic_alias import AtomicI32
from fork_join import ForkJoinBody, fork_join
from libc.owned_fd import OwnedFd
from runtime_paths import test_tmpdir
from sync import SpinMutex

from hostkeeper_observe.error import ObserveError
from hostkeeper_observe.health import HttpHealthClient, TcpConnect, _TcpStream, errno_etimedout
from hostkeeper_observe.ports import Deadline
from hostkeeper_observe.url import HealthAddr, HealthUrl
from hostkeeper_steps._sys import IoError, join, open_nofollow, write_private, yield_now
from hostkeeper_steps.fakes import scratch


def _econnrefused() -> Int:
    """The number of ECONNREFUSED on this platform."""
    comptime if CompilationTarget.is_macos():
        return 61
    else:
        return 111


def _deadline() -> Deadline:
    """Five seconds to connect and five to read: bounds that a test of a healthy exchange never reaches."""
    return Deadline(UInt64(5000), UInt64(5000))


def _b(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for byte in text.as_bytes():
        out.append(byte)
    return out^


def _rep(byte: String, count: Int) -> String:
    """`byte` written `count` times."""
    var out = String()
    for _ in range(count):
        out += byte
    return out^


def _same_bytes(got: List[UInt8], want: List[UInt8], label: String = "") raises:
    """Both lists hold the same bytes."""
    assert_equal(len(got), len(want), label)
    for i in range(len(want)):
        assert_equal(Int(got[i]), Int(want[i]), label + " at byte " + String(i))


struct _Cells(Movable):
    """What the two threads of an exchange tell each other and the test: the client's answer or error, the request the peer
    saw, and the peer's own error."""

    var done: AtomicI32
    """Set to 1 by the client when it has its answer or its error: the peer stops waiting."""
    var lock: SpinMutex
    """Held while a thread writes one of the fields below."""
    var wanted: String
    """The request the client is to send: `HealthUrl.request()` of the URL it is given."""
    var request: List[UInt8]
    """What the peer read of the request, up to its blank line."""
    var peer_error: String
    """The text of the peer's own failure, empty when it had none."""
    var answered: Bool
    """Whether the probe gave an answer."""
    var status: Int
    """The status of the answer."""
    var body_bytes_read: Int
    """How many bytes of body the probe read."""
    var body: List[UInt8]
    """The bytes of the body the probe kept."""
    var error: String
    """The text of the probe's error, empty when it answered."""

    def __init__(out self, wanted: String):
        self.done = AtomicI32(Int32(0))
        self.lock = SpinMutex()
        self.wanted = wanted.copy()
        self.request = List[UInt8]()
        self.peer_error = String()
        self.answered = False
        self.status = 0
        self.body_bytes_read = 0
        self.body = List[UInt8]()
        self.error = String()


def _has_blank_line(seen: List[UInt8]) -> Bool:
    """Whether `seen` holds a blank line, the end of a request's header block."""
    var n = len(seen)
    for i in range(n - 3):
        if (
            seen[i] == UInt8(13)
            and seen[i + 1] == UInt8(10)
            and seen[i + 2] == UInt8(13)
            and seen[i + 3] == UInt8(10)
        ):
            return True
    return False


def _serve(listener: TcpListener, cells: ArcPointer[_Cells], reply: List[UInt8]) raises:
    """Takes one connection, reads its request up to the blank line, writes `reply`, and closes the connection. Gives up when
    the client is done before it came."""
    var fd = Int32(-1)
    while True:
        var taken = listener.try_accept()
        if taken.is_ready():
            fd = Int32(Int(taken.value()))
            break
        if taken.is_error():
            raise Error("accept failed, error " + String(Int(taken.value())))
        if cells[].done.load() != Int32(0):
            return
        yield_now()
    var stream = TcpStream(fd)
    var seen = List[UInt8]()
    var buf = List[UInt8](length=1024, fill=UInt8(0))
    while not _has_blank_line(seen):
        var got = try_io_read(stream.fd(), Span(buf))
        if got.is_error():
            raise Error("read failed, error " + String(Int(got.value())))
        if got.is_ready():
            var n = Int(got.value())
            if n == 0:
                break
            for i in range(n):
                seen.append(buf[i])
        elif cells[].done.load() != Int32(0):
            break
        else:
            yield_now()
    cells[].lock.lock()
    cells[].request = seen^
    cells[].lock.unlock()
    var sent = 0
    var data = Span(reply)
    while sent < len(reply):
        var put = try_io_write(stream.fd(), data[sent:])
        if put.is_error():
            raise Error("write failed, error " + String(Int(put.value())))
        if put.is_ready():
            sent += Int(put.value())
        else:
            yield_now()
    _ = stream^


def _parsed(text: String) -> Optional[HealthUrl]:
    """The health URL `text`, none when it is refused."""
    try:
        return Optional[HealthUrl](HealthUrl.parse(text))
    except:
        return Optional[HealthUrl]()


def _ask(url_text: String, cells: ArcPointer[_Cells]):
    """The client: a GET of `url_text` over the real transport; its answer or its error is left in `cells`, and `done` set."""
    var url = _parsed(url_text)
    if not url:
        cells[].lock.lock()
        cells[].error = "the URL of the test was refused: " + url_text
        cells[].lock.unlock()
    else:
        try:
            var reply = HttpHealthClient(TcpConnect()).get(url.value(), _deadline())
            cells[].lock.lock()
            cells[].answered = True
            cells[].status = Int(reply.status)
            cells[].body_bytes_read = reply.body_bytes_read
            cells[].body = reply.body.copy()
            cells[].lock.unlock()
        except e:
            cells[].lock.lock()
            cells[].error = String(e)
            cells[].lock.unlock()
    cells[].done.store(Int32(1))


struct _Exchange(ForkJoinBody):
    """Two threads: 0 is the client, 1 is the peer that answers one connection with `reply`."""

    var listener: TcpListener
    var cells: ArcPointer[_Cells]
    var url_text: String
    var reply: List[UInt8]

    def __init__(out self, var listener: TcpListener, cells: ArcPointer[_Cells], url_text: String, reply: List[UInt8]):
        self.listener = listener^
        self.cells = cells.copy()
        self.url_text = url_text.copy()
        self.reply = reply.copy()

    def run(self, tid: Int) raises:
        if tid == 0:
            _ask(self.url_text, self.cells)
        else:
            try:
                _serve(self.listener, self.cells, self.reply)
            except e:
                self.cells[].lock.lock()
                self.cells[].peer_error = String(e)
                self.cells[].lock.unlock()


def _exchange(reply: String) raises -> ArcPointer[_Cells]:
    """A GET of the health URL of a peer on 127.0.0.1 that answers with `reply`; what came of it is in the cells returned."""
    var listener = TcpListener.bind_loopback(UInt16(0), Int32(8))
    var url_text = "http://127.0.0.1:" + String(Int(listener.local_port())) + "/healthz"
    var cells = ArcPointer[_Cells](_Cells(HealthUrl.parse(url_text).request()))
    var body = _Exchange(listener^, cells, url_text, _b(reply))
    fork_join(body, 2)
    assert_equal(cells[].peer_error, "")
    assert_equal(cells[].error, "")
    assert_true(cells[].answered)
    _same_bytes(cells[].request, _b(cells[].wanted), "the request the peer received")
    return cells^


# Proves a GET over a real socket is answered: the peer receives the bytes of `HealthUrl.request()` and nothing else before
# its blank line, and the status of its answer is the probe's, with no body read of a 2xx. Catches a transport that sends
# anything but the request, or loses the answer.
def test_a_get_is_answered_200_over_a_real_socket() raises:
    var cells = _exchange("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
    assert_equal(cells[].status, 200)
    assert_equal(cells[].body_bytes_read, 0)
    assert_equal(len(cells[].body), 0)


# Proves the body of a 503 comes over a real socket, kept whole when it is short and read until the peer closes. Catches a
# transport that ends a read early, which would leave the reason of an unhealthy service from the coordinator.
def test_a_503_keeps_its_body_over_a_real_socket() raises:
    var cells = _exchange(
        "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 17\r\n\r\n503 not placeable"
    )
    assert_equal(cells[].status, 503)
    assert_equal(cells[].body_bytes_read, 17)
    _same_bytes(cells[].body, _b("503 not placeable"))


# Proves the body kept of a 503 is bounded at 160 bytes over a real socket, while the bytes read are all that came. Catches a
# body kept past the heartbeat's bound.
def test_a_long_503_body_is_kept_to_160_bytes_over_a_real_socket() raises:
    var cells = _exchange(
        "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 300\r\n\r\n" + _rep("x", 300)
    )
    assert_equal(cells[].status, 503)
    assert_equal(cells[].body_bytes_read, 300)
    _same_bytes(cells[].body, _b(_rep("x", 160)))


# Proves a connection nobody listens for is unreachable, with the text of the system: a port a listener held is closed again
# and dialled. Catches a refused connection read as a probe that was not made, or as an answer.
def test_a_refused_connection_is_unreachable() raises:
    var listener = TcpListener.bind_loopback(UInt16(0), Int32(1))
    var port = Int(listener.local_port())
    _ = listener^
    var text = "http://127.0.0.1:" + String(port) + "/healthz"
    var url = HealthUrl.parse(text)
    try:
        _ = HttpHealthClient(TcpConnect()).get(url, _deadline())
    except e:
        assert_true(
            e
            == ObserveError.unreachable(
                text, "Connection refused (os error " + String(_econnrefused()) + ")"
            ),
            String(e),
        )
        return
    raise Error("taken: a closed port answered")


# Proves an IPv6 URL is not dialled: komira dials IPv4 only, so the probe is not made and the error says why. Catches an IPv6
# URL turned into an IPv4 dial of another address, or read as a peer that did not answer.
def test_an_ipv6_url_is_a_probe_that_was_not_made() raises:
    var text = "http://[::1]:9301/healthz"
    var url = HealthUrl.parse(text)
    try:
        _ = HttpHealthClient(TcpConnect()).get(url, _deadline())
    except e:
        assert_true(
            e
            == ObserveError.probe(
                text, "komira dials IPv4 only: an IPv6 health URL waits for its IPv6 dial"
            ),
            String(e),
        )
        return
    raise Error("taken: an IPv6 URL was dialled")


def _quiet_peer_stream(listener: TcpListener, read_ms: UInt64) raises -> _TcpStream:
    """A connection to the listener, which accepts nothing and sends nothing, whose reads and writes may wait `read_ms`."""
    var addr = HealthAddr(False, listener.local_port())
    return TcpConnect().connect(addr, Deadline(UInt64(5000), read_ms))


def _enotsock() -> Int:
    """The number of ENOTSOCK on this platform."""
    comptime if CompilationTarget.is_macos():
        return 38
    else:
        return 88


# Proves a read that is asked for no bytes gives none and appends nothing, without reading the peer. Catches a read of no
# capacity being taken for the end of the stream or for a read that blocks.
def test_a_read_of_no_bytes_gives_none() raises:
    var listener = TcpListener.bind_loopback(UInt16(0), Int32(1))
    var stream = _quiet_peer_stream(listener, UInt64(5000))
    var buf = List[UInt8]()
    assert_equal(stream.read(buf, 0), 0)
    assert_equal(len(buf), 0)


# Proves a read of a peer that sent nothing, given no time to wait, is the error ETIMEDOUT, with the text of the system, and
# appends nothing. Catches a quiet peer read as the end of the stream (0 bytes) or waited for without end.
def test_a_read_of_a_quiet_peer_with_no_time_is_a_timeout() raises:
    var listener = TcpListener.bind_loopback(UInt16(0), Int32(1))
    var stream = _quiet_peer_stream(listener, UInt64(0))
    var buf = List[UInt8]()
    var error = String()
    try:
        _ = stream.read(buf, 16)
    except e:
        error = String(e)
    # The listener is held to here: a listener that is closed resets the connection, and a read is then reset, not timed out.
    _ = listener.local_port()
    assert_equal(error, String(IoError.os(errno_etimedout())))
    assert_equal(len(buf), 0)


# Proves a write that the peer never takes, past the room of the socket, ends as the error ETIMEDOUT once the time of the
# stream is spent, never as a write that was made: the peer holds the connection and reads nothing, and 64 MiB is more than
# the buffers of both ends hold. The outcome is the same however long the buffers take to fill. Catches a write that spins
# without end on a full socket, or that reports a short write as done.
def test_a_write_the_peer_never_takes_is_a_timeout() raises:
    var listener = TcpListener.bind_loopback(UInt16(0), Int32(1))
    var stream = _quiet_peer_stream(listener, UInt64(250))
    var data = List[UInt8](length=64 * 1024 * 1024, fill=UInt8(ord("w")))
    var error = String()
    try:
        stream.write_all(data)
    except e:
        error = String(e)
    # The listener is held to here: a listener that is closed resets the connection, and a write is then reset, not timed out.
    _ = listener.local_port()
    assert_equal(error, String(IoError.os(errno_etimedout())))


# Proves a read or a write on a descriptor that is not a socket is the error the system gives (ENOTSOCK), with its text, for
# both: the stream does not read it as the end of the stream or as a timeout. Catches an error of the system other than
# would-block being waited on or dropped.
def test_a_read_and_a_write_on_a_descriptor_that_is_no_socket_are_the_systems_error() raises:
    var dir = scratch(test_tmpdir(), "obs_tcp_nosock")
    var path = join(dir, "file")
    var bytes = List[UInt8](length=4, fill=UInt8(ord("f")))
    write_private(path, Span(bytes))
    var stream = _TcpStream(open_nofollow(path, False), UInt64(1000))
    var want = String(IoError.os(_enotsock()))
    var buf = List[UInt8]()
    var read_error = String()
    try:
        _ = stream.read(buf, 16)
    except e:
        read_error = String(e)
    assert_equal(read_error, want)
    var write_error = String()
    try:
        stream.write_all(bytes)
    except e:
        write_error = String(e)
    assert_equal(write_error, want)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
