"""The dial of a Mac's Screen Sharing (`tcp_dial` and the test double `Dials` of the Rust module `device`): a closed set of two, the
real TCP dial and a fake whose outcomes a test gives, each answering a connection that is read and written without waiting.

The real dial connects to an IPv4 or an IPv6 address (as the Rust's connect does) and to a name, for which only an IPv4 answer of the
resolver is used. It is bounded by its connect timeout on the caller's lane: the connect is polled (`sleep_micros`) until it is made,
refused or the timeout passes, so the lane that calls it (step H14's) is held that long at most. The resolution of a name is the
system's and has no bound of its own here, where the Rust's timeout covers resolution and connection together."""

from std.memory import ArcPointer

from async_rt.reactor.socket_io import errno_is_already_connecting, errno_is_connected, errno_is_would_block, try_io_connect, try_recv, try_send
from async_rt.reactor.socket_setup import (
    get_so_error,
    sockaddr_in6_bytes,
    sockaddr_in_bytes,
    socket_tcp6_nonblocking,
    socket_tcp_nonblocking,
)
from clock import now_ns
from libc.owned_fd import OwnedFd
from net.dns import SockAddr, resolve_host
from hostkeeper_config.ip import IpAddr
from hostkeeper_console.address import Address
from hostkeeper_steps._sys import sleep_micros

from hostkeeper_coordinator_fleet.stream_port import DuplexConn, PollError, PollStream

comptime SCREEN_SHARING_PORT: Int = 5900
"""The port of a Mac's Screen Sharing."""
comptime DEFAULT_CONNECT_TIMEOUT_MS: Int = 5000
"""How long a connection may take to be made."""

comptime _REFUSED: Int = 111
"""The number of `ECONNREFUSED` on Linux."""


struct DialError(Copyable, Equatable, Movable, Writable):
    """Why a connection was not made: the device refused it (`REFUSED`: nothing listens at the port), or anything else (no route,
    no answer in time, a name that did not resolve)."""

    comptime REFUSED = 0
    comptime OTHER = 1

    var kind: Int
    var text: String

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Refused" if self.kind == Self.REFUSED else "Other", ": ", self.text)


struct TcpConn(Movable, PollStream):
    """One TCP connection over a non-blocking socket, closed with `close` or when dropped."""

    var _socket: Optional[OwnedFd]

    def __init__(out self, var socket: OwnedFd):
        self._socket = Optional[OwnedFd](socket^)

    def try_read(mut self, mut dst: List[UInt8], max: Int) raises PollError -> Int:
        if not self._socket or max < 1:
            raise PollError(String("the connection is closed"))
        var chunk = List[UInt8](length=max, fill=UInt8(0))
        var got = try_recv(self._socket.value().raw(), Span(chunk))
        if got >= Int64(0):
            for i in range(Int(got)):
                dst.append(chunk[i])
            return Int(got)
        var err = Int32(-Int(got))
        if errno_is_would_block(err):
            return -1
        raise PollError(String("the connection failed: error ", Int(err)))

    def try_write(mut self, data: Span[UInt8, _]) raises PollError -> Int:
        if not self._socket:
            raise PollError(String("the connection is closed"))
        var put = try_send(self._socket.value().raw(), data)
        if put >= Int64(0):
            return Int(put)
        var err = Int32(-Int(put))
        if errno_is_would_block(err):
            return 0
        raise PollError(String("the connection failed: error ", Int(err)))

    def shutdown_write(mut self):
        # The socket cannot end its writing alone at the pin; the stream ends by `close`.
        pass

    def close(mut self):
        self._socket = Optional[OwnedFd]()


struct DialedConn(Movable, PollStream):
    """The connection a dial made: a real one or the end of a fake's."""

    var _tcp: Optional[TcpConn]
    var _fake: Optional[DuplexConn]

    def __init__(out self, var tcp: TcpConn):
        self._tcp = Optional[TcpConn](tcp^)
        self._fake = Optional[DuplexConn]()

    def __init__(out self, var fake: DuplexConn):
        self._tcp = Optional[TcpConn]()
        self._fake = Optional[DuplexConn](fake^)

    def try_read(mut self, mut dst: List[UInt8], max: Int) raises PollError -> Int:
        if self._tcp:
            return self._tcp.value().try_read(dst, max)
        return self._fake.value().try_read(dst, max)

    def try_write(mut self, data: Span[UInt8, _]) raises PollError -> Int:
        if self._tcp:
            return self._tcp.value().try_write(data)
        return self._fake.value().try_write(data)

    def shutdown_write(mut self):
        if self._tcp:
            self._tcp.value().shutdown_write()
        else:
            self._fake.value().shutdown_write()

    def close(mut self):
        if self._tcp:
            self._tcp.value().close()
        else:
            self._fake.value().close()


struct _Outcome(Movable):
    var refused: Bool
    var failed: Bool
    var conn: Optional[DuplexConn]

    def __init__(out self, failed: Bool, refused: Bool, var conn: Optional[DuplexConn]):
        self.failed = failed
        self.refused = refused
        self.conn = conn^


struct _Dials(Movable):
    var outcomes: List[_Outcome]
    var dialled: List[String]

    def __init__(out self):
        self.outcomes = List[_Outcome]()
        self.dialled = List[String]()


struct Dial(Copyable, Movable):
    """How the coordinator reaches a Mac's Screen Sharing: `tcp` makes real connections, `fake` the ones a test queues (and, with
    none queued, refuses)."""

    comptime TCP = 0
    comptime FAKE = 1

    var kind: Int
    var port: Int
    var connect_ms: Int
    var _dials: ArcPointer[_Dials]

    def __init__(out self, kind: Int, port: Int, connect_ms: Int):
        self.kind = kind
        self.port = port
        self.connect_ms = connect_ms
        self._dials = ArcPointer[_Dials](_Dials())

    @staticmethod
    def tcp(port: Int, connect_ms: Int) -> Self:
        """The real dial: connects to `port` of the address, waiting at most `connect_ms`."""
        return Self(Self.TCP, port, connect_ms)

    @staticmethod
    def fake() -> Self:
        """The test double."""
        return Self(Self.FAKE, 0, 0)

    def expect_connection(self) -> DuplexConn:
        """The next dial of the fake succeeds; the answer is the device's end of the connection."""
        var ours = DuplexConn(1 << 16)
        var theirs = ours.peer()
        self._dials[].outcomes.append(_Outcome(False, False, Optional[DuplexConn](ours^)))
        return theirs^

    def expect_failure(self, refused: Bool):
        """The next dial of the fake fails, refused or not."""
        self._dials[].outcomes.append(_Outcome(True, refused, Optional[DuplexConn]()))

    def dialled(self) -> List[String]:
        """The addresses the fake was asked for, in order."""
        return self._dials[].dialled.copy()

    def connect(self, address: Address) raises DialError -> DialedConn:
        """A connection to the device at `address`."""
        if self.kind == Self.FAKE:
            return self._fake_connect(address)
        return self._tcp_connect(address)

    def _fake_connect(self, address: Address) raises DialError -> DialedConn:
        self._dials[].dialled.append(String(address))
        if len(self._dials[].outcomes) == 0:
            raise DialError(DialError.REFUSED, String("nothing is queued"))
        var next = self._dials[].outcomes.pop(0)
        if next.failed:
            raise DialError(DialError.REFUSED if next.refused else DialError.OTHER, String("a queued failure"))
        return DialedConn(next.conn.take())

    def _tcp_connect(self, address: Address) raises DialError -> DialedConn:
        var sockaddr = List[UInt8]()
        var v6 = False
        var ip = address.ip()
        if ip:
            v6 = not ip.value().is_v4()
            sockaddr = sockaddr_of(ip.value(), self.port)
        else:
            # A name is resolved by the system resolver, which this call cannot cut short: the bound of the Rust (the whole connect,
            # resolution included, within the timeout) holds here only for the connection that follows. Only an IPv4 answer is used.
            var found = List[SockAddr]()
            try:
                found = resolve_host(String(address), UInt16(self.port))
            except e:
                raise DialError(DialError.OTHER, String(e))
            sockaddr = sockaddr_of_answer(found, self.port)
        var raw = Int32(-1)
        try:
            raw = socket_tcp6_nonblocking() if v6 else socket_tcp_nonblocking()
        except e:
            raise DialError(DialError.OTHER, String(e))
        var socket = OwnedFd(raw)
        var limit = now_ns() + UInt64(self.connect_ms) * UInt64(1_000_000)
        var step = try_io_connect(raw, Span(sockaddr))
        while not step.is_ready():
            if step.is_error():
                var err = Int32(Int(step.value()))
                if errno_is_connected(err):
                    var pending = Int32(0)
                    try:
                        pending = get_so_error(raw)
                    except e:
                        raise DialError(DialError.OTHER, String(e))
                    if pending != Int32(0):
                        raise _failure(Int(pending))
                    break
                if not errno_is_already_connecting(err):
                    raise _failure(Int(err))
            if now_ns() >= limit:
                raise DialError(DialError.OTHER, String("the connection timed out"))
            sleep_micros(UInt32(200))
            step = try_io_connect(raw, Span(sockaddr))
        return DialedConn(TcpConn(socket^))


def sockaddr_of(ip: IpAddr, port: Int) -> List[UInt8]:
    """The socket address the dial connects to: a `sockaddr_in` of an IPv4 address and a `sockaddr_in6` of an IPv6 one (which is
    never turned into an IPv4 address)."""
    var octets = ip.octets()
    var out = List[UInt8]()
    if ip.is_v4():
        var be = UInt32(0)
        for i in range(4):
            be |= UInt32(octets[i]) << UInt32(8 * i)
        var raw = sockaddr_in_bytes(be, UInt16(port))
        for i in range(16):
            out.append(raw[i])
        return out^
    var bytes = SIMD[DType.uint8, 16](0)
    for i in range(16):
        bytes[i] = octets[i]
    var raw6 = sockaddr_in6_bytes(bytes, UInt16(port))
    for i in range(28):
        out.append(raw6[i])
    return out^


def sockaddr_of_answer(found: List[SockAddr], port: Int) raises DialError -> List[UInt8]:
    """The socket address of the first IPv4 record of a resolver's answer; an answer with none is an error."""
    for i in range(len(found)):
        if found[i].ip.is_ipv4():
            var raw = sockaddr_in_bytes(found[i].ip.v4_be, UInt16(port))
            var out = List[UInt8]()
            for k in range(16):
                out.append(raw[k])
            return out^
    raise DialError(DialError.OTHER, String("the name has no IPv4 address"))


def _failure(errno: Int) -> DialError:
    return DialError(DialError.REFUSED if errno == _REFUSED else DialError.OTHER, String("error ", errno))
