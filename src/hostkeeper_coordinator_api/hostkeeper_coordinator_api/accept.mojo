# =============================================================================
# accept.mojo -- the accept, the PROXY header's bytes, the TLS handshake and the byte stream of a listener, over komira's primitives.
# =============================================================================
#
# What a listener (listen.mojo) does with a socket, each step a bounded spin on a non-blocking call (the model is the testkit's `JsonStandIn`, which cannot be
# imported here: `hostkeeper_testkit.loopback` is test-only): `accept_tcp` takes one waiting connection and names its peer, `FdBytes` reads exactly the bytes a
# PROXY header asks for from the raw socket (no byte past them), `handshake_tls` drives the server handshake, `TlsStream` reads and writes the connection's
# bytes (`ByteStream`; and, for a connection upgraded to a WebSocket, `PollStream`: reads and writes that never wait), `peer_of` reads the leaf of the client's certificate. Every wait ends at a deadline of komira's monotonic clock (`CLIENT_PATIENCE` of
# listen.mojo, one deadline for the header and the handshake) or at a spin cap, and no wait sleeps.
#
# Differences from the Rust, stated:
#   * tokio parks a task on a socket that is not ready; here the one thread that serves a listener spins on it, so a listener serves one connection at a
#     time, and the lanes that serve several are step H14's.
#   * The peer's address is read with `getpeername(2)`, the one call of this module that crosses an FFI boundary with a buffer; nothing in a signature of this
#     package is a pointer.
# =============================================================================

from std.ffi import external_call

from async_rt.reactor.socket_io import errno_is_would_block, try_recv
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from clock import MonotonicClock
from http_core.tls import (
    TLS_OUTCOME_BLOCKED_ON_READ,
    TLS_OUTCOME_BLOCKED_ON_WRITE,
    TLS_OUTCOME_DONE,
    TlsConnection,
    client_cert_chain,
)
from net.dns import IpAddr, SockAddr

from hostkeeper_coordinator_fleet.stream_port import POLL_WOULD_BLOCK, PollError, PollStream

from hostkeeper_coordinator_api.deadline import Deadline
from hostkeeper_coordinator_api.proxy_protocol import ByteSource, ProxyRefused
from hostkeeper_coordinator_api.types import Peer

comptime SPIN_CAP: Int = 1 << 26
"""How many non-blocking calls a wait makes at most, whatever the clock says."""

comptime _CHUNK = 4096
comptime _SOCKADDR_SIZE = 28


struct StreamError(Copyable, Equatable, Movable, Writable):
    """A connection that failed, or that was too slow; `message` says how."""

    var message: String

    def __init__(out self, message: String):
        self.message = message.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


trait ByteStream(Movable):
    """A connection's bytes, as the HTTP reader (serve_http.mojo) and the serve loop (listen.mojo) read and write them."""

    def read_some(mut self, mut dst: List[UInt8]) raises StreamError -> Int:
        """Appends the bytes that arrived (at least one) to `dst` and says how many; 0 when the peer has closed its end."""
        ...

    def write_all(mut self, data: Span[UInt8, _]) raises StreamError:
        """Writes every byte of `data`."""
        ...


# ---- the socket -----------------------------------------------------------------------------------------------------------------


struct Accepted(Movable):
    """One connection a listener took: the socket (closed when this ends), its descriptor and the address of its peer."""

    var socket: TcpStream
    var fd: Int32
    var remote: Optional[SockAddr]

    def __init__(out self, var socket: TcpStream, fd: Int32, var remote: Optional[SockAddr]):
        self.socket = socket^
        self.fd = fd
        self.remote = remote^


def peer_address(fd: Int32) -> Optional[SockAddr]:
    """The address and port of the peer of the socket `fd`, IPv4 or IPv6; none when it has none (`getpeername(2)` failed, or the socket is no TCP one)."""
    # FFI-BOUNDARY: `getpeername` writes at most `_SOCKADDR_SIZE` bytes of a sockaddr and its length into the two locals below and keeps neither pointer;
    # `fd` stays owned by the caller.
    var sa = Array[UInt8, _SOCKADDR_SIZE](fill=UInt8(0))
    var size = Array[UInt32, 1](fill=UInt32(_SOCKADDR_SIZE))
    var rc = external_call["getpeername", Int32](fd, sa.unsafe_ptr(), size.unsafe_ptr())
    if rc < Int32(0):
        return Optional[SockAddr]()
    var port = (UInt16(sa[2]) << 8) | UInt16(sa[3])
    var v4 = (sa[0] == 2 and sa[1] == 0) or (sa[0] == 16 and sa[1] == 2)
    if v4:
        var packed = UInt32(sa[4]) | (UInt32(sa[5]) << 8) | (UInt32(sa[6]) << 16) | (UInt32(sa[7]) << 24)
        return Optional[SockAddr](SockAddr(IpAddr(Int32(2), packed), port))
    var v6 = (sa[0] == 10 and sa[1] == 0) or (sa[0] == 28 and sa[1] == 30)
    if v6:
        var bytes = SIMD[DType.uint8, 16](0)
        for i in range(16):
            bytes[i] = sa[8 + i]
        return Optional[SockAddr](SockAddr(IpAddr.from_v6(bytes), port))
    return Optional[SockAddr]()


struct AcceptError(Copyable, Equatable, Movable, Writable):
    """An accept that failed for a reason that will not pass: the listening socket is broken."""

    var errno: Int

    def __init__(out self, errno: Int):
        self.errno = errno

    def __eq__(self, other: Self) -> Bool:
        return self.errno == other.errno

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("accept failed, errno ", self.errno)


def accept_tcp(listener: TcpListener) raises AcceptError -> Optional[Accepted]:
    """The connection that waits on `listener`, or none when none does (the call never waits). A failure that is the connection's own or will pass (a descriptor
    limit, an aborted connection) is none too; one that says the listening socket is broken (`EBADF`, `EINVAL`, `ENOTSOCK`, `EOPNOTSUPP`) is raised."""
    var result = listener.try_accept()
    if result.is_ready():
        var fd = Int32(result.value())
        return Optional[Accepted](Accepted(TcpStream(fd), fd, peer_address(fd)))
    if result.is_error():
        var code = Int(result.value())
        if code == 9 or code == 22 or code == 88 or code == 95:
            raise AcceptError(code)
    return Optional[Accepted]()


struct FdBytes(ByteSource, Movable):
    """The bytes of a raw socket, read exactly, for the PROXY header: never a byte more than asked, so the TLS handshake that follows finds its own."""

    var _fd: Int32
    var _clock: MonotonicClock
    var _deadline_ns: UInt64

    def __init__(out self, fd: Int32, deadline_ns: UInt64):
        self._fd = fd
        self._clock = MonotonicClock()
        self._deadline_ns = deadline_ns

    def read_exact(mut self, n: Int) raises ProxyRefused -> List[UInt8]:
        var out = List[UInt8]()
        var spins = 0
        while len(out) < n:
            var chunk = List[UInt8](length=n - len(out), fill=UInt8(0))
            var got = try_recv(self._fd, Span(chunk))
            if got > 0:
                for i in range(Int(got)):
                    out.append(chunk[i])
                continue
            if got == 0:
                raise ProxyRefused.io("the connection ended")
            if not errno_is_would_block(Int32(-got)):
                raise ProxyRefused.io("the connection failed, errno " + String(Int(-got)))
            spins += 1
            if spins >= SPIN_CAP or self._clock.now_ns() >= self._deadline_ns:
                raise ProxyRefused.io("nothing arrived in time")
        return out^


# ---- the handshake and the stream ---------------------------------------------------------------------------------------------


def handshake_tls(mut conn: TlsConnection, deadline_ns: UInt64) -> Bool:
    """Drives the server handshake of `conn` (its descriptor bound) to its end: whether it completed. A client that refuses the certificate, sends no hello,
    or is not done by `deadline_ns` of the monotonic clock gives false."""
    var clock = MonotonicClock()
    for _ in range(SPIN_CAP):
        var outcome = conn.handshake()
        if outcome == TLS_OUTCOME_DONE:
            return True
        if outcome != TLS_OUTCOME_BLOCKED_ON_READ and outcome != TLS_OUTCOME_BLOCKED_ON_WRITE:
            return False
        if clock.now_ns() >= deadline_ns:
            return False
    return False


def peer_of(conn: TlsConnection) raises -> Peer:
    """The peer of a connection whose handshake is done: the leaf of the certificate the client presented, none when it presented none. The address is the
    listener's to add."""
    var chain = client_cert_chain(conn)
    if len(chain) == 0:
        return Peer()
    return Peer(Optional[List[UInt8]](chain[0].copy()), Optional[String]())


struct TlsStream(ByteStream, Movable, PollStream):
    """The bytes of a TLS connection whose handshake is done. A read waits at most `patience_ns` for a byte; a write gives up when the peer has taken none for
    `patience_ns` (`Deadline`). It is also the `PollStream` an upgraded connection runs on: `try_read` and `try_write` never wait, and a connection
    that was upgraded has no deadline (the Rust's `Patience.release`: the stream is the one thing that is allowed to wait on the peer)."""

    var _conn: TlsConnection
    var _patience_ns: UInt64
    var _closed: Bool
    var _shut: Bool

    def __init__(out self, var conn: TlsConnection, patience_ns: UInt64):
        self._conn = conn^
        self._patience_ns = patience_ns
        self._closed = False
        self._shut = False

    def try_read(mut self, mut dst: List[UInt8], max: Int) raises PollError -> Int:
        if max < 1:
            raise PollError("a read must ask for at least one byte")
        if self._closed:
            raise PollError("the stream is closed")
        var buf = List[UInt8](capacity=_CHUNK)
        var r = self._conn.recv(buf, min(max, _CHUNK))
        if r[0] == TLS_OUTCOME_DONE:
            for i in range(r[1]):
                dst.append(buf[i])
            return r[1]
        if r[0] == TLS_OUTCOME_BLOCKED_ON_READ or r[0] == TLS_OUTCOME_BLOCKED_ON_WRITE:
            return POLL_WOULD_BLOCK
        raise PollError("the connection failed while it was read")

    def try_write(mut self, data: Span[UInt8, _]) raises PollError -> Int:
        if self._closed or self._shut:
            raise PollError("the stream is closed")
        if len(data) == 0:
            return 0
        var r = self._conn.send(data)
        if r[0] == TLS_OUTCOME_DONE:
            return r[1]
        if r[0] == TLS_OUTCOME_BLOCKED_ON_WRITE or r[0] == TLS_OUTCOME_BLOCKED_ON_READ:
            return 0
        raise PollError("the connection failed while it was written")

    def shutdown_write(mut self):
        if self._shut or self._closed:
            return
        self._shut = True
        _ = self._conn.shutdown()

    def close(mut self):
        if self._closed:
            return
        self._closed = True
        self.shutdown()

    def read_some(mut self, mut dst: List[UInt8]) raises StreamError -> Int:
        var clock = MonotonicClock()
        var started = clock.now_ns()
        for _ in range(SPIN_CAP):
            var buf = List[UInt8](capacity=_CHUNK)
            var r = self._conn.recv(buf, _CHUNK)
            if r[0] == TLS_OUTCOME_DONE:
                for i in range(r[1]):
                    dst.append(buf[i])
                return r[1]
            if r[0] != TLS_OUTCOME_BLOCKED_ON_READ:
                raise StreamError("the connection failed while it was read")
            if clock.now_ns() - started >= self._patience_ns:
                raise StreamError("the peer sent nothing in time")
        raise StreamError("the peer sent nothing in time")

    def write_all(mut self, data: Span[UInt8, _]) raises StreamError:
        var deadline = Deadline[MonotonicClock](MonotonicClock(), self._patience_ns)
        var sent = 0
        for _ in range(SPIN_CAP):
            if sent == len(data):
                return
            var r = self._conn.send(data[sent:])
            if r[0] == TLS_OUTCOME_DONE:
                sent += r[1]
                _ = deadline.limit(True)
            elif r[0] == TLS_OUTCOME_BLOCKED_ON_WRITE:
                if deadline.limit(False):
                    raise StreamError("the peer did not read its response in time")
            else:
                raise StreamError("the response could not be sent")
        raise StreamError("the peer did not read its response in time")

    def shutdown(mut self):
        """Ends the TLS session (close_notify), as far as the peer lets it be sent; a connection that cannot be shut down is dropped by its owner."""
        for _ in range(_CHUNK):
            var outcome = self._conn.shutdown()
            if outcome != TLS_OUTCOME_BLOCKED_ON_READ and outcome != TLS_OUTCOME_BLOCKED_ON_WRITE:
                return

    def protocol(self) -> Optional[String]:
        """The protocol the handshake agreed on (ALPN), if any."""
        return self._conn.negotiated_protocol()
