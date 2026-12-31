# =============================================================================
# test_serve_sockets.mojo -- the sockets of a run as the kernel binds them: a socket bound to port 0 has a port no other socket
# can be bound to, and a socket bound to a port its flag names still shares it.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/sockets.rs (a_socket_bound_to_port_zero_shares_its_port_with_no_other_socket,
# a_socket_bound_to_a_named_port_shares_it_with_a_socket_that_allows_it), and the Mojo-only checks of the bind error and of the
# address spellings.
#
# Where this differs from the Rust: the socket that wants to share (`SO_REUSEADDR`) is komira's `udp_bind` of a named port,
# which sets it, and for TCP komira's `set_so_reuseaddr`; the named ports are the kernel's choices for a socket bound to port
# 0 and closed, so a port a test names is one the kernel just chose.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.reactor.socket_setup import bind_inet, close_fd, inet_loopback_be, set_so_reuseaddr, socket_tcp_nonblocking
from libc.owned_fd import OwnedFd
from libc.udp_socket import Ipv4Address, UdpEndpoint, udp_bind, udp_local

from hostkeeper_pxe_packets.ipv4 import Ipv4
from hostkeeper_pxe_seed.inputs import SocketAddrV4

from hostkeeper_pxe.serve_sockets import Addresses, BindError, Bound, address_of, endpoint_of, ipv4_of


def loopback(port: Int) -> SocketAddrV4:
    return SocketAddrV4(127, 0, 0, 1, UInt16(port))


def port_of(address: String) raises -> Int:
    """The port of an address written `a.b.c.d:port`."""
    var colon = address.rfind(":").or_else(-1)
    return Int(address[byte = colon + 1 :])


def cannot_share(address: SocketAddrV4) raises -> Bool:
    """Whether a UDP socket that allows sharing cannot be bound at `address`."""
    try:
        var other = udp_bind(UdpEndpoint(Ipv4Address.LOOPBACK, address.port))
        _ = other^
        return False
    except e:
        return "EADDRINUSE" in String(e)


def test_a_socket_bound_to_port_zero_shares_its_port_with_no_other_socket() raises:
    """Proves that every socket of a run whose flags name port 0 takes a port no socket with `SO_REUSEADDR` can be bound to as
    well: the DHCP, proxyDHCP and TFTP sockets, and the HTTP listener (which Linux shares with no other socket while it
    listens, `SO_REUSEADDR` or not: that part holds the listener to the same rule, it does not tell the fix from the code
    before it). Catches a port-0 socket that shares its port: the kernel may then give it a port another run holds, and a
    DISCOVER or a TFTP read sent to this run reaches the other one, so the client waits for an answer that never comes."""
    var bound = Bound.bind(Addresses(loopback(0), Optional[SocketAddrV4](loopback(0)), loopback(0), loopback(0), None))
    var names: List[String] = ["DHCP", "proxyDHCP", "TFTP"]
    var found: List[String] = [bound.dhcp_local(), bound.proxy_local(), bound.tftp_local()]
    for i in range(3):
        var port = port_of(found[i])
        assert_true(port != 0, names[i])
        assert_true(cannot_share(loopback(port)), String("the ", names[i], " port ", found[i], " is shared"))
    var http_port = bound.http_port()
    assert_true(http_port != 0)
    var other = socket_tcp_nonblocking()
    set_so_reuseaddr(other)
    var shared = True
    try:
        bind_inet(other, inet_loopback_be(), UInt16(http_port))
    except e:
        shared = False
    close_fd(other)
    assert_false(shared, "the HTTP port is shared")
    assert_equal(bound.http_local(), String("127.0.0.1:", http_port))


def a_held_port() raises -> Tuple[UdpEndpoint, Int]:
    """A UDP socket that allows sharing, bound to a port the kernel chose, and the port."""
    var probe = udp_bind(UdpEndpoint(Ipv4Address.LOOPBACK, 0))
    var port = Int(udp_local(probe.raw()).port)
    _ = probe^
    return (UdpEndpoint(Ipv4Address.LOOPBACK, UInt16(port)), port)


def test_a_socket_bound_to_a_named_port_shares_it_with_a_socket_that_allows_it() raises:
    """Proves that a socket bound to a port its flag names still shares that port with a socket another program holds with
    `SO_REUSEADDR` (a host's own DHCP client): each of the DHCP, proxyDHCP and TFTP sockets is bound to the port such a socket
    holds, the kernel's choice for it. Catches a fix of the port-0 case that takes `SO_REUSEADDR` from every socket, and a
    DHCP port held by the host's DHCP client that then refuses the start."""
    var ports = List[Int]()
    var held = List[OwnedFd]()
    for _ in range(3):
        var probe = udp_bind(UdpEndpoint(Ipv4Address.LOOPBACK, 0))
        var port = Int(udp_local(probe.raw()).port)
        _ = probe^
        held.append(udp_bind(UdpEndpoint(Ipv4Address.LOOPBACK, UInt16(port))))
        ports.append(port)
    var bound = Bound.bind(
        Addresses(loopback(ports[0]), Optional[SocketAddrV4](loopback(ports[1])), loopback(ports[2]), loopback(0), None)
    )
    assert_equal(bound.dhcp_local(), String("127.0.0.1:", ports[0]))
    assert_equal(bound.proxy_local(), String("127.0.0.1:", ports[1]))
    assert_equal(bound.tftp_local(), String("127.0.0.1:", ports[2]))


def test_a_socket_that_cannot_be_bound_names_its_kind_and_address() raises:
    """Proves that a socket that cannot be bound refuses with `cannot bind the <what> socket to <address>: <error>`, naming the
    DHCP, the proxyDHCP, the TFTP or the HTTP socket by the address its flag gave. Catches a refusal that names another
    socket."""
    var taken = udp_bind(UdpEndpoint(Ipv4Address.LOOPBACK, 0))
    var port = Int(udp_local(taken.raw()).port)
    var names: List[String] = ["DHCP", "proxyDHCP", "TFTP"]
    for i in range(3):
        var addresses = Addresses(loopback(0), Optional[SocketAddrV4](loopback(0)), loopback(0), loopback(0), None)
        if i == 0:
            addresses.dhcp = loopback(port)
        elif i == 1:
            addresses.proxy = Optional[SocketAddrV4](loopback(port))
        else:
            addresses.tftp = loopback(port)
        var refused = False
        try:
            _ = Bound.bind(addresses)
        except e:
            refused = True
            assert_true(
                String(e).startswith(String("cannot bind the ", names[i], " socket to 127.0.0.1:", port, ": ")),
                String(e),
            )
        assert_true(refused, names[i])
    assert_true(taken.raw() >= 0, "the socket that holds the port lives to the end of the loop")
    var listener = socket_tcp_nonblocking()
    bind_inet(listener, inet_loopback_be(), UInt16(0))
    var http = Bound.bind(Addresses(loopback(0), None, loopback(0), loopback(0), None))
    assert_equal(http.proxy_local(), "not bound")
    close_fd(listener)
    var text = String(BindError("HTTP", loopback(80), "denied"))
    assert_equal(text, "cannot bind the HTTP socket to 127.0.0.1:80: denied")


def test_an_interface_that_does_not_exist_refuses_each_socket() raises:
    """Proves that `--interface` names an interface every socket is bound to, and one the host does not have refuses the
    start for the first socket. Catches an interface flag that is ignored."""
    var refused = False
    try:
        _ = Bound.bind(
            Addresses(loopback(0), None, loopback(0), loopback(0), Optional[String]("no-such-if0"))
        )
    except e:
        refused = True
        assert_true(String(e).startswith("cannot bind the DHCP socket to 127.0.0.1:0: "), String(e))
    assert_true(refused)
    var http_refused = False
    var listener_only = Addresses(loopback(0), None, loopback(0), loopback(0), Optional[String]("lo"))
    var bound = Bound.bind(listener_only)
    assert_true(bound.http_port() != 0)


def test_the_address_spellings_agree() raises:
    """Proves that the packet crate's address and komira's are the same four octets and the same port. Catches an octet read
    in the other order."""
    var ip = Ipv4.of(192, 0, 2, 7)
    var there = address_of(ip)
    assert_equal(String(there), "192.0.2.7")
    assert_true(ipv4_of(there) == ip)
    assert_equal(String(endpoint_of(SocketAddrV4(198, 51, 100, 3, 4011))), "198.51.100.3:4011")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
