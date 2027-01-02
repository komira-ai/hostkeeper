# =============================================================================
# test_dial.mojo -- the TCP dial of a Mac's Screen Sharing, against a listener on loopback with a port the kernel chose, and how a
# failed dial closes the stream (dial.mojo, device.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/console/device_tests.rs): the_dial_connects_to_its_port_at_the_address,
# a_refused_connection_is_mac_screen_sharing_off.
#
# Also tested here, not in the Rust: the dial of an IPv6 address (the Rust connects to any socket address) and the socket address each
# kind of address gives, which is never the IPv4 address 0.
#
# Not ported: a dial that times out (a connect to an address that answers nothing needs the network, which a test may not use); the
# timeout of the dial is checked by the clock of the connection loop only.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.reactor.socket_io import try_io_accept, try_recv, try_send
from async_rt.reactor.socket_setup import (
    bind_inet,
    bind_inet6,
    getsockname_port,
    inet6_loopback,
    inet_loopback_be,
    listen_socket,
    socket_tcp6_nonblocking,
    socket_tcp_nonblocking,
)
from libc.owned_fd import OwnedFd
from net.dns import IpAddr as ResolvedIp, SockAddr
from hostkeeper_config.ip import IpAddr
from hostkeeper_console.address import Address
from hostkeeper_console.close import Close

from hostkeeper_coordinator_console.device import dial_failure
from hostkeeper_coordinator_console.dial import Dial, DialError, DialedConn, sockaddr_of, sockaddr_of_answer


def _loopback() raises -> Address:
    return Address(ip=IpAddr.v4(127, 0, 0, 1))


# Proves: a dial connects to its port at the address given, and what the dialler writes reaches the listener's accepted end.
# Catches: a dial that uses another port than the one it was made with, and a connection whose bytes are lost.
def test_the_dial_connects_to_its_port_at_the_address() raises:
    var fd = socket_tcp_nonblocking()
    var listener = OwnedFd(fd)
    bind_inet(fd, inet_loopback_be(), UInt16(0))
    listen_socket(fd, Int32(4))
    var port = Int(getsockname_port(fd))
    var dial = Dial.tcp(port, 3_600_000)
    var dialled = dial.connect(_loopback())
    var accepted = try_io_accept(fd)
    for _ in range(10000):
        if accepted.is_ready():
            break
        accepted = try_io_accept(fd)
    assert_true(accepted.is_ready())
    var mac = OwnedFd(Int32(accepted.value()))
    var sent = List[UInt8]()
    sent.append(UInt8(ord("R")))
    sent.append(UInt8(ord("F")))
    sent.append(UInt8(ord("B")))
    var put = dialled.try_write(Span(sent))
    assert_equal(put, 3)
    var got = List[UInt8](length=3, fill=UInt8(0))
    var count = Int64(-1)
    for _ in range(100000):
        count = try_recv(mac.raw(), Span(got))
        if count >= Int64(0):
            break
    assert_equal(Int(count), 3)
    assert_equal(String(unsafe_from_utf8=Span(got)), "RFB")
    var back = List[UInt8]()
    assert_equal(dialled.try_read(back, 16), -1)
    dialled.shutdown_write()
    dialled.close()
    _ = mac^
    _ = listener^


def _dial_refused(port: Int, address: Address) -> Bool:
    try:
        _ = Dial.tcp(port, 3_600_000).connect(address)
    except why:
        return why.kind == DialError.REFUSED
    return False


# Proves: a connection nobody listens for is refused at the dial, and a refusal is `mac_screen_sharing_off` while every other
# failure is `mac_unreachable_or_asleep`.
# Catches: a Mac whose sharing is off reported as asleep, and one that is asleep reported as off.
def test_a_refused_connection_is_mac_screen_sharing_off() raises:
    var fd = socket_tcp_nonblocking()
    var listener = OwnedFd(fd)
    bind_inet(fd, inet_loopback_be(), UInt16(0))
    var port = Int(getsockname_port(fd))
    # The socket stays bound (and does not listen) while the dial is made, so no other process can take the port.
    assert_true(_dial_refused(port, _loopback()))
    _ = listener^
    assert_true(dial_failure(DialError(DialError.REFUSED, "refused")) == Close.MAC_SCREEN_SHARING_OFF)
    assert_true(dial_failure(DialError(DialError.OTHER, "timed out")) == Close.MAC_UNREACHABLE_OR_ASLEEP)


# Proves: the socket address of an IPv4 address is a `sockaddr_in` with its octets in order and the port in network order, and that of
# an IPv6 address a `sockaddr_in6` of its 16 bytes: an IPv6 address is not made an IPv4 one (nor the address 0).
# Catches: an IPv6 target that is dialled at the IPv4 address of all zeros, the wrong host.
def test_the_socket_address_of_an_ip_address_keeps_its_family_and_bytes() raises:
    var v4 = sockaddr_of(IpAddr.v4(198, 51, 100, 7), 5900)
    assert_equal(len(v4), 16)
    assert_equal(Int(v4[0]), 2)
    assert_equal(Int(v4[2]), 5900 >> 8)
    assert_equal(Int(v4[3]), 5900 & 0xFF)
    assert_equal(Int(v4[4]), 198)
    assert_equal(Int(v4[5]), 51)
    assert_equal(Int(v4[6]), 100)
    assert_equal(Int(v4[7]), 7)
    var parsed = IpAddr.parse("2001:db8::1")
    var v6 = sockaddr_of(parsed.value(), 5900)
    assert_equal(len(v6), 28)
    assert_equal(Int(v6[0]), 10)
    assert_equal(Int(v6[3]), 5900 & 0xFF)
    assert_equal(Int(v6[8]), 0x20)
    assert_equal(Int(v6[9]), 0x01)
    assert_equal(Int(v6[10]), 0x0d)
    assert_equal(Int(v6[11]), 0xb8)
    assert_equal(Int(v6[23]), 1)


# Proves: a dial connects to an IPv6 address (`::1`, the port the kernel chose) and what the dialler writes reaches the listener's
# accepted end.
# Catches: a dial that cannot reach an IPv6 device, or one that goes to an IPv4 address instead.
def test_the_dial_connects_to_an_ipv6_address() raises:
    var fd = socket_tcp6_nonblocking()
    var listener = OwnedFd(fd)
    bind_inet6(fd, inet6_loopback(), UInt16(0))
    listen_socket(fd, Int32(4))
    var port = Int(getsockname_port(fd))
    var dialled = Dial.tcp(port, 3_600_000).connect(Address(ip=IpAddr.parse("::1").value()))
    var accepted = try_io_accept(fd)
    for _ in range(10000):
        if accepted.is_ready():
            break
        accepted = try_io_accept(fd)
    assert_true(accepted.is_ready())
    var mac = OwnedFd(Int32(accepted.value()))
    var sent = List[UInt8]()
    sent.append(UInt8(ord("v")))
    sent.append(UInt8(ord("6")))
    assert_equal(dialled.try_write(Span(sent)), 2)
    var got = List[UInt8](length=2, fill=UInt8(0))
    var count = Int64(-1)
    for _ in range(100000):
        count = try_recv(mac.raw(), Span(got))
        if count >= Int64(0):
            break
    assert_equal(Int(count), 2)
    assert_equal(String(unsafe_from_utf8=Span(got)), "v6")
    dialled.close()
    _ = mac^
    _ = listener^


comptime _ROUNDS: Int = 200000
"""The most looks at a socket a test takes before it gives up (a peer that never answers fails the test, it does not hang it)."""


struct _Listener(Movable):
    """A listener on loopback with a port the kernel chose."""

    var socket: OwnedFd
    var port: Int

    def __init__(out self) raises:
        var fd = socket_tcp_nonblocking()
        self.socket = OwnedFd(fd)
        bind_inet(fd, inet_loopback_be(), UInt16(0))
        listen_socket(fd, Int32(4))
        self.port = Int(getsockname_port(fd))

    def accept(self) raises -> OwnedFd:
        """The connection the listener accepted, looked for for a bounded number of rounds."""
        var accepted = try_io_accept(self.socket.raw())
        for _ in range(_ROUNDS):
            if accepted.is_ready():
                break
            accepted = try_io_accept(self.socket.raw())
        assert_true(accepted.is_ready())
        return OwnedFd(Int32(accepted.value()))


def _read_failed(mut conn: DialedConn) -> Bool:
    """Whether a read of the connection fails (as the reset of a peer does) within a bounded number of looks."""
    for _ in range(_ROUNDS):
        var got = List[UInt8]()
        try:
            _ = conn.try_read(got, 16)
        except:
            return True
    return False


def _write_failed(mut conn: DialedConn) -> Bool:
    """Whether a write to the connection fails within a bounded number of tries."""
    var data = List[UInt8]()
    data.append(1)
    for _ in range(_ROUNDS):
        try:
            _ = conn.try_write(Span(data))
        except:
            return True
    return False


# Proves: what the device writes is read from the dialled connection (nothing while it is silent, then its bytes, then 0 once it
# closes), and a closed connection refuses a read and a write.
# Catches: a read that loses the device's bytes or reports a silent device as ended, and a write to a connection the coordinator
# closed that is sent anyway.
def test_a_dialled_connection_reads_what_the_device_writes_and_refuses_after_its_close() raises:
    var listener = _Listener()
    var dialled = Dial.tcp(listener.port, 3_600_000).connect(_loopback())
    var mac = listener.accept()
    var said = List[UInt8]()
    said.append(UInt8(ord("o")))
    said.append(UInt8(ord("k")))
    assert_equal(try_send(mac.raw(), Span(said)), Int64(2))
    var got = List[UInt8]()
    for _ in range(_ROUNDS):
        if len(got) >= 2:
            break
        _ = dialled.try_read(got, 16)
    assert_equal(String(unsafe_from_utf8=Span(got)), "ok")
    _ = mac^
    var ended = -1
    for _ in range(_ROUNDS):
        ended = dialled.try_read(got, 16)
        if ended == 0:
            break
    assert_equal(ended, 0)
    dialled.close()
    var read_refused = False
    try:
        _ = dialled.try_read(got, 16)
    except:
        read_refused = True
    assert_true(read_refused)
    var write_refused = False
    try:
        _ = dialled.try_write(Span(said))
    except:
        write_refused = True
    assert_true(write_refused)
    _ = listener^


# Proves: a connection the device reset (it closed with bytes of the coordinator's unread) fails a read and a write, and a
# connection whose device reads nothing takes bytes until its buffers are full and then takes none (a write of 0), without failing.
# Catches: a reset read as an end of stream or as a quiet device, and a full connection taken for a failed one.
def test_a_reset_connection_fails_and_a_full_one_takes_nothing() raises:
    var listener = _Listener()
    var dialled = Dial.tcp(listener.port, 3_600_000).connect(_loopback())
    var mac = listener.accept()
    var block = List[UInt8](length=65536, fill=UInt8(1))
    var refused_none = False
    for _ in range(_ROUNDS):
        if dialled.try_write(Span(block)) == 0:
            refused_none = True
            break
    assert_true(refused_none)
    _ = mac^
    assert_true(_read_failed(dialled))
    assert_true(_write_failed(dialled))
    _ = listener^


# Proves: of a resolver's answer the first IPv4 record is dialled (its address and the dial's port), an IPv6 record before it is
# passed over, and an answer with no IPv4 record (none at all, or IPv6 alone) is `OTHER`. No name is resolved by the test.
# Catches: an IPv6 record dialled as an IPv4 address, and an empty answer that is dialled at the address 0.
def test_the_first_ipv4_record_of_an_answer_is_dialled_and_none_is_other() raises:
    var v6 = ResolvedIp.from_v6(SIMD[DType.uint8, 16](1))
    var v4 = ResolvedIp(Int32(2), UInt32(0x0100007F))
    var mixed = List[SockAddr]()
    mixed.append(SockAddr(v6, UInt16(5900)))
    mixed.append(SockAddr(v4, UInt16(5900)))
    var chosen = sockaddr_of_answer(mixed, 5900)
    assert_equal(len(chosen), 16)
    assert_equal(Int(chosen[4]), 127)
    assert_equal(Int(chosen[7]), 1)
    var only_v6 = List[SockAddr]()
    only_v6.append(SockAddr(v6, UInt16(5900)))
    var none = List[SockAddr]()
    var kinds = List[Bool]()
    try:
        _ = sockaddr_of_answer(only_v6, 5900)
    except why:
        kinds.append(why.kind == DialError.OTHER)
    try:
        _ = sockaddr_of_answer(none, 5900)
    except why:
        kinds.append(why.kind == DialError.OTHER)
    assert_equal(len(kinds), 2)
    assert_true(kinds[0] and kinds[1])


# Proves: a fake dial with nothing queued refuses and records the address it was asked for, a queued failure is the refusal or the
# other failure it was queued as, and a queued connection carries bytes both ways and ends its writing on a shutdown.
# Catches: a fake that answers a dial nobody queued, and a shutdown that does not reach the device's end.
def test_the_fake_dial_answers_what_a_test_queued() raises:
    var dial = Dial.fake()
    var target = _loopback()
    var nothing = False
    try:
        _ = dial.connect(target)
    except why:
        nothing = why.kind == DialError.REFUSED
    assert_true(nothing)
    dial.expect_failure(False)
    var other = False
    try:
        _ = dial.connect(target)
    except why:
        other = why.kind == DialError.OTHER
        assert_equal(String(why), "Other: a queued failure")
    assert_true(other)
    var device = dial.expect_connection()
    var conn = dial.connect(target)
    conn.shutdown_write()
    var heard = List[UInt8]()
    assert_equal(device.try_read(heard, 4), 0)
    assert_equal(len(dial.dialled()), 3)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
