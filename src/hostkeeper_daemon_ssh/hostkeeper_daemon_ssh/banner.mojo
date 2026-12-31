# =============================================================================
# banner.mojo -- the check that sshd answers at an address: connect to it and read the first four bytes, which must be `SSH-`.
# =============================================================================
#
# The port of `SshHost::banner` of `SystemHost` in crates/hostkeeper-daemon/src/ssh_host.rs (`TcpStream::connect_timeout`, a read
# timeout, `read_exact` of four bytes). `ssh_host` calls `read_banner` from `SystemHost.banner`. An address that is not an IP
# address is refused with `the listen address is not an IP address`; a connection that cannot be made says `no connection: <e>`;
# four bytes that cannot be read say `no banner: <e>`; four bytes that are not `SSH-` say `the banner is not SSH`.
#
# Deviations from the Rust:
# - The socket is komira's non-blocking one (`async_rt.reactor`), driven as `TcpConnect` of hostkeeper_observe does it: the
#   connect is retried on a short pause until it is made, refused or `wait_ms` is out (ETIMEDOUT), and the read waits with
#   `wait_readable` for what is left of `wait_ms` counted from the start of the read, where Rust's read timeout (EAGAIN) counts
#   each read. The socket is closed when its `OwnedFd` is dropped.
# - Rust's `IpAddr` parser is written here (`_parse_ip`): dotted decimal without leading zeros, and the hexadecimal groups of
#   IPv6 with one `::` and an IPv4 tail. A zone (`%eth0`) is no IP address, as in Rust.
# - An error of the operating system is written `<name> (os error <n>)` by `IoError.os` of hostkeeper_steps, whose names come
#   from the C library; an end of stream before four bytes says `failed to fill whole buffer`, as Rust's `read_exact`.
# =============================================================================

from async_rt.reactor.socket_io import (
    errno_is_already_connecting,
    errno_is_connected,
    errno_is_would_block,
    TryIoResult,
    try_io_connect,
    try_recv,
)
from async_rt.reactor.socket_setup import (
    get_so_error,
    sockaddr_in6_bytes,
    sockaddr_in_bytes,
    socket_tcp6_nonblocking,
    socket_tcp_nonblocking,
    wait_readable,
)
from clock import now_ns
from libc.owned_fd import OwnedFd

from hostkeeper_observe.health import errno_etimedout
from hostkeeper_steps._sys import IoError, sleep_micros

from hostkeeper_daemon_ssh.ssh_effective import Listen

comptime NOT_AN_IP = "the listen address is not an IP address"
"""What an address that is not an IP address is refused with."""

comptime NOT_SSH = "the banner is not SSH"
"""What four bytes that are not `SSH-` are refused with."""

comptime _HEAD: Int = 4
"""How many bytes of the banner are read."""


struct _Ip(Copyable, Movable):
    """An IP address: IPv4 as the `ip_be` of komira's `sockaddr_in_bytes`, IPv6 as its sixteen bytes."""

    var v6: Bool
    """Whether the address is IPv6."""
    var v4: UInt32
    """The IPv4 address, its first octet in the lowest byte; 0 for an IPv6 address."""
    var v6_bytes: SIMD[DType.uint8, 16]
    """The IPv6 address in network order; zeros for an IPv4 address."""

    def __init__(out self, v6: Bool, v4: UInt32, v6_bytes: SIMD[DType.uint8, 16]):
        self.v6 = v6
        self.v4 = v4
        self.v6_bytes = v6_bytes


def _digit(b: UInt8) -> Int:
    """The value of the hexadecimal digit `b`; -1 for a byte that is none."""
    if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
        return Int(b) - ord("0")
    if b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
        return Int(b) - ord("a") + 10
    if b >= UInt8(ord("A")) and b <= UInt8(ord("F")):
        return Int(b) - ord("A") + 10
    return -1


def _octets(text: String) -> Optional[List[UInt8]]:
    """The four octets of the dotted decimal `text`: each of one to three digits, no leading zero, at most 255."""
    var parts = text.split(".")
    if len(parts) != 4:
        return None
    var out = List[UInt8]()
    for part in parts:
        var bytes = part.as_bytes()
        if len(bytes) == 0 or len(bytes) > 3:
            return None
        if len(bytes) > 1 and bytes[0] == UInt8(ord("0")):
            return None
        var value = 0
        for b in bytes:
            if b < UInt8(ord("0")) or b > UInt8(ord("9")):
                return None
            value = value * 10 + Int(b) - ord("0")
        if value > 255:
            return None
        out.append(UInt8(value))
    return Optional[List[UInt8]](out^)


def _groups(text: String) -> Optional[List[Int]]:
    """The 16-bit groups of the colon-separated `text` (empty for no text); an IPv4 tail counts as two. None for anything else."""
    var out = List[Int]()
    if text.byte_length() == 0:
        return Optional[List[Int]](out^)
    var parts = text.split(":")
    for i in range(len(parts)):
        var part = String(parts[i])
        if i + 1 == len(parts) and "." in part:
            var octets = _octets(part)
            if not octets:
                return None
            var four = octets.take()
            out.append((Int(four[0]) << 8) | Int(four[1]))
            out.append((Int(four[2]) << 8) | Int(four[3]))
            continue
        var bytes = part.as_bytes()
        if len(bytes) == 0 or len(bytes) > 4:
            return None
        var value = 0
        for b in bytes:
            var d = _digit(b)
            if d < 0:
                return None
            value = value * 16 + d
        out.append(value)
    return Optional[List[Int]](out^)


def _parse_ip(text: String) -> Optional[_Ip]:
    """The IP address `text` writes, as Rust's `IpAddr::from_str` reads it; None when it is none."""
    if ":" not in text:
        var octets = _octets(text)
        if not octets:
            return None
        var four = octets.take()
        var be = UInt32(four[0]) | (UInt32(four[1]) << 8) | (UInt32(four[2]) << 16) | (UInt32(four[3]) << 24)
        return Optional[_Ip](_Ip(False, be, SIMD[DType.uint8, 16](0)))
    var all = List[Int]()
    var gap = text.find("::").or_else(-1)
    if gap >= 0:
        var head = _groups(String(text[byte=:gap]))
        var tail = _groups(String(text[byte = gap + 2 :]))
        if not head or not tail:
            return None
        if "." in String(text[byte=:gap]):
            return None
        var first = head.take()
        var last = tail.take()
        if len(first) + len(last) > 7:
            return None
        for g in first:
            all.append(g)
        for _ in range(8 - len(first) - len(last)):
            all.append(0)
        for g in last:
            all.append(g)
    else:
        var found = _groups(text)
        if not found:
            return None
        all = found.take()
        if len(all) != 8:
            return None
    var bytes = SIMD[DType.uint8, 16](0)
    for i in range(8):
        bytes[2 * i] = UInt8((all[i] >> 8) & 0xFF)
        bytes[2 * i + 1] = UInt8(all[i] & 0xFF)
    return Optional[_Ip](_Ip(True, UInt32(0), bytes))


def _dial(fd: Int32, v6: Bool, v4_addr: Span[UInt8, _], v6_addr: Span[UInt8, _]) -> TryIoResult:
    """One `connect(2)` of the non-blocking socket `fd`, to the IPv6 address when `v6`, else the IPv4 one."""
    if v6:
        return try_io_connect(fd, v6_addr)
    return try_io_connect(fd, v4_addr)


def _connect(ip: _Ip, port: UInt16, wait_ms: UInt64) raises IoError -> OwnedFd:
    """A socket connected to `ip` and `port` within `wait_ms`: `TcpStream::connect_timeout`."""
    var raw = Int32(-1)
    try:
        if ip.v6:
            raw = socket_tcp6_nonblocking()
        else:
            raw = socket_tcp_nonblocking()
    except e:
        raise IoError.other(String(e))
    var socket = OwnedFd(raw)
    var limit = now_ns() + wait_ms * UInt64(1_000_000)
    var v4 = sockaddr_in_bytes(ip.v4, port)
    var v6 = sockaddr_in6_bytes(ip.v6_bytes, port)
    var step = _dial(raw, ip.v6, Span(v4), Span(v6))
    while not step.is_ready():
        if step.is_error():
            var err = Int32(Int(step.value()))
            if errno_is_connected(err):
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
        step = _dial(raw, ip.v6, Span(v4), Span(v6))
    return socket^


def _read_head(socket: OwnedFd, wait_ms: UInt64) raises IoError -> List[UInt8]:
    """The first four bytes the peer sends: `read_exact` under a read timeout."""
    var head = List[UInt8]()
    var limit = now_ns() + wait_ms * UInt64(1_000_000)
    while len(head) < _HEAD:
        var chunk = List[UInt8](length=_HEAD - len(head), fill=UInt8(0))
        var got = try_recv(socket.raw(), Span(chunk))
        if got == Int64(0):
            raise IoError.own(IoError.OTHER, "failed to fill whole buffer")
        if got > Int64(0):
            for i in range(Int(got)):
                head.append(chunk[i])
            continue
        var err = Int32(-Int(got))
        if not errno_is_would_block(err):
            raise IoError.os(Int(err))
        var now = now_ns()
        if now >= limit:
            raise IoError.os(errno_etimedout())
        var left = Int((limit - now + UInt64(999_999)) // UInt64(1_000_000))
        try:
            _ = wait_readable(socket.raw(), Int32(-1), left)
        except e:
            raise IoError.other(String(e))
    return head^


def read_banner(address: Listen, wait_ms: UInt64) raises String:
    """Connects to `address` and reads its first four bytes, waiting at most `wait_ms` milliseconds to connect and to read.

    Raises `the listen address is not an IP address` for a host that is no IP literal, `no connection: <e>`, `no banner: <e>`, and
    `the banner is not SSH` when the four bytes are not `SSH-`."""
    var found = _parse_ip(address.host)
    if not found:
        raise String(NOT_AN_IP)
    var ip = found.take()
    var socket: OwnedFd
    try:
        socket = _connect(ip, address.port, wait_ms)
    except e:
        raise "no connection: " + String(e)
    var head: List[UInt8]
    try:
        head = _read_head(socket, wait_ms)
    except e:
        raise "no banner: " + String(e)
    var want = "SSH-".as_bytes()
    for i in range(_HEAD):
        if head[i] != want[i]:
            raise String(NOT_SSH)
