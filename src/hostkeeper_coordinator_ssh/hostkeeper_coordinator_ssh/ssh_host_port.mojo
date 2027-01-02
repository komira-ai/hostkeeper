# =============================================================================
# ssh_host_port.mojo -- the connection of a tunnel to its host's sshd: the real one over TCP, the in-memory one, and the dialer.
# =============================================================================
#
# What the Rust does with a tokio `TcpStream` (`Tunnels::dial`, then `read`, `write` and `shutdown` on it) is, here, a stream whose
# reads and writes never wait (the fleet package's `PollStream`: the relay is a step function the caller drives, design decision 1)
# and a dialer. `TcpHost` is the stream over a non-blocking socket of komira's `async_rt`; `DuplexConn` (the fleet package) is the
# in-memory one a test hands the relay; `HostConn` is the closed set of the two, so that the coordinator's tunnels take no type
# parameter for it. `Dialer` is the real dial, or, in a test, a queue of connections to hand out.
#
# `Dialer.dial` reads the address as an IP address exactly as Rust's `IpAddr` parser does (no host name, no zone), connects to it at
# the port within the time given (the dial waits in slices of a millisecond on the socket until it is connected, refused or the time
# is out), and turns Nagle's algorithm off. It answers none, and logs why, when the address is no IP address, the connection is
# refused or the host does not answer in time.
#
# Differences from the Rust code:
# - A dial waits for the connection on the calling lane (it spins in slices of a millisecond), for `dial_timeout` at most, which is the
#   flag `--ssh-dial-timeout-s`; the Rust dials on a task under a timeout. Where the dial runs is for step H14's lanes to decide: the
#   one that drives the tunnels runs it where waiting is allowed.
# - A `shutdown` of the write half that fails is not answered at once (the stream's `shutdown_write` answers nothing); the next read
#   of the socket raises with its words, and the relay ends the tunnel `error`, as Rust does for a failed `shutdown`.
# - The words of an operating system error are `os error <n>`.
# =============================================================================

from std.memory import ArcPointer

from async_rt.reactor.socket_io import (
    errno_is_already_connecting,
    TryIoResult,
    errno_is_connected,
    try_io_connect,
    try_io_read,
    try_io_write,
)
from async_rt.reactor.socket_setup import (
    get_so_error,
    set_tcp_nodelay,
    shutdown_write as shutdown_fd,
    sockaddr_in6_bytes,
    sockaddr_in_bytes,
    socket_tcp6_nonblocking,
    socket_tcp_nonblocking,
    wait_readable,
)
from clock import now_ns
from libc.owned_fd import OwnedFd
from log import ArgStr, ArgU64, Field, warn
from net.dns import SockAddr
from net.tcp import parse_sock_addr

from hostkeeper_coordinator_fleet.stream_port import DuplexConn, POLL_WOULD_BLOCK, PollError, PollStream


def _os_error(errno: Int) -> PollError:
    return PollError("os error " + String(errno))


struct TcpHost(Movable, PollStream):
    """A connected, non-blocking TCP socket."""

    var _fd: Optional[OwnedFd]
    var _shut_error: String
    """Why the shutdown of the write half failed; the next read raises it."""

    def __init__(out self, var fd: OwnedFd):
        self._fd = Optional[OwnedFd](fd^)
        self._shut_error = String()

    def fd(self) -> Int32:
        """The raw descriptor (-1 once closed): what a test that stands for the host on the other end of a socket reads and writes."""
        if self._fd:
            return self._fd.value().raw()
        return -1

    def try_read(mut self, mut dst: List[UInt8], max: Int) raises PollError -> Int:
        if max < 1:
            raise PollError("a read must ask for at least one byte")
        if not self._fd:
            raise PollError("the stream is closed")
        if self._shut_error.byte_length() > 0:
            raise PollError(self._shut_error)
        var chunk = List[UInt8](length=max, fill=0)
        var got = try_io_read(self._fd.value().raw(), Span(chunk))
        if got.is_would_block():
            return POLL_WOULD_BLOCK
        if got.is_error():
            raise _os_error(Int(got.value()))
        var n = Int(got.value())
        for i in range(n):
            dst.append(chunk[i])
        return n

    def try_write(mut self, data: Span[UInt8, _]) raises PollError -> Int:
        if not self._fd:
            raise PollError("the stream is closed")
        var put = try_io_write(self._fd.value().raw(), data)
        if put.is_would_block():
            return 0
        if put.is_error():
            raise _os_error(Int(put.value()))
        return Int(put.value())

    def shutdown_write(mut self):
        if not self._fd:
            return
        try:
            shutdown_fd(self._fd.value().raw())
        except e:
            self._shut_error = String(e)

    def close(mut self):
        self._fd = Optional[OwnedFd]()


struct HostConn(Movable, PollStream):
    """A host's connection: a TCP socket or, in a test, one end of an in-memory pair; exactly one is set."""

    var tcp: Optional[TcpHost]
    var memory: Optional[DuplexConn]

    def __init__(out self, var tcp: TcpHost):
        self.tcp = Optional[TcpHost](tcp^)
        self.memory = Optional[DuplexConn]()

    def __init__(out self, var memory: DuplexConn):
        self.tcp = Optional[TcpHost]()
        self.memory = Optional[DuplexConn](memory^)

    def try_read(mut self, mut dst: List[UInt8], max: Int) raises PollError -> Int:
        if self.tcp:
            return self.tcp.value().try_read(dst, max)
        return self.memory.value().try_read(dst, max)

    def try_write(mut self, data: Span[UInt8, _]) raises PollError -> Int:
        if self.tcp:
            return self.tcp.value().try_write(data)
        return self.memory.value().try_write(data)

    def shutdown_write(mut self):
        if self.tcp:
            self.tcp.value().shutdown_write()
        else:
            self.memory.value().shutdown_write()

    def close(mut self):
        if self.tcp:
            self.tcp.value().close()
        else:
            self.memory.value().close()


def _connect(address: String, port: UInt16, wait_ms: UInt64) raises PollError -> TcpHost:
    """A socket connected to the IP address `address` at `port` within `wait_ms`, with Nagle's algorithm off."""
    var to: SockAddr
    try:
        if ":" in address:
            to = parse_sock_addr("[" + address + "]:" + String(Int(port)))
        else:
            to = parse_sock_addr(address + ":" + String(Int(port)))
    except:
        raise PollError("the address of a host is no IP address")
    var v6 = to.ip.is_ipv6()
    var raw = Int32(-1)
    try:
        if v6:
            raw = socket_tcp6_nonblocking()
        else:
            raw = socket_tcp_nonblocking()
    except e:
        raise PollError(String(e))
    var socket = OwnedFd(raw)
    var v4_addr = sockaddr_in_bytes(to.ip.v4_be, port)
    var v6_addr = sockaddr_in6_bytes(to.ip.v6, port)
    var limit = now_ns() + wait_ms * UInt64(1_000_000)
    while True:
        var step: TryIoResult
        if v6:
            step = try_io_connect(raw, Span(v6_addr))
        else:
            step = try_io_connect(raw, Span(v4_addr))
        if step.is_ready():
            break
        if step.is_error():
            var err = Int32(Int(step.value()))
            if errno_is_connected(err):
                break
            if not errno_is_already_connecting(err):
                raise _os_error(Int(err))
        if now_ns() >= limit:
            raise PollError("timed out")
        # A connection that is refused makes the socket readable at once; one that is made does not, and the slice ends.
        try:
            _ = wait_readable(raw, Int32(-1), 1)
        except e:
            raise PollError(String(e))
    var pending = Int32(0)
    try:
        pending = get_so_error(raw)
    except e:
        raise PollError(String(e))
    if pending != Int32(0):
        raise _os_error(Int(pending))
    try:
        set_tcp_nodelay(raw)
    except:
        pass  # A keystroke is a small write that goes out at once; a failure here costs latency only.
    return TcpHost(socket^)


struct _Scripted(Movable):
    var conns: List[DuplexConn]
    """The connections to hand out, in order."""
    var dialed: List[String]
    """What was asked for, as `address:port`."""

    def __init__(out self):
        self.conns = List[DuplexConn]()
        self.dialed = List[String]()


struct Dialer(Copyable, Movable):
    """How a tunnel reaches its host: over TCP, or, in a test, by taking the next connection of a queue."""

    var _scripted: Optional[ArcPointer[_Scripted]]

    def __init__(out self):
        """The real dial, over TCP."""
        self._scripted = Optional[ArcPointer[_Scripted]]()

    @staticmethod
    def scripted() -> Dialer:
        """A dialer that hands out the connections pushed to it, each to one dial, and fails a dial when none is left. Copies share
        the queue."""
        var dialer = Dialer()
        dialer._scripted = Optional[ArcPointer[_Scripted]](ArcPointer[_Scripted](_Scripted()))
        return dialer^

    def push(self, var conn: DuplexConn):
        """Queues the end of an in-memory pair for the next dial to get (a scripted dialer only)."""
        if self._scripted:
            self._scripted.value()[].conns.append(conn^)

    def dialed(self) -> List[String]:
        """The `address:port` of each dial of a scripted dialer, in order."""
        if self._scripted:
            return self._scripted.value()[].dialed.copy()
        return List[String]()

    def dial(self, address: String, port: UInt16, timeout_ms: UInt64) -> Optional[HostConn]:
        """The connection to `address` at `port`, or none (logged) when the address is no IP address, the connection fails or it
        is not made within `timeout_ms`."""
        if self._scripted:
            ref script = self._scripted.value()[]
            script.dialed.append(address + ":" + String(Int(port)))
            if len(script.conns) == 0:
                warn["a host's sshd could not be reached", "hostkeeper_coordinator_ssh"](
                    Field("to", ArgStr(address)), Field("why", ArgStr(String("no connection is scripted")))
                )
                return Optional[HostConn]()
            var conn = script.conns.pop(0)
            return Optional[HostConn](HostConn(conn^))
        try:
            return Optional[HostConn](HostConn(_connect(address, port, timeout_ms)))
        except why:
            if why.why == "the address of a host is no IP address":
                warn["the address of a host is no IP address", "hostkeeper_coordinator_ssh"](Field("address", ArgStr(address)))
            elif why.why == "timed out":
                warn["a host's sshd did not answer in time", "hostkeeper_coordinator_ssh"](
                    Field("to", ArgStr(address)), Field("port", ArgU64(UInt64(port)))
                )
            else:
                warn["a host's sshd could not be reached", "hostkeeper_coordinator_ssh"](
                    Field("to", ArgStr(address)), Field("why", ArgStr(why.why))
                )
            return Optional[HostConn]()
