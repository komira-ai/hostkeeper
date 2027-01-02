# =============================================================================
# address.mojo -- where the coordinator dials a device: an IP address or a DNS name.
# =============================================================================
#
# The port of `Address` and the DNS-name rules of crates/hostkeeper-console/src/targets.rs. An IP address is written as Rust's
# `IpAddr` reads it (no brackets, no port, no zone, no leading zero in an IPv4 octet: the config package's `IpAddr.parse`), and
# an IPv4 address written as IPv6 (`::ffff:192.0.2.12`) is that IPv4 address (`to_canonical`: only the mapped form, not the
# compatible `::a.b.c.d`). A DNS name is labels of 1 to 63 bytes of letters, digits and `-`, none starting or ending with `-`,
# at most 253 bytes in all, the last not a number (a resolver reads digits alone, or `0x` and hex digits, as a part of an IPv4
# address); it is kept in lower case.
# =============================================================================

from hostkeeper_config.ip import IpAddr

comptime MAX_NAME_BYTES = 253
"""The longest DNS name."""
comptime MAX_LABEL_BYTES = 63
"""The longest label of a DNS name."""


def to_canonical(ip: IpAddr) -> IpAddr:
    """`ip` with an IPv4-mapped IPv6 address turned into its IPv4 address; every other address as it is."""
    if ip.is_v4():
        return ip.copy()
    var o = ip.octets()
    for i in range(10):
        if o[i] != 0:
            return ip.copy()
    if o[10] != 0xFF or o[11] != 0xFF:
        return ip.copy()
    return IpAddr.v4(o[12], o[13], o[14], o[15])


def _is_alnum_or_dash(c: UInt8) -> Bool:
    return (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 45


def _is_hex_digit(c: UInt8) -> Bool:
    return (c >= 48 and c <= 57) or (c >= 65 and c <= 70) or (c >= 97 and c <= 102)


def is_number(label: String) -> Bool:
    """Whether `label` is a number as a resolver reads a part of an IPv4 address: decimal or octal digits alone (the empty
    label too), or `0x` (or `0X`) and hex digits (or none)."""
    var b = label.as_bytes()
    if len(b) >= 2 and b[0] == 48 and (b[1] == 120 or b[1] == 88):
        for i in range(2, len(b)):
            if not _is_hex_digit(b[i]):
                return False
        return True
    for i in range(len(b)):
        if b[i] < 48 or b[i] > 57:
            return False
    return True


def _labels(text: String) -> List[String]:
    """The parts of `text` between its dots (an empty part where two dots meet, and at either end)."""
    var out = List[String]()
    var b = text.as_bytes()
    var start = 0
    for i in range(len(b) + 1):
        if i == len(b) or b[i] == 46:
            out.append(String(text[byte=start:i]))
            start = i + 1
    return out^


def is_dns_name(text: String) -> Bool:
    """Whether `text` is a DNS name: dot-separated labels of 1 to 63 bytes of letters, digits and `-`, none starting or
    ending with `-`, at most 253 bytes in all, the last not a number."""
    if len(text.as_bytes()) < 1 or len(text.as_bytes()) > MAX_NAME_BYTES:
        return False
    var labels = _labels(text)
    for i in range(len(labels)):
        var b = labels[i].as_bytes()
        if len(b) < 1 or len(b) > MAX_LABEL_BYTES:
            return False
        for k in range(len(b)):
            if not _is_alnum_or_dash(b[k]):
                return False
        if b[0] == 45 or b[len(b) - 1] == 45:
            return False
    return not is_number(labels[len(labels) - 1])


def _lower(text: String) -> String:
    var out = List[UInt8]()
    var b = text.as_bytes()
    for i in range(len(b)):
        var c = b[i]
        if c >= 65 and c <= 90:
            c += 32
        out.append(c)
    return String(unsafe_from_utf8=Span(out))


struct Address(Copyable, Equatable, Movable, Writable):
    """Where the coordinator dials a device: an IP address (canonical) or a DNS name (lower case)."""

    var _ip: Optional[IpAddr]
    var _name: String

    def __init__(out self, *, ip: IpAddr):
        self._ip = Optional[IpAddr](to_canonical(ip))
        self._name = String()

    def __init__(out self, *, name: String):
        """A DNS name, as it is; `parse` is what checks and lowers it."""
        self._ip = Optional[IpAddr]()
        self._name = name.copy()

    @staticmethod
    def parse(text: String) -> Optional[Address]:
        """The address `text` is, if it is one: an IP address first, else a DNS name, lowered."""
        var ip = IpAddr.parse(text)
        if ip:
            return Optional[Address](Address(ip=ip.value()))
        if is_dns_name(text):
            return Optional[Address](Address(name=_lower(text)))
        return Optional[Address]()

    def is_ip(self) -> Bool:
        """Whether this is an IP address (else a name)."""
        return Bool(self._ip)

    def ip(self) -> Optional[IpAddr]:
        """The IP address, for an IP address."""
        return self._ip.copy()

    def name(self) -> String:
        """The DNS name, for a name (empty for an IP address)."""
        return self._name.copy()

    def __eq__(self, other: Self) -> Bool:
        if Bool(self._ip) != Bool(other._ip):
            return False
        if self._ip:
            return self._ip.value() == other._ip.value()
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self._ip:
            writer.write(self._ip.value())
        else:
            writer.write(self._name)
