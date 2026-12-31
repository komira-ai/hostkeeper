# =============================================================================
# bmc.mojo -- the host's BMC, asked through IPMI: its MAC address (a claim of a
# Linux host) and its LAN settings (what the heartbeat reports).
# =============================================================================
#
# The port of the BMC half of crates/hostkeeper-enroll/src/claims.rs. The BMC MAC
# is parameter 5 of the BMC's LAN configuration parameters (IPMI `Get LAN
# Configuration Parameters`, network function 0x0C, command 0x02), asked on
# channels 1 to 11 in order through the `Ipmi` port; the first channel that
# answers with a non-zero MAC gives the claim (`parse_lan_mac`). No implementation
# of `Ipmi` is in this package: reading the IPMI device needs root and an
# `ioctl`; the daemon's reader is given to `LinuxClaims.with_ipmi`.
#
# The daemon's heartbeat reads the BMC's address the same way (`bmc_lan`):
# parameter 3 of the channel that gave the MAC (`parse_lan_ip`).
# =============================================================================

from hostkeeper_steps._sys import IoError

comptime LAN_MAC_PARAMETER = UInt8(5)
"""The LAN configuration parameter that holds the BMC's MAC address."""

comptime LAN_IP_PARAMETER = UInt8(3)
"""The LAN configuration parameter that holds the BMC's IPv4 address."""

comptime LAN_CHANNEL_FIRST = 1
"""The first channel asked for the BMC's MAC: IPMI's channel numbers 1 to 11 (0 is the primary IPMB, 12 and up are
reserved or special)."""

comptime LAN_CHANNEL_LAST = 11
"""The last channel asked."""


trait Ipmi(Deinitable, Movable):
    """The host's BMC, asked through IPMI."""

    def lan_parameter(self, channel: UInt8, parameter: UInt8) raises IoError -> List[UInt8]:
        """The response to `Get LAN Configuration Parameters` (network function 0x0C, command 0x02) for `parameter` on
        `channel`, set and block selectors 0: the completion code first, then the response data. An error when the BMC
        cannot be asked (no device, no BMC).
        """
        ...


struct NoIpmi(Ipmi):
    """The type of a `LinuxClaims` that has no BMC reader: asking it is an error, and `LinuxClaims` never asks it."""

    def __init__(out self):
        pass

    def lan_parameter(self, channel: UInt8, parameter: UInt8) raises IoError -> List[UInt8]:
        raise IoError.other("no BMC reader")


def _hex2(byte: UInt8) -> String:
    """`byte` as two lower-case hex digits."""
    var digits = "0123456789abcdef".as_bytes()
    var out = String()
    out += chr(Int(digits[Int(byte >> 4)]))
    out += chr(Int(digits[Int(byte & 0x0F)]))
    return out^


def parse_lan_mac(response: Span[UInt8, _]) -> Optional[String]:
    """The MAC address in `response`, a response to `Get LAN Configuration Parameters` for parameter 5, as lower-case
    `aa:bb:cc:dd:ee:ff`: exactly a completion code of 0, the parameter revision and six bytes. Any other response, and
    the all-zero MAC of an unconfigured channel, is `None`.
    """
    if len(response) != 8 or response[0] != 0:
        return Optional[String]()
    var any = False
    for i in range(2, 8):
        if response[i] != 0:
            any = True
    if not any:
        return Optional[String]()
    var out = String()
    for i in range(2, 8):
        if i > 2:
            out += ":"
        out += _hex2(response[i])
    return Optional[String](out^)


struct Ipv4(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """An IPv4 address, written as dotted decimal."""

    var a: UInt8
    var b: UInt8
    var c: UInt8
    var d: UInt8

    def __init__(out self, a: UInt8, b: UInt8, c: UInt8, d: UInt8):
        self.a = a
        self.b = b
        self.c = c
        self.d = d

    def __eq__(self, other: Self) -> Bool:
        return self.a == other.a and self.b == other.b and self.c == other.c and self.d == other.d

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(Int(self.a), ".", Int(self.b), ".", Int(self.c), ".", Int(self.d))


def parse_lan_ip(response: Span[UInt8, _]) -> Optional[Ipv4]:
    """The IPv4 address in `response`, a response to `Get LAN Configuration Parameters` for parameter 3: exactly a
    completion code of 0, the parameter revision and four bytes. Any other response is `None`, and so is an address no
    BMC can be reached at: `0.0.0.0` (a channel with no address yet), a loopback, link-local, multicast or broadcast
    address.
    """
    if len(response) != 6 or response[0] != 0:
        return Optional[Ipv4]()
    var ip = Ipv4(response[2], response[3], response[4], response[5])
    var unspecified = ip.a == 0 and ip.b == 0 and ip.c == 0 and ip.d == 0
    var loopback = ip.a == 127
    var link_local = ip.a == 169 and ip.b == 254
    var multicast = ip.a >= 224 and ip.a <= 239
    var broadcast = ip.a == 255 and ip.b == 255 and ip.c == 255 and ip.d == 255
    if unspecified or loopback or link_local or multicast or broadcast:
        return Optional[Ipv4]()
    return Optional[Ipv4](ip)


struct BmcLan(Copyable, Equatable, Movable):
    """A BMC's LAN settings, read from the BMC through the `Ipmi` port."""

    var ip: Ipv4
    """Its IPv4 address."""
    var mac: String
    """Its MAC address, as `parse_lan_mac` writes it."""

    def __init__(out self, ip: Ipv4, mac: String):
        self.ip = ip
        self.mac = mac.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.ip == other.ip and self.mac == other.mac

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def bmc_lan[I: Ipmi](ipmi: I) -> Optional[BmcLan]:
    """The BMC's LAN settings: the MAC of the first channel of 1 to 11 that answers with one (as the BMC MAC claim takes
    it), and the address of that same channel. `None` when no channel gives a MAC, or the channel that does gives no
    usable address (`parse_lan_ip`): a MAC of one channel is never paired with the address of another.
    """
    var mac = Optional[String]()
    var channel = 0
    for candidate in range(LAN_CHANNEL_FIRST, LAN_CHANNEL_LAST + 1):
        try:
            var response = ipmi.lan_parameter(UInt8(candidate), LAN_MAC_PARAMETER)
            mac = parse_lan_mac(Span(response))
        except:
            continue
        if mac:
            channel = candidate
            break
    if not mac:
        return Optional[BmcLan]()
    try:
        var response = ipmi.lan_parameter(UInt8(channel), LAN_IP_PARAMETER)
        var ip = parse_lan_ip(Span(response))
        if not ip:
            return Optional[BmcLan]()
        return Optional[BmcLan](BmcLan(ip.value(), mac.value()))
    except:
        return Optional[BmcLan]()


def bmc_mac[I: Ipmi](ipmi: I) -> Optional[String]:
    """The BMC's MAC: the first channel of 1 to 11 that answers with one. A channel that cannot be asked or answers with
    no MAC is passed over.
    """
    for channel in range(LAN_CHANNEL_FIRST, LAN_CHANNEL_LAST + 1):
        try:
            var response = ipmi.lan_parameter(UInt8(channel), LAN_MAC_PARAMETER)
            var mac = parse_lan_mac(Span(response))
            if mac:
                return mac^
        except:
            continue
    return Optional[String]()
