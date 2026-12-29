# =============================================================================
# serve_sys.mojo -- the socket calls of `serve` that komira's `libc` and `async_rt` have no spelling for.
# =============================================================================
#
# komira binds UDP sockets (`libc.udp_socket`) and sets up TCP ones (`async_rt.reactor.socket_setup`), but has no call for
# a TCP listener's `SO_BINDTODEVICE`, for the address of the peer of an accepted connection, or for waiting until a socket
# can be written; nor for reading and writing a connected stream without waiting, for the process id, or for a test's TCP client.
# These are the calls, each over one external call:
#
#   * `bind_to_device` -- `socket2`'s `bind_device`: the socket takes the packets of one interface only;
#   * `peer_of` -- `TcpStream::peer_addr`: the address and port the other end of a connected socket has;
#   * `wait_writable` -- poll(2) for POLLOUT, so a write to a slow reader waits for room and never spins;
#   * `recv_some`, `send_some` -- recv(2) and send(2) of a connected stream, never waiting and never raising SIGPIPE;
#   * `current_pid` -- getpid(2);
#   * `tcp_connect` -- socket(2) and connect(2) to an IPv4 address.
#
# FFI-BOUNDARY: this module (below, and at each call). Each call takes the descriptor and buffers that are Mojo `List`s of
# exactly the size the call reads or writes, alive across the synchronous call; no call keeps a pointer.
# =============================================================================

from std.ffi import external_call, get_errno


comptime _SOL_SOCKET: Int32 = 1
comptime _SO_BINDTODEVICE: Int32 = 25
comptime _POLLOUT: Int32 = 4


def bind_to_device(fd: Int32, interface: String) -> Int:
    """Binds the socket `fd` to `interface` (`SO_BINDTODEVICE`); 0 when it worked, the errno when it did not."""
    var name = interface.copy()
    # SAFETY: `name` is a local `String` alive across the call; setsockopt copies the bytes during the call and keeps no
    # pointer to them.
    var rc = external_call["setsockopt", Int32](
        fd, _SOL_SOCKET, _SO_BINDTODEVICE, name.unsafe_ptr(), UInt32(name.byte_length())
    )
    if rc < 0:
        return Int(get_errno().value)
    return 0


def peer_of(fd: Int32) -> Optional[Tuple[Int, Int]]:
    """The IPv4 address, as the number its four octets make (first octet highest), and the port of the other end of the
    connected socket `fd`; nothing when the call fails or the other end is not IPv4."""
    var address = List[UInt8](length=16, fill=UInt8(0))
    var size = List[UInt32](length=1, fill=UInt32(16))
    # SAFETY: both buffers are locals of exactly the size getpeername writes (a `sockaddr_in` of 16 bytes, and one
    # `socklen_t`), alive across the call, which keeps no pointer to either.
    var rc = external_call["getpeername", Int32](fd, address.unsafe_ptr(), size.unsafe_ptr())
    if rc < 0 or address[0] != 2:
        return None
    var port = Int(address[2]) * 256 + Int(address[3])
    var ip = (Int(address[4]) << 24) | (Int(address[5]) << 16) | (Int(address[6]) << 8) | Int(address[7])
    return Optional[Tuple[Int, Int]]((ip, port))


def wait_writable(fd: Int32, timeout_ms: Int) -> Bool:
    """Waits up to `timeout_ms` until a write to `fd` would not block; True when it would, False on the time or an error."""
    # A `struct pollfd`: the descriptor (4 bytes), then the requested events and the returned events (2 bytes each).
    var slot = List[Int32](length=2, fill=Int32(0))
    slot[0] = fd
    slot[1] = _POLLOUT
    # SAFETY: `slot` is a local of the 8 bytes of one `struct pollfd`, alive across the call, which keeps no pointer.
    var rc = external_call["poll", Int32](slot.unsafe_ptr(), UInt64(1), Int32(timeout_ms))
    return Int(rc) > 0 and (Int(slot[1]) >> 16) & Int(_POLLOUT) != 0


comptime _MSG_DONTWAIT: Int32 = 0x40


def recv_some(fd: Int32, cap: Int) -> Tuple[List[UInt8], Int]:
    """Receives at most `cap` bytes from the socket `fd` without waiting: the bytes, and 0 when the call worked or the errno
    when it did not (the bytes are then empty). A stream that ended reads as no bytes and 0."""
    var buffer = List[UInt8](length=cap, fill=UInt8(0))
    # SAFETY: `buffer` is a local of exactly `cap` bytes, alive across the call, which writes at most `cap` bytes to it and
    # keeps no pointer.
    var n = external_call["recv", Int64](fd, buffer.unsafe_ptr(), UInt64(cap), _MSG_DONTWAIT)
    if n < 0:
        return (List[UInt8](), Int(get_errno().value))
    buffer.resize(Int(n), UInt8(0))
    return (buffer^, 0)


def send_some(fd: Int32, data: Span[UInt8, _]) -> Int:
    """Sends the front of `data` on the stream socket `fd` without waiting, and without a signal when the other end is
    gone: the bytes taken, or the negated errno when none was."""
    # SAFETY: `data` is borrowed from the caller and alive across the call, which reads at most its length and keeps no
    # pointer. 0x4000 is MSG_NOSIGNAL; 0x40 is MSG_DONTWAIT.
    var n = external_call["send", Int64](fd, data.unsafe_ptr(), UInt64(len(data)), Int32(0x4040))
    if n < 0:
        return -Int(get_errno().value)
    return Int(n)


def current_pid() -> Int32:
    """The process id of this process (getpid(2)), which a test sends a signal to."""
    return external_call["getpid", Int32]()


def tcp_connect(ip: Int, port: Int) -> Int32:
    """A blocking TCP socket connected to the IPv4 address `ip` (its first octet highest) and `port`: the socket, or a negative
    number, the negated errno, when the call failed. The test client of the HTTP server."""
    var fd = external_call["socket", Int32](Int32(2), Int32(1), Int32(0))
    if fd < 0:
        return -get_errno().value
    var address = List[UInt8](length=16, fill=UInt8(0))
    address[0] = 2
    address[2] = UInt8((port >> 8) & 0xFF)
    address[3] = UInt8(port & 0xFF)
    address[4] = UInt8((ip >> 24) & 0xFF)
    address[5] = UInt8((ip >> 16) & 0xFF)
    address[6] = UInt8((ip >> 8) & 0xFF)
    address[7] = UInt8(ip & 0xFF)
    # SAFETY: `address` is a local of the 16 bytes of one `sockaddr_in`, alive across the call, which keeps no pointer.
    var rc = external_call["connect", Int32](fd, address.unsafe_ptr(), UInt32(16))
    if rc < 0:
        var errno = get_errno().value
        _ = external_call["close", Int32](fd)
        return -errno
    return fd
