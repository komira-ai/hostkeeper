# =============================================================================
# loopback.mojo -- what the stand-in servers of the testkit share: the I/O lane
# they run on, a port nothing listens on, a flag that ends them, and bounded
# waits on the non-blocking calls of a TLS connection.
# =============================================================================
#
# The port of the plumbing of hostkeeper_hk's testing module (`lane`, `closed_port`, `_accept`, `_handshake`,
# `_read_request`, `_send_all`), with every spin cap an argument and a `Stop` flag a test sets to end a server nobody
# calls. The testkit never depends on `hostkeeper_hk`, so the code is copied, not shared. Every wait spins a bounded
# number of times on a non-blocking call: a client that never comes ends the job with an error and not a hang. Nothing
# here reads a clock.
# =============================================================================

from std.memory import ArcPointer

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_MOCK
from async_rt.reactor.socket_setup import inet_loopback_be
from async_rt.runtime.runtime import PLACEMENT_FIXED, PerCoreAsyncRuntime
from async_rt.runtime.tcp_stream import TcpListener
from atomic_alias import AtomicI64
from http_core.tls import (
    TLS_OUTCOME_BLOCKED_ON_READ,
    TLS_OUTCOME_BLOCKED_ON_WRITE,
    TLS_OUTCOME_DONE,
    TlsConnection,
)

comptime SPIN_CAP: Int = 1 << 26
"""How many non-blocking calls a wait makes before it gives up."""

comptime _CHUNK = 4096


def _noop_sink_factory() -> NoopSink:
    return NoopSink(_placeholder=UInt8(0))


def lane(io_workers: Int = 2) raises -> PerCoreAsyncRuntime[NoopSink]:
    """The runtime whose I/O lane the stand-in servers run on, `io_workers` of them (each stand-in running at once
    holds one). `shutdown` it at the end of the test, after every server it started has been finished or cancelled."""
    var rt = PerCoreAsyncRuntime[NoopSink](placement=PLACEMENT_FIXED)
    rt.attach_workers(1, _noop_sink_factory, BACKEND_MOCK)
    rt.attach_io_workers(io_workers, _noop_sink_factory, BACKEND_MOCK)
    rt.start()
    return rt^


struct Bound(Movable):
    """A listener on 127.0.0.1 and the port the kernel gave it."""

    var listener: TcpListener
    var port: Int

    def __init__(out self, var listener: TcpListener, port: Int):
        self.listener = listener^
        self.port = port

    def into_listener(deinit self) -> TcpListener:
        """The listener, consuming the bound pair."""
        return self.listener^


def bind_loopback() raises -> Bound:
    """A listener on 127.0.0.1 at a port the kernel picks."""
    var listener = TcpListener.bind(inet_loopback_be(), UInt16(0), Int32(8))
    var port = Int(listener.local_port())
    return Bound(listener^, port)


def closed_port() raises -> Int:
    """A port of 127.0.0.1 nothing listens on: one the kernel gave a listener that is closed again."""
    var listener = TcpListener.bind(inet_loopback_be(), UInt16(0), Int32(1))
    var port = Int(listener.local_port())
    _ = listener^
    return port


struct _StopCell(Movable):
    var word: AtomicI64

    def __init__(out self):
        self.word = AtomicI64(Int64(0))


struct Stop(Copyable, Movable):
    """One flag that ends a server nobody calls. Copies share it."""

    var _cell: ArcPointer[_StopCell]

    def __init__(out self):
        self._cell = ArcPointer[_StopCell](_StopCell())

    def set(self):
        """Raises the flag."""
        _ = self._cell[].word.fetch_add(Int64(1))

    def is_set(self) -> Bool:
        """Whether the flag was raised."""
        return self._cell[].word.load() != Int64(0)


def _find(bytes: Span[UInt8, _], needle: String) -> Int:
    """The offset of the first `needle` in `bytes`, or -1."""
    var want = needle.as_bytes()
    var n = len(want)
    if n == 0:
        return 0
    for i in range(len(bytes) - n + 1):
        var same = True
        for j in range(n):
            if bytes[i + j] != want[j]:
                same = False
                break
        if same:
            return i
    return -1


def _text(bytes: Span[UInt8, _]) -> String:
    var out = String()
    for i in range(len(bytes)):
        out += chr(Int(bytes[i]))
    return out^


def _is_blank(b: UInt8) -> Bool:
    return b == UInt8(32) or b == UInt8(9)


def _trim(text: String) -> String:
    var bytes = text.as_bytes()
    var start = 0
    var end = len(bytes)
    while start < end and _is_blank(bytes[start]):
        start += 1
    while end > start and _is_blank(bytes[end - 1]):
        end -= 1
    return _text(bytes[start:end])


@fieldwise_init
struct RawRequest(Copyable, Movable):
    """One request as the stand-in read it: its head (the request line and the headers, as sent, without the blank
    line that ends them) and its body, as bytes."""

    var head: List[UInt8]
    var body: List[UInt8]

    def head_text(self) -> String:
        """The head as text, one byte to a character."""
        return _text(Span(self.head))

    def request_line(self) -> String:
        """The first line: `POST /path HTTP/1.1`."""
        var end = _find(Span(self.head), "\r\n")
        if end < 0:
            return self.head_text()
        return _text(Span(self.head)[0:end])

    def header(self, name: String) -> String:
        """The value of the header `name` (compared without case), or an empty string."""
        var text = self.head_text()
        var lines = text.split("\r\n")
        var want = name.lower()
        for i in range(1, len(lines)):
            var line = String(lines[i])
            var colon = _find(line.as_bytes(), ":")
            if colon > 0:
                var field = _text(line.as_bytes()[0:colon])
                if field.lower() == want:
                    return _trim(_text(line.as_bytes()[colon + 1 : len(line.as_bytes())]))
        return String()


def accept_one(listener: TcpListener, stop: Stop, cap: Int) raises -> Optional[Int32]:
    """The descriptor of the next client of `listener`, or `None` once `stop` is raised. Raises when no client came in
    `cap` tries."""
    for _ in range(cap):
        if stop.is_set():
            return Optional[Int32]()
        var r = listener.try_accept()
        if r.is_ready():
            return Optional[Int32](Int32(r.value()))
        if r.is_error():
            raise Error("stand-in: accept failed, errno " + String(r.value()))
    raise Error("stand-in: no client connected")


def handshake(mut conn: TlsConnection, cap: Int) -> Bool:
    """Drives the server handshake of `conn` to its end: whether it completed (false for a client that refused the
    certificate or sent no hello, or when `cap` tries were not enough)."""
    for _ in range(cap):
        var outcome = conn.handshake()
        if outcome == TLS_OUTCOME_DONE:
            return True
        if outcome != TLS_OUTCOME_BLOCKED_ON_READ and outcome != TLS_OUTCOME_BLOCKED_ON_WRITE:
            return False
    return False


def _copy(bytes: Span[UInt8, _]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(bytes)):
        out.append(bytes[i])
    return out^


def _content_length(head: Span[UInt8, _]) -> Int:
    """The Content-Length a request head gives; 0 when it has none."""
    var request = RawRequest(_copy(head), List[UInt8]())
    var text = request.header("content-length")
    var digits = text.as_bytes()
    var n = 0
    for i in range(len(digits)):
        n = n * 10 + (Int(digits[i]) - ord("0"))
    return n


def read_request(mut conn: TlsConnection, cap: Int) raises -> RawRequest:
    """One request from `conn`: its head, and the body its Content-Length gives."""
    var got = List[UInt8]()
    var head_end = -1
    var want = -1
    for _ in range(cap):
        if head_end < 0:
            head_end = _find(Span(got), "\r\n\r\n")
            if head_end >= 0:
                want = head_end + 4 + _content_length(Span(got)[0:head_end])
        if want >= 0 and len(got) >= want:
            return RawRequest(_copy(Span(got)[0:head_end]), _copy(Span(got)[head_end + 4 : want]))
        var buf = List[UInt8](capacity=_CHUNK)
        var r = conn.recv(buf, _CHUNK)
        if r[0] == TLS_OUTCOME_DONE:
            if r[1] == 0:
                raise Error("stand-in: the client closed before its request")
            for i in range(r[1]):
                got.append(buf[i])
        elif r[0] != TLS_OUTCOME_BLOCKED_ON_READ:
            raise Error("stand-in: the request could not be read")
    raise Error("stand-in: the request never ended")


def send_all(mut conn: TlsConnection, data: Span[UInt8, _], cap: Int) raises:
    """Sends every byte of `data` on `conn`."""
    var sent = 0
    for _ in range(cap):
        if sent == len(data):
            return
        var r = conn.send(data[sent:])
        if r[0] == TLS_OUTCOME_DONE:
            sent += r[1]
        elif r[0] != TLS_OUTCOME_BLOCKED_ON_WRITE:
            raise Error("stand-in: the answer could not be sent")
    raise Error("stand-in: the answer was never sent")
