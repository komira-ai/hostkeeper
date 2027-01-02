# =============================================================================
# listen_check.mojo -- the start's checks of the listen addresses, and the names and addresses the server certificate takes from them.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/config_listen.rs (`check_listen`, `lan_name_refusal`, `LanFlags::named`, `LanFlags::dns_names`) and of
# the two lines of config.rs that hand those names and addresses to the enrollment (`dns_names` and `named` of the flags' LAN group).
#
# `check_listen` refuses, in this order: a wildcard `--private-listen` unless `--private-listen-wildcard`; a wildcard `--lan-listen` unless
# `--lan-listen-wildcard`; a wildcard `--lan-address` (always); the first `--lan-name` that is no DNS name; a wildcard `--health-listen` unless
# `--health-listen-wildcard`. An address is judged after its canonical form: an IPv4 address written as IPv6 (`::ffff:0.0.0.0`) is the IPv4 address it is.
#
# Differences from the Rust, stated:
#   * The checks are `check_listen_values` over plain values (the listen flags as `ServeFlags` holds them: socket addresses as text), and
#     `check_listen` is its thin wrapper over a `ServeFlags`. A socket address text that does not read as `<ip>:<port>` or `[<ip>]:<port>` is not
#     judged here (the flags' parser refuses it before this runs).
#   * The address a refusal names is written as Rust's `SocketAddr` and `IpAddr` Display write it (`[::]:3`, `::ffff:0.0.0.0`), whatever spelling was given.
#   * Rust's `LanFlags::named` takes an `IpAddr`, and `server_ips` takes the address texts of `--lan-address` and `--lan-listen`; a text that is no
#     address (which the flags' parser has refused already) is an io `StartError`.
# =============================================================================

from hostkeeper_config import IpAddr
from hostkeeper_coordinator.flags import ServeFlags
from hostkeeper_coordinator.start_error import StartError


struct _Socket(Copyable, Movable):
    """A socket address: an IP address and a port."""

    var ip: IpAddr
    var port: Int

    def __init__(out self, ip: IpAddr, port: Int):
        self.ip = ip.copy()
        self.port = port

    def text(self) -> String:
        """The address as Rust's `SocketAddr` Display writes it: `192.0.2.4:5`, `[::1]:5`."""
        if self.ip.is_v4():
            return String(self.ip) + ":" + String(self.port)
        return "[" + String(self.ip) + "]:" + String(self.port)


def _parse_socket(text: String) -> Optional[_Socket]:
    """The socket address `text` writes, `<ipv4>:<port>` or `[<ipv6>]:<port>`, or nothing."""
    var bytes = text.as_bytes()
    var size = len(bytes)
    var colon = -1
    for i in range(size):
        if Int(bytes[i]) == 58:
            colon = i
    if colon < 1 or colon == size - 1:
        return Optional[_Socket]()
    var port = 0
    for i in range(colon + 1, size):
        var byte = Int(bytes[i])
        if byte < 48 or byte > 57:
            return Optional[_Socket]()
        port = port * 10 + (byte - 48)
        if port > 65535:
            return Optional[_Socket]()
    var host = String(text[byte=0:colon])
    var bracketed = Int(bytes[0]) == 91
    if bracketed:
        if Int(bytes[colon - 1]) != 93:
            return Optional[_Socket]()
        host = String(text[byte=1 : colon - 1])
    var ip = IpAddr.parse(host)
    if not ip:
        return Optional[_Socket]()
    var address = ip.value().copy()
    if bracketed == address.is_v4():
        return Optional[_Socket]()
    return Optional[_Socket](_Socket(address, port))


def _canonical(ip: IpAddr) -> IpAddr:
    """The address as Rust's `to_canonical` gives it: an IPv4-mapped IPv6 address (`::ffff:a.b.c.d`) is the IPv4 address."""
    if ip.is_v4():
        return ip.copy()
    var octets = ip.octets()
    for i in range(10):
        if octets[i] != 0:
            return ip.copy()
    if octets[10] != 255 or octets[11] != 255:
        return ip.copy()
    return IpAddr.v4(octets[12], octets[13], octets[14], octets[15])


def _is_unspecified(ip: IpAddr) -> Bool:
    """Whether the address is all zeros (`0.0.0.0` or `::`)."""
    var octets = ip.octets()
    for i in range(len(octets)):
        if octets[i] != 0:
            return False
    return True


def _wildcard_socket(text: String) -> Optional[String]:
    """The address text as Rust writes it when `text` is a socket address whose IP is a wildcard after its canonical form; nothing otherwise."""
    var socket = _parse_socket(text)
    if not socket:
        return Optional[String]()
    var address = socket.value().copy()
    if _is_unspecified(_canonical(address.ip)):
        return Optional[String](address.text())
    return Optional[String]()


def lan_name_refusal(name: String) -> Optional[String]:
    """Why `--lan-name` takes `name` as no DNS name, in the words of the start's refusal, or nothing when it is one.

    The reasons are tried in the order of the Rust: a trailing dot, empty, a wildcard, an IP address, more than 253 bytes, an empty label, a label over
    63 bytes, a label that starts or ends with `-`, a character other than a-z, 0-9, `-` and `.`."""
    var bytes = name.as_bytes()
    var size = len(bytes)
    if size > 0 and Int(bytes[size - 1]) == 46:
        return Optional[String]("has a trailing dot; write the name without it")
    if size == 0:
        return Optional[String]("is empty")
    for i in range(size):
        if Int(bytes[i]) == 42:
            return Optional[String]("is a wildcard; name each host")
    if IpAddr.parse(name):
        return Optional[String]("is an IP address; --lan-address or --lan-listen names the address")
    if size > 253:
        return Optional[String]("is longer than 253 bytes")
    # The labels are the runs between dots: their starts and their ends (exclusive).
    var starts = List[Int]()
    var ends = List[Int]()
    var start = 0
    for i in range(size):
        if Int(bytes[i]) == 46:
            starts.append(start)
            ends.append(i)
            start = i + 1
    starts.append(start)
    ends.append(size)
    for i in range(len(starts)):
        if ends[i] == starts[i]:
            return Optional[String]("has an empty label")
    for i in range(len(starts)):
        if ends[i] - starts[i] > 63:
            return Optional[String]("has a label longer than 63 bytes")
    for i in range(len(starts)):
        if Int(bytes[starts[i]]) == 45 or Int(bytes[ends[i] - 1]) == 45:
            return Optional[String]("has a label that starts or ends with '-'")
    for i in range(size):
        var byte = Int(bytes[i])
        var lower = byte >= 97 and byte <= 122
        var digit = byte >= 48 and byte <= 57
        if not (lower or digit or byte == 45 or byte == 46):
            return Optional[String]("has a character other than a-z, 0-9, '-' and '.'")
    return Optional[String]()


def check_listen_values(
    private_listen: String,
    private_listen_wildcard: Bool,
    lan_listen: Optional[String],
    lan_listen_wildcard: Bool,
    lan_address: Optional[String],
    lan_names: List[String],
    health_listen: Optional[String],
    health_listen_wildcard: Bool,
) raises StartError:
    """Refuses the listen addresses the start does not take, in the order the module header gives: a wildcard private listener without its opt-in, a wildcard LAN
    listener without its opt-in, a wildcard `--lan-address`, a `--lan-name` that is no DNS name, a wildcard health listener without its opt-in."""
    if not private_listen_wildcard:
        var wildcard = _wildcard_socket(private_listen)
        if wildcard:
            raise StartError.private_listen(wildcard.value())
    if lan_listen and not lan_listen_wildcard:
        var wildcard = _wildcard_socket(lan_listen.value())
        if wildcard:
            raise StartError.lan_listen(wildcard.value())
    if lan_address:
        var address = IpAddr.parse(lan_address.value())
        if address and _is_unspecified(_canonical(address.value())):
            raise StartError.lan_address(String(address.value()))
    for i in range(len(lan_names)):
        var reason = lan_name_refusal(lan_names[i])
        if reason:
            raise StartError.lan_name(lan_names[i], reason.value())
    if health_listen and not health_listen_wildcard:
        var wildcard = _wildcard_socket(health_listen.value())
        if wildcard:
            raise StartError.health_listen(wildcard.value())


def check_listen(flags: ServeFlags) raises StartError:
    """`check_listen_values` over the listen flags of `flags`."""
    check_listen_values(
        flags.private_listen,
        flags.private_listen_wildcard,
        flags.lan_listen,
        flags.lan_listen_wildcard,
        flags.lan_address,
        flags.lan_names,
        flags.health_listen,
        flags.health_listen_wildcard,
    )


def server_dns_names(server_names: List[String], lan_names: List[String]) -> List[String]:
    """The DNS names the server certificate names: `--server-name` in order, then each `--lan-name` not among them (a name given to both is named once)."""
    var names = List[String]()
    for i in range(len(server_names)):
        names.append(server_names[i])
    for i in range(len(lan_names)):
        var present = False
        for j in range(len(names)):
            if names[j] == lan_names[i]:
                present = True
        if not present:
            names.append(lan_names[i])
    return names^


def server_ips(lan_address: Optional[String], lan_listen: Optional[String]) raises StartError -> List[IpAddr]:
    """The IP addresses the server certificate names for the LAN listener: the one address of `--lan-address` when given, else the address of `--lan-listen`,
    either as IPv4 when it is an IPv4 address written as IPv6 (`::ffff:a.b.c.d`); empty when neither is given."""
    var ips = List[IpAddr]()
    if lan_address:
        var address = IpAddr.parse(lan_address.value())
        if not address:
            raise StartError.io("--lan-address: " + lan_address.value() + " is not an IP address")
        ips.append(_canonical(address.value()))
    elif lan_listen:
        var socket = _parse_socket(lan_listen.value())
        if not socket:
            raise StartError.io("--lan-listen: " + lan_listen.value() + " is not a socket address")
        ips.append(_canonical(socket.value().ip))
    return ips^
