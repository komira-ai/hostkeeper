# =============================================================================
# ipmi_lan.mojo -- the BMC's LAN settings, asked of the BMC through the `Ipmi` port: its MAC and its IPv4 address.
# =============================================================================
#
# The port of `Ipmi`, `LAN_MAC_PARAMETER`, `LAN_IP_PARAMETER`, `LAN_CHANNELS`, `parse_lan_mac`, `parse_lan_ip`, `BmcLan` and
# `bmc_lan` of crates/hostkeeper-enroll/src/claims.rs: `Get LAN Configuration Parameters` (network function Transport 0x0C,
# command 0x02) for parameter 5 gives the BMC's MAC and for parameter 3 its address, on the first channel of 1 to 11 that
# answers with a MAC.
#
# This is a stand-in until the enrollment (step H18) is ported; that step moves this module into `hostkeeper_enroll` and
# changes no caller. The daemon's `DevIpmi` (`ipmi_device`) is the one implementation of the port; the BMC report of the
# heartbeat (`bmc`) reads through it.
#
# Deviations from the Rust:
#   * `Ipmi` is a generic bound, not a trait object; `io::Result` is `raises IoError`.
#   * `LAN_CHANNELS` (a range) is `LAN_FIRST_CHANNEL` and `LAN_LAST_CHANNEL`, both included.
#   * `Ipv4Addr` is `Ipv4Addr` here: four octets that write as dotted decimal (`std::net::Ipv4Addr`'s `Display`), with the
#     five predicates `parse_lan_ip` refuses by.
#   * `bmc_mac` (the MAC alone, private to the Rust's claims) is not ported: it is the claims', not the heartbeat's.
# =============================================================================

from hostkeeper_steps._sys import IoError

comptime LAN_MAC_PARAMETER: UInt8 = 5
"""The LAN configuration parameter that holds the BMC's MAC address."""

comptime LAN_IP_PARAMETER: UInt8 = 3
"""The LAN configuration parameter that holds the BMC's IPv4 address."""

comptime LAN_FIRST_CHANNEL: UInt8 = 1
"""The first channel asked for the BMC's MAC: IPMI's channel numbers 1 to 11 (0 is the primary IPMB)."""

comptime LAN_LAST_CHANNEL: UInt8 = 11
"""The last channel asked (12 and up are reserved or special)."""


trait Ipmi(Copyable, Movable, Deinitable):
    """The host's BMC, asked through IPMI."""

    def lan_parameter(self, channel: UInt8, parameter: UInt8) raises IoError -> List[UInt8]:
        """The response to `Get LAN Configuration Parameters` (network function 0x0C, command 0x02) for `parameter` on
        `channel`, set and block selectors 0: the completion code first, then the response data. An error when the BMC cannot
        be asked (no device, no BMC)."""
        ...


def _hex2(byte: UInt8) -> String:
    var digits = "0123456789abcdef"
    var d = digits.as_bytes()
    var out = List[UInt8]()
    out.append(d[Int(byte >> 4)])
    out.append(d[Int(byte & 0x0F)])
    return String(unsafe_from_utf8=Span(out))


def parse_lan_mac(response: List[UInt8]) -> Optional[String]:
    """The MAC address in `response`, a response to `Get LAN Configuration Parameters` for parameter 5, as lower-case
    `aa:bb:cc:dd:ee:ff`: exactly a completion code of 0, the parameter revision and six bytes. Any other response, and the
    all-zero MAC of an unconfigured channel, is none."""
    if len(response) != 8 or response[0] != 0:
        return Optional[String]()
    var zero = True
    for i in range(2, 8):
        if response[i] != 0:
            zero = False
    if zero:
        return Optional[String]()
    var mac = String()
    for i in range(2, 8):
        if i > 2:
            mac += ":"
        mac += _hex2(response[i])
    return Optional[String](mac^)


struct Ipv4Addr(Copyable, Equatable, Movable, Writable):
    """An IPv4 address: four octets."""

    var a: UInt8
    var b: UInt8
    var c: UInt8
    var d: UInt8

    def __init__(out self, a: UInt8, b: UInt8, c: UInt8, d: UInt8):
        self.a = a
        self.b = b
        self.c = c
        self.d = d

    def is_unusable(self) -> Bool:
        """Whether no BMC can be reached at it: `0.0.0.0`, a loopback (127/8), link-local (169.254/16), multicast (224/4) or
        broadcast address."""
        if self.a == 0 and self.b == 0 and self.c == 0 and self.d == 0:
            return True
        if self.a == 127:
            return True
        if self.a == 169 and self.b == 254:
            return True
        if self.a >= 224 and self.a <= 239:
            return True
        return self.a == 255 and self.b == 255 and self.c == 255 and self.d == 255

    def __eq__(self, other: Self) -> Bool:
        return self.a == other.a and self.b == other.b and self.c == other.c and self.d == other.d

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Dotted decimal."""
        writer.write(Int(self.a), ".", Int(self.b), ".", Int(self.c), ".", Int(self.d))


def parse_lan_ip(response: List[UInt8]) -> Optional[Ipv4Addr]:
    """The IPv4 address in `response`, a response to `Get LAN Configuration Parameters` for parameter 3: exactly a completion
    code of 0, the parameter revision and four bytes. Any other response is none, and so is an address no BMC can be reached
    at: `0.0.0.0` (a channel with no address yet), a loopback, link-local, multicast or broadcast address."""
    if len(response) != 6 or response[0] != 0:
        return Optional[Ipv4Addr]()
    var ip = Ipv4Addr(response[2], response[3], response[4], response[5])
    if ip.is_unusable():
        return Optional[Ipv4Addr]()
    return Optional[Ipv4Addr](ip^)


struct BmcLan(Copyable, Equatable, Movable, Writable):
    """A BMC's LAN settings, read from the BMC through the `Ipmi` port."""

    var ip: Ipv4Addr
    """Its IPv4 address."""
    var mac: String
    """Its MAC address, as `parse_lan_mac` writes it."""

    def __init__(out self, ip: Ipv4Addr, mac: String):
        self.ip = ip.copy()
        self.mac = mac.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.ip == other.ip and self.mac == other.mac

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's `Debug` text: `BmcLan { ip: 192.0.2.12, mac: "0c:c4:7a:00:00:01" }`."""
        writer.write("BmcLan { ip: ", self.ip, ', mac: "', self.mac, '" }')


def bmc_lan[I: Ipmi](ipmi: I) -> Optional[BmcLan]:
    """The BMC's LAN settings: the MAC of the first channel of 1 to 11 that answers with one, and the address of that same
    channel. None when no channel gives a MAC, or the channel that does gives no usable address (`parse_lan_ip`): a MAC of one
    channel is never paired with the address of another. A channel that cannot be asked or answers with no MAC is passed over."""
    var found_channel = -1
    var mac = String()
    for channel in range(Int(LAN_FIRST_CHANNEL), Int(LAN_LAST_CHANNEL) + 1):
        try:
            var response = ipmi.lan_parameter(UInt8(channel), LAN_MAC_PARAMETER)
            var parsed = parse_lan_mac(response)
            if parsed:
                found_channel = channel
                mac = parsed.value().copy()
                break
        except:
            pass
    if found_channel < 0:
        return Optional[BmcLan]()
    try:
        var response = ipmi.lan_parameter(UInt8(found_channel), LAN_IP_PARAMETER)
        var ip = parse_lan_ip(response)
        if not ip:
            return Optional[BmcLan]()
        return Optional[BmcLan](BmcLan(ip.value(), mac))
    except:
        return Optional[BmcLan]()
