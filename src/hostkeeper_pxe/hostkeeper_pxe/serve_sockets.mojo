# =============================================================================
# serve_sockets.mojo -- the sockets of `serve`, bound before the privilege drop (the protocol ports are below 1024): the DHCP
# port (67 by default), in proxy mode the proxyDHCP port (4011), the TFTP port (69) and the HTTP port (80), each at the
# address its flag names.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/sockets.rs. A socket bound to a port its flag names can share that port with
# another socket bound to another address (`SO_REUSEADDR`), so a host's own DHCP client does not stop it. A socket bound to
# port 0 takes the port the kernel chooses, and shares it with no other socket: with `SO_REUSEADDR`, Linux may give it a port
# another such socket holds, and a datagram to that port then reaches only one of the two. The DHCP sockets may broadcast;
# and with `--interface` every socket takes only the packets of that interface (`SO_BINDTODEVICE`).
#
# Where this differs from the Rust: the UDP sockets are komira's blocking `udp_bind` (the serve threads wait with `poll`
# before each receive, so a receive never blocks), the HTTP listener is komira's non-blocking TCP socket; an error is the text
# of komira's `SysError` or of its socket setup where Rust writes the operating system's message.
# =============================================================================

from async_rt.reactor.socket_setup import (
    bind_inet,
    close_fd,
    getsockname_port,
    listen_socket,
    set_so_reuseaddr,
    socket_tcp_nonblocking,
)
from libc.owned_fd import OwnedFd
from libc.sys_error import SysError
from libc.udp_socket import Ipv4Address, UdpEndpoint, udp_bind, udp_local

from hostkeeper_pxe_packets.ipv4 import Ipv4
from hostkeeper_pxe_seed.inputs import SocketAddrV4

from hostkeeper_pxe.serve_sys import bind_to_device

comptime BACKLOG: Int32 = 128
"""The connections a listener queues before `serve` accepts them."""


struct BindError(Copyable, Movable, Writable):
    """Why a socket could not be bound: `cannot bind the <what> socket to <address>: <error>`."""

    var what: String
    var address: String
    var error: String

    def __init__(out self, what: String, address: SocketAddrV4, error: String):
        self.what = what.copy()
        self.address = String(address)
        self.error = error.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write("cannot bind the ", self.what, " socket to ", self.address, ": ", self.error)


struct Addresses(Copyable, Movable):
    """Where each socket is bound, and on which interface."""

    var dhcp: SocketAddrV4
    var proxy: Optional[SocketAddrV4]
    """None in router mode, which binds no proxyDHCP socket."""
    var tftp: SocketAddrV4
    var http: SocketAddrV4
    var interface: Optional[String]

    def __init__(
        out self,
        dhcp: SocketAddrV4,
        proxy: Optional[SocketAddrV4],
        tftp: SocketAddrV4,
        http: SocketAddrV4,
        interface: Optional[String],
    ):
        self.dhcp = dhcp
        self.proxy = proxy
        self.tftp = tftp
        self.http = http
        self.interface = interface.copy()


def _endpoint(address: SocketAddrV4) -> UdpEndpoint:
    return UdpEndpoint(Ipv4Address(address.a, address.b, address.c, address.d), address.port)


def _udp(
    what: String, address: SocketAddrV4, interface: Optional[String], broadcast: Bool
) raises BindError -> OwnedFd:
    """A UDP socket bound to `address`, as the module documentation says."""
    try:
        return udp_bind(_endpoint(address), broadcast, interface)
    except error:
        raise BindError(what, address, String(error))


def _tcp(address: SocketAddrV4, interface: Optional[String]) raises BindError -> OwnedFd:
    """A TCP listener at `address`."""
    var fd: Int32
    try:
        fd = socket_tcp_nonblocking()
    except error:
        raise BindError(String("HTTP"), address, String(error))
    try:
        if address.port != 0:
            set_so_reuseaddr(fd)
        if interface:
            var failed = bind_to_device(fd, interface.value())
            if failed != 0:
                raise Error(String("setsockopt(SO_BINDTODEVICE) failed (errno ", failed, ")"))
        var ip_be = (
            (UInt32(address.d) << 24) | (UInt32(address.c) << 16) | (UInt32(address.b) << 8) | UInt32(address.a)
        )
        bind_inet(fd, ip_be, address.port)
        listen_socket(fd, BACKLOG)
    except error:
        close_fd(fd)
        raise BindError(String("HTTP"), address, String(error))
    return OwnedFd(fd)


struct Bound(Movable):
    """The sockets of a run."""

    var dhcp: OwnedFd
    var proxy: Optional[OwnedFd]
    """Proxy mode only."""
    var tftp: OwnedFd
    var http: OwnedFd
    """The listening socket."""
    var _http_address: SocketAddrV4

    def __init__(out self, var dhcp: OwnedFd, var proxy: Optional[OwnedFd], var tftp: OwnedFd, var http: OwnedFd, http_address: SocketAddrV4):
        self.dhcp = dhcp^
        self.proxy = proxy^
        self.tftp = tftp^
        self.http = http^
        self._http_address = http_address

    @staticmethod
    def bind(addresses: Addresses) raises BindError -> Bound:
        """Binds every socket `addresses` names.

        Raises `BindError`, naming the socket."""
        var interface = addresses.interface.copy()
        var dhcp = _udp(String("DHCP"), addresses.dhcp, interface, True)
        var proxy = Optional[OwnedFd]()
        if addresses.proxy:
            proxy = Optional[OwnedFd](_udp(String("proxyDHCP"), addresses.proxy.value(), interface, True))
        var tftp = _udp(String("TFTP"), addresses.tftp, interface, False)
        var http = _tcp(addresses.http, interface)
        return Bound(dhcp^, proxy^, tftp^, http^, addresses.http)

    def alive(self):
        """Marks the point up to which the sockets are needed: a value is dropped after its last use, which closes them."""
        pass

    def dhcp_local(self) -> String:
        """The address the DHCP socket took."""
        return _local(self.dhcp)

    def proxy_local(self) -> String:
        """The address the proxyDHCP socket took; `not bound` in router mode."""
        if self.proxy:
            return _local(self.proxy.value())
        return String("not bound")

    def tftp_local(self) -> String:
        """The address the TFTP socket took."""
        return _local(self.tftp)

    def http_port(self) -> Int:
        """The port the HTTP listener took: the one the kernel chose for a port of 0; 0 when it cannot be read."""
        try:
            return Int(getsockname_port(self.http.raw()))
        except:
            return 0

    def http_local(self) -> String:
        """The address the HTTP listener took."""
        return String(self._http_address.ip(), ":", self.http_port())


def _local(fd: OwnedFd) -> String:
    """The address a bound UDP socket took, as `ip:port`; `unknown (<why>)` when it cannot be read."""
    try:
        return String(udp_local(fd.raw()))
    except error:
        return String("unknown (", error, ")")


def ipv4_of(address: Ipv4Address) -> Ipv4:
    """The packet crate's spelling of `address`."""
    var bits = Int(address.bits)
    return Ipv4.of((bits >> 24) & 0xFF, (bits >> 16) & 0xFF, (bits >> 8) & 0xFF, bits & 0xFF)


def address_of(ip: Ipv4) -> Ipv4Address:
    """komira's spelling of `ip`."""
    var octets = ip.octets()
    return Ipv4Address(octets[0], octets[1], octets[2], octets[3])


def endpoint_of(address: SocketAddrV4) -> UdpEndpoint:
    """komira's spelling of `address`."""
    return _endpoint(address)
