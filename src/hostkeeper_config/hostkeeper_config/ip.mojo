# =============================================================================
# ip.mojo -- an IPv4 or IPv6 address, read and written as Rust's std::net does.
# =============================================================================
#
# The port of the address parsers of Rust's `std::net` (`IpAddr`, `Ipv4Addr` and
# `Ipv6Addr` `from_str`) and of their `Display`, which crates/hostkeeper-config
# (daemon.rs, url.rs, manifest.rs) calls.
#
# IPv4 is exactly four decimal parts 0 to 255, 1 to 3 digits each, with no
# leading zero. IPv6 is up to 8 groups of 1 to 4 hex digits (either case) with
# at most one `::`, and may end in an IPv4 address in place of the last two
# groups. Nothing else is an address: no brackets, no zone, no port, no sign, no
# white space.
# =============================================================================

from hostkeeper_config._text import find_byte, hex_lower, hex_value, is_digit, is_hex_digit, slice, split, tail


def _v4_octets(text: String) -> Optional[List[UInt8]]:
    """The four octets of the dotted IPv4 address `text`, or nothing."""
    var parts = split(text, 46)
    if len(parts) != 4:
        return Optional[List[UInt8]]()
    var octets = List[UInt8]()
    for i in range(4):
        var bytes = parts[i].as_bytes()
        var width = len(bytes)
        if width < 1 or width > 3:
            return Optional[List[UInt8]]()
        var value = 0
        for j in range(width):
            var byte = Int(bytes[j])
            if not is_digit(byte):
                return Optional[List[UInt8]]()
            value = value * 10 + (byte - 48)
        if width > 1 and Int(bytes[0]) == 48:
            return Optional[List[UInt8]]()
        if value > 255:
            return Optional[List[UInt8]]()
        octets.append(UInt8(value))
    return Optional[List[UInt8]](octets^)


def _group(text: String) -> Int:
    """The value of a group of 1 to 4 hex digits, or -1."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > 4:
        return -1
    var value = 0
    for i in range(len(bytes)):
        if not is_hex_digit(Int(bytes[i])):
            return -1
        value = value * 16 + hex_value(Int(bytes[i]))
    return value


def _groups(text: String, allow_v4: Bool) -> Optional[List[UInt16]]:
    """The 16-bit groups of `text`, `:` between them; an IPv4 address in the last place counts for two. An empty text has none."""
    var out = List[UInt16]()
    if text.byte_length() == 0:
        return Optional[List[UInt16]](out^)
    var parts = split(text, 58)
    for i in range(len(parts)):
        var last = i == len(parts) - 1
        if last and allow_v4 and find_byte(parts[i], 46) >= 0:
            var v4 = _v4_octets(parts[i])
            if not v4:
                return Optional[List[UInt16]]()
            var octets = v4.value().copy()
            out.append(UInt16(Int(octets[0]) * 256 + Int(octets[1])))
            out.append(UInt16(Int(octets[2]) * 256 + Int(octets[3])))
        else:
            var value = _group(parts[i])
            if value < 0:
                return Optional[List[UInt16]]()
            out.append(UInt16(value))
    return Optional[List[UInt16]](out^)


def _v6_groups(text: String) -> Optional[List[UInt16]]:
    """The eight groups of the IPv6 address `text`, or nothing."""
    var gap = text.find("::").or_else(-1)
    if gap < 0:
        var whole = _groups(text, True)
        if not whole or len(whole.value()) != 8:
            return Optional[List[UInt16]]()
        return whole^
    var head = _groups(slice(text, 0, gap), False)
    var after = tail(text, gap + 2)
    if after.startswith(":") or not head:
        return Optional[List[UInt16]]()
    var rest = _groups(after, True)
    if not rest:
        return Optional[List[UInt16]]()
    var groups = head.value().copy()
    var below = rest.value().copy()
    # `::` stands for at least one group of zeros.
    if len(groups) + len(below) > 7:
        return Optional[List[UInt16]]()
    for _ in range(8 - len(groups) - len(below)):
        groups.append(UInt16(0))
    for i in range(len(below)):
        groups.append(below[i])
    return Optional[List[UInt16]](groups^)


struct IpAddr(Copyable, Equatable, Movable, Writable):
    """An IPv4 or an IPv6 address."""

    var _is_v4: Bool
    var _octets: List[UInt8]

    def __init__(out self, is_v4: Bool, var octets: List[UInt8]):
        self._is_v4 = is_v4
        self._octets = octets^

    @staticmethod
    def v4(a: UInt8, b: UInt8, c: UInt8, d: UInt8) -> IpAddr:
        """The IPv4 address `a.b.c.d`."""
        var octets = List[UInt8]()
        octets.append(a)
        octets.append(b)
        octets.append(c)
        octets.append(d)
        return IpAddr(True, octets^)

    @staticmethod
    def v6(segments: List[UInt16]) -> IpAddr:
        """The IPv6 address of the eight 16-bit `segments`."""
        var octets = List[UInt8]()
        for i in range(len(segments)):
            octets.append(UInt8(Int(segments[i]) // 256))
            octets.append(UInt8(Int(segments[i]) % 256))
        return IpAddr(False, octets^)

    @staticmethod
    def parse_v4(text: String) -> Optional[IpAddr]:
        """The IPv4 address `text` writes, as Rust's `Ipv4Addr::from_str` reads it."""
        var octets = _v4_octets(text)
        if not octets:
            return Optional[IpAddr]()
        return Optional[IpAddr](IpAddr(True, octets.value().copy()))

    @staticmethod
    def parse_v6(text: String) -> Optional[IpAddr]:
        """The IPv6 address `text` writes, as Rust's `Ipv6Addr::from_str` reads it."""
        var groups = _v6_groups(text)
        if not groups:
            return Optional[IpAddr]()
        return Optional[IpAddr](IpAddr.v6(groups.value()))

    @staticmethod
    def parse(text: String) -> Optional[IpAddr]:
        """The address `text` writes, IPv4 or IPv6, as Rust's `IpAddr::from_str` reads it."""
        var v4 = IpAddr.parse_v4(text)
        if v4:
            return v4^
        return IpAddr.parse_v6(text)

    def is_v4(self) -> Bool:
        """Whether this is an IPv4 address."""
        return self._is_v4

    def octets(self) -> List[UInt8]:
        """The 4 octets of an IPv4 address or the 16 octets of an IPv6 address."""
        return self._octets.copy()

    def _segment(self, index: Int) -> Int:
        return Int(self._octets[2 * index]) * 256 + Int(self._octets[2 * index + 1])

    def __eq__(self, other: Self) -> Bool:
        return self._is_v4 == other._is_v4 and self._octets == other._octets

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self._is_v4:
            writer.write(
                Int(self._octets[0]), ".", Int(self._octets[1]), ".", Int(self._octets[2]), ".", Int(self._octets[3])
            )
            return
        var mapped = True
        for i in range(5):
            if self._segment(i) != 0:
                mapped = False
        if mapped and self._segment(5) == 0xFFFF:
            writer.write(
                "::ffff:", Int(self._octets[12]), ".", Int(self._octets[13]), ".", Int(self._octets[14]), ".", Int(self._octets[15])
            )
            return
        # The longest run of zero groups, the first of equal runs, written as `::` when it is 2 or more.
        var best_at = 0
        var best_len = 0
        var run_at = 0
        var run_len = 0
        for i in range(8):
            if self._segment(i) == 0:
                if run_len == 0:
                    run_at = i
                run_len += 1
                if run_len > best_len:
                    best_at = run_at
                    best_len = run_len
            else:
                run_len = 0
        if best_len < 2:
            writer.write(self._join(0, 8))
        else:
            writer.write(self._join(0, best_at), "::", self._join(best_at + best_len, 8))

    def _join(self, start: Int, end: Int) -> String:
        """The groups from `start` up to `end` in hexadecimal, `:` between them."""
        var text = String()
        for i in range(start, end):
            if i > start:
                text += ":"
            text += hex_lower(self._segment(i))
        return text^
