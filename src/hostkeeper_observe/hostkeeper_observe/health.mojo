# =============================================================================
# health.mojo -- the real health probe: one HTTP/1.1 GET over a transport (`Connect`), read to at most `MAX_REPLY_BYTES`, with
# no redirect followed.
# =============================================================================
#
# The port of crates/hostkeeper-observe/src/health.rs. The probe writes the request, reads until the header block ends, the
# cap is reached or the peer closes, then drops the connection; only the status line is judged. When the status is not 2xx it
# reads on, past the header block, until `MAX_BODY_BYTES` of the body are in, the cap is reached, the peer closes or a read
# fails, and the reply carries those first bytes of the body (a job agent's `503 not placeable: <reason>`); a read that fails
# there leaves the answer as it is. A 3xx is an answer like any other (and is not healthy): its `Location` is never read. The
# transport is a port so the tests drive this code with an in-memory peer; the daemon uses `TcpConnect`.
#
# Deviations from the Rust:
# - A transport failure is an `IoError` (`hostkeeper_steps._sys`), and the Rust `ErrorKind` that classifies it is read from
#   its operating-system error number: ECONNREFUSED, ECONNRESET, ECONNABORTED, ENOTCONN, EPIPE, ETIMEDOUT, EAGAIN,
#   EHOSTUNREACH, ENETUNREACH and EADDRNOTAVAIL mean the peer did not answer; `UnexpectedEof` has no number (the end of a
#   stream is a read of 0 bytes, which ends the reading as in the Rust). The numbers differ between Linux and macOS, so each
#   has a function of the platform.
# - `Connect` has an associated type, the stream it opens, where the Rust boxes a `dyn Duplex`; a `Duplex` reads into a list
#   (`read` appends at most `cap` bytes) and writes all of a list (`write_all`), where the Rust `Read` and `Write` take
#   slices.
# - `TcpConnect` dials IPv4 only (komira has no IPv6 dial: it waits for the IPv6 dial of komira's later step), and an IPv6
#   health URL is a probe that was not made, said in its error. The deadline is kept by komira's monotonic clock: a connect
#   that has not finished within `connect_ms` fails with ETIMEDOUT, and a read or a write that has not finished within
#   `read_ms` fails with ETIMEDOUT too (the Rust socket timeouts give EAGAIN; both mean the peer did not answer).
#   The connect is retried on a short pause until it is made, refused or out of time.
# - The socket is closed when its stream is dropped (`OwnedFd`).
# =============================================================================

from async_rt.reactor.socket_io import (
    errno_is_already_connecting,
    errno_is_connected,
    errno_is_would_block,
    try_io_connect,
    try_recv,
    try_send,
)
from async_rt.reactor.socket_setup import (
    get_so_error,
    inet_loopback_be,
    sockaddr_in_bytes,
    socket_tcp_nonblocking,
    wait_readable,
)
from clock import now_ns
from libc.owned_fd import OwnedFd
from std.sys.info import CompilationTarget

from hostkeeper_observe.error import ObserveError
from hostkeeper_observe.limits import MAX_HEALTH_BODY
from hostkeeper_observe.ports import Deadline, HealthClient, HealthReply
from hostkeeper_observe.url import HealthAddr, HealthUrl
from hostkeeper_steps._sys import IoError, sleep_micros
from hostkeeper_steps._text import is_utf8

comptime MAX_REPLY_BYTES: Int = 4096
"""The most bytes of a reply the probe reads."""

comptime MAX_BODY_BYTES: Int = MAX_HEALTH_BODY
"""The most bytes of the body of a reply that is not 2xx the probe keeps: the bound of the heartbeat's `health_body`."""

comptime IPV6_TEXT: String = "komira dials IPv4 only: an IPv6 health URL waits for its IPv6 dial"
"""Why an IPv6 health URL is a probe that was not made."""


def _by_platform(linux: Int, macos: Int) -> Int:
    """`linux` on Linux, `macos` on a Mac."""
    comptime if CompilationTarget.is_macos():
        return macos
    else:
        return linux


def errno_econnrefused() -> Int:
    """ECONNREFUSED on this platform."""
    return _by_platform(111, 61)


def errno_econnreset() -> Int:
    """ECONNRESET on this platform."""
    return _by_platform(104, 54)


def errno_econnaborted() -> Int:
    """ECONNABORTED on this platform."""
    return _by_platform(103, 53)


def errno_enotconn() -> Int:
    """ENOTCONN on this platform."""
    return _by_platform(107, 57)


def errno_epipe() -> Int:
    """EPIPE on this platform."""
    return 32


def errno_etimedout() -> Int:
    """ETIMEDOUT on this platform."""
    return _by_platform(110, 60)


def errno_eagain() -> Int:
    """EAGAIN (and EWOULDBLOCK) on this platform."""
    return _by_platform(11, 35)


def errno_ehostunreach() -> Int:
    """EHOSTUNREACH on this platform."""
    return _by_platform(113, 65)


def errno_enetunreach() -> Int:
    """ENETUNREACH on this platform."""
    return _by_platform(101, 51)


def errno_eaddrnotavail() -> Int:
    """EADDRNOTAVAIL on this platform."""
    return _by_platform(99, 49)


def errno_eintr() -> Int:
    """EINTR on this platform."""
    return 4


trait Duplex(Deinitable, Movable):
    """A connection: bytes both ways."""

    def read(mut self, mut buf: List[UInt8], cap: Int) raises IoError -> Int:
        """Appends at most `cap` bytes the peer sent to `buf`, and says how many; 0 is the end of the stream."""
        ...

    def write_all(mut self, data: List[UInt8]) raises IoError:
        """Writes all of `data`."""
        ...


trait Connect(Copyable, Deinitable, Movable):
    """Opens a connection to an address, its reads and writes bounded by the deadline."""

    comptime Stream: Duplex
    """The connection this transport opens."""

    def connect(self, addr: HealthAddr, deadline: Deadline) raises IoError -> Self.Stream:
        """Connects to `addr`."""
        ...


struct _TcpStream(Duplex, Movable):
    """One TCP connection of `TcpConnect`: a non-blocking socket, closed when the stream is dropped."""

    var socket: OwnedFd
    """The socket."""
    var read_ms: UInt64
    """How long one read or write may wait."""

    def __init__(out self, var socket: OwnedFd, read_ms: UInt64):
        self.socket = socket^
        self.read_ms = read_ms

    def read(mut self, mut buf: List[UInt8], cap: Int) raises IoError -> Int:
        if cap <= 0:
            return 0
        var chunk = List[UInt8](length=cap, fill=UInt8(0))
        var limit = now_ns() + self.read_ms * UInt64(1_000_000)
        while True:
            var got = try_recv(self.socket.raw(), Span(chunk))
            if got >= Int64(0):
                for i in range(Int(got)):
                    buf.append(chunk[i])
                return Int(got)
            var err = Int32(-Int(got))
            if not errno_is_would_block(err):
                raise IoError.os(Int(err))
            var now = now_ns()
            if now >= limit:
                raise IoError.os(errno_etimedout())
            var left = Int((limit - now + UInt64(999_999)) // UInt64(1_000_000))
            try:
                _ = wait_readable(self.socket.raw(), Int32(-1), left)
            except e:
                raise IoError.other(String(e))

    def write_all(mut self, data: List[UInt8]) raises IoError:
        var sent = 0
        var limit = now_ns() + self.read_ms * UInt64(1_000_000)
        while sent < len(data):
            var put = try_send(self.socket.raw(), Span(data)[sent:])
            if put >= Int64(0):
                sent += Int(put)
                continue
            var err = Int32(-Int(put))
            if not errno_is_would_block(err):
                raise IoError.os(Int(err))
            if now_ns() >= limit:
                raise IoError.os(errno_etimedout())
            sleep_micros(UInt32(500))


struct TcpConnect(Connect, Copyable, Movable):
    """The real transport: TCP over komira's non-blocking sockets, with the deadline as the time to connect and as the time
    each read and write may wait."""

    comptime Stream = _TcpStream
    """The connection this transport opens."""

    def __init__(out self):
        pass

    def connect(self, addr: HealthAddr, deadline: Deadline) raises IoError -> _TcpStream:
        if addr.is_v6:
            raise IoError.own(IoError.OTHER, IPV6_TEXT)
        var raw = Int32(-1)
        try:
            raw = socket_tcp_nonblocking()
        except e:
            raise IoError.other(String(e))
        var socket = OwnedFd(raw)
        var sockaddr = sockaddr_in_bytes(inet_loopback_be(), addr.port)
        var limit = now_ns() + deadline.connect_ms * UInt64(1_000_000)
        var step = try_io_connect(raw, Span(sockaddr))
        while not step.is_ready():
            if step.is_error():
                var err = Int32(Int(step.value()))
                if errno_is_connected(err):
                    # A connect that was under way has ended: the socket says whether it was made.
                    var pending = Int32(0)
                    try:
                        pending = get_so_error(raw)
                    except e:
                        raise IoError.other(String(e))
                    if pending != Int32(0):
                        raise IoError.os(Int(pending))
                    break
                if not errno_is_already_connecting(err):
                    raise IoError.os(Int(err))
            if now_ns() >= limit:
                raise IoError.os(errno_etimedout())
            sleep_micros(UInt32(200))
            step = try_io_connect(raw, Span(sockaddr))
        return _TcpStream(socket^, deadline.read_ms)


struct HttpHealthClient[C: Connect](Copyable, HealthClient, Movable):
    """The health probe over a transport."""

    var connect: Self.C
    """The transport the probe connects through."""

    def __init__(out self, var connect: Self.C):
        self.connect = connect^

    def _open(self, url: HealthUrl, deadline: Deadline) raises ObserveError -> Self.C.Stream:
        """The connection to the address of `url`; a failure to make it is classified."""
        try:
            return self.connect.connect(url.addr(), deadline)
        except e:
            raise _classify(url, e)

    def get(self, url: HealthUrl, deadline: Deadline) raises ObserveError -> HealthReply:
        var stream = self._open(url, deadline)
        try:
            stream.write_all(_bytes_of(url.request()))
        except e:
            raise _classify(url, e)
        var reply = List[UInt8]()
        var stopped = Optional[IoError]()
        while len(reply) < MAX_REPLY_BYTES and not _read_enough(reply):
            try:
                var n = stream.read(reply, MAX_REPLY_BYTES - len(reply))
                if n == 0:
                    break
            except e:
                if e.errno == errno_eintr():
                    continue
                stopped = Optional[IoError](e^)
                break
        var filled = len(reply)
        var status = _status_code(reply)
        if not status:
            var why = String("the reply has no HTTP status line")
            if stopped:
                why = String(stopped.value())
            raise ObserveError.unreachable(String(url), why)
        var body_at = _header_end(reply)
        var body_bytes_read = 0
        var body = List[UInt8]()
        if body_at >= 0:
            body_bytes_read = filled - body_at
            if not _is_2xx(status.value()):
                for i in range(body_at, min(filled, body_at + MAX_BODY_BYTES)):
                    body.append(reply[i])
        return HealthReply(status.value(), body_bytes_read, body^)


def _bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _classify(url: HealthUrl, e: IoError) -> ObserveError:
    """A transport error is `Unreachable` when it says the peer did not answer, and `Probe` (the probe could not be made)
    otherwise."""
    var code = e.errno
    var peer = (
        code == errno_econnrefused()
        or code == errno_econnreset()
        or code == errno_econnaborted()
        or code == errno_enotconn()
        or code == errno_epipe()
        or code == errno_etimedout()
        or code == errno_eagain()
        or code == errno_ehostunreach()
        or code == errno_enetunreach()
        or code == errno_eaddrnotavail()
    )
    if peer:
        return ObserveError.unreachable(String(url), String(e))
    return ObserveError.probe(String(url), String(e))


def _read_enough(reply: List[UInt8]) -> Bool:
    """Whether the probe has read all it reads of `reply`: its header block, and for a status that is not 2xx
    `MAX_BODY_BYTES` of the body after it."""
    var end = _header_end(reply)
    if end < 0:
        return False
    var status = _status_code(reply)
    if status and not _is_2xx(status.value()):
        return len(reply) - end >= MAX_BODY_BYTES
    return True


def _is_2xx(status: UInt16) -> Bool:
    """Whether `status` is 2xx."""
    return status >= UInt16(200) and status <= UInt16(299)


def _find(reply: List[UInt8], first: UInt8, second: UInt8, third: UInt8, fourth: UInt8, width: Int) -> Int:
    """Where the first run of the `width` bytes `first`, `second`, ... starts in `reply`, -1 when there is none."""
    var want = List[UInt8]()
    want.append(first)
    want.append(second)
    want.append(third)
    want.append(fourth)
    for at in range(len(reply) - width + 1):
        var same = True
        for k in range(width):
            if reply[at + k] != want[k]:
                same = False
                break
        if same:
            return at
    return -1


def _header_end(reply: List[UInt8]) -> Int:
    """Where the header block ends (after its blank line), -1 if it has not."""
    var at = _find(reply, UInt8(13), UInt8(10), UInt8(13), UInt8(10), 4)
    if at < 0:
        return -1
    return at + 4


def _status_code(reply: List[UInt8]) -> Optional[UInt16]:
    """The status code of a reply that starts with an HTTP/1.0 or HTTP/1.1 status line."""
    var end = _find(reply, UInt8(13), UInt8(10), UInt8(0), UInt8(0), 2)
    if end < 0:
        return Optional[UInt16]()
    var line = List[UInt8]()
    for i in range(end):
        line.append(reply[i])
    if not is_utf8(Span(line)):
        return Optional[UInt16]()
    var space = -1
    for i in range(len(line)):
        if line[i] == UInt8(ord(" ")):
            space = i
            break
    if space < 0:
        return Optional[UInt16]()
    var version = String(unsafe_from_utf8=Span(line)[0:space])
    if version != "HTTP/1.0" and version != "HTTP/1.1":
        return Optional[UInt16]()
    # The code is what follows the first space, up to the next space or the end of the line.
    var stop = len(line)
    for i in range(space + 1, len(line)):
        if line[i] == UInt8(ord(" ")):
            stop = i
            break
    if stop - (space + 1) != 3:
        return Optional[UInt16]()
    var code = 0
    for i in range(space + 1, stop):
        var d = Int(line[i])
        if d < ord("0") or d > ord("9"):
            return Optional[UInt16]()
        code = code * 10 + (d - ord("0"))
    return Optional[UInt16](UInt16(code))
