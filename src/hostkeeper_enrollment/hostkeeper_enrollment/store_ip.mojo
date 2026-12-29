# =============================================================================
# store_ip.mojo -- the one spelling of an IP address the store compares BMC addresses by.
# =============================================================================
#
# The Rust store holds a BMC's address as a `std::net::IpAddr`, parsed from the record's text and written back with
# `Display`, so a record that does not parse is no BMC and two spellings of one address are one. The generated
# `RunningBmc` message holds the address as text, so the store reads it through `canonical_ip`: the text Rust's `Display`
# writes for the address `text` names, or nothing when `text` is no address (as Rust's `IpAddr::from_str` reads one).
#
# IPv4 is exactly four decimal parts 0 to 255, 1 to 3 digits each, with no leading zero. IPv6 is up to 8 groups of 1 to 4
# hex digits (either case) with at most one `::`, and may end in an IPv4 address in place of the last two groups. Nothing
# else is an address: no brackets, no zone, no port, no sign, no white space. This package depends on no other package of
# the repository, so it holds its own copy of what `hostkeeper_config`'s `ip.mojo` does.
# =============================================================================


def _split(text: String, separator: Int) -> List[String]:
    """The parts of `text` between the bytes equal to `separator`; one empty part for an empty text."""
    var parts = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if Int(bytes[i]) == separator:
            parts.append(String(text[byte=start:i]))
            start = i + 1
    parts.append(String(text[byte=start : len(bytes)]))
    return parts^


def _hex_value(b: Int) -> Int:
    if b >= 48 and b <= 57:
        return b - 48
    if b >= 97 and b <= 102:
        return b - 87
    if b >= 65 and b <= 70:
        return b - 55
    return -1


def _v4_octets(text: String) -> Optional[List[UInt8]]:
    """The four octets of the dotted IPv4 address `text`, or nothing."""
    var parts = _split(text, 46)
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
            if byte < 48 or byte > 57:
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
        var digit = _hex_value(Int(bytes[i]))
        if digit < 0:
            return -1
        value = value * 16 + digit
    return value


def _groups(text: String, allow_v4: Bool) -> Optional[List[Int]]:
    """The 16-bit groups of `text`, `:` between them; an IPv4 address in the last place counts for two. An empty text
    has none."""
    var out = List[Int]()
    if text.byte_length() == 0:
        return Optional[List[Int]](out^)
    var parts = _split(text, 58)
    for i in range(len(parts)):
        var last = i == len(parts) - 1
        if last and allow_v4 and parts[i].find(".") >= 0:
            var v4 = _v4_octets(parts[i])
            if not v4:
                return Optional[List[Int]]()
            var octets = v4.value().copy()
            out.append(Int(octets[0]) * 256 + Int(octets[1]))
            out.append(Int(octets[2]) * 256 + Int(octets[3]))
        else:
            var value = _group(parts[i])
            if value < 0:
                return Optional[List[Int]]()
            out.append(value)
    return Optional[List[Int]](out^)


def _v6_groups(text: String) -> Optional[List[Int]]:
    """The eight groups of the IPv6 address `text`, or nothing."""
    var gap = text.find("::")
    var length = text.byte_length()
    if gap < 0:
        var whole = _groups(text, True)
        if not whole or len(whole.value()) != 8:
            return Optional[List[Int]]()
        return whole^
    var head = _groups(String(text[byte=0:gap]), False)
    var after = String(text[byte = gap + 2 : length])
    if after.startswith(":") or not head:
        return Optional[List[Int]]()
    var rest = _groups(after, True)
    if not rest:
        return Optional[List[Int]]()
    var groups = head.value().copy()
    var below = rest.value().copy()
    # `::` stands for at least one group of zeros.
    if len(groups) + len(below) > 7:
        return Optional[List[Int]]()
    for _ in range(8 - len(groups) - len(below)):
        groups.append(0)
    for i in range(len(below)):
        groups.append(below[i])
    return Optional[List[Int]](groups^)


def _hex(value: Int) -> String:
    """`value` as lower-case hex digits, no leading zeros."""
    if value == 0:
        return String("0")
    var out = String()
    var rest = value
    while rest > 0:
        var digit = rest % 16
        out = chr(48 + digit if digit < 10 else 87 + digit) + out
        rest = rest // 16
    return out^


def _join(groups: List[Int], start: Int, end: Int) -> String:
    var text = String()
    for i in range(start, end):
        if i > start:
            text += ":"
        text += _hex(groups[i])
    return text^


def _v6_text(groups: List[Int]) -> String:
    """The groups as Rust's `Ipv6Addr` `Display` writes them."""
    var mapped = True
    for i in range(5):
        if groups[i] != 0:
            mapped = False
    if mapped and groups[5] == 0xFFFF:
        return String("::ffff:") + String(groups[6] // 256) + "." + String(groups[6] % 256) + "." + String(
            groups[7] // 256
        ) + "." + String(groups[7] % 256)
    # The longest run of zero groups, the first of equal runs, written as `::` when it is 2 or more.
    var best_at = 0
    var best_len = 0
    var run_at = 0
    var run_len = 0
    for i in range(8):
        if groups[i] == 0:
            if run_len == 0:
                run_at = i
            run_len += 1
            if run_len > best_len:
                best_at = run_at
                best_len = run_len
        else:
            run_len = 0
    if best_len < 2:
        return _join(groups, 0, 8)
    return _join(groups, 0, best_at) + "::" + _join(groups, best_at + best_len, 8)


def canonical_ip(text: String) -> Optional[String]:
    """The text Rust's `Display` writes for the IPv4 or IPv6 address `text` names, or nothing when `text` names none."""
    var v4 = _v4_octets(text)
    if v4:
        var o = v4.value().copy()
        return Optional[String](String(Int(o[0])) + "." + String(Int(o[1])) + "." + String(Int(o[2])) + "." + String(Int(o[3])))
    var v6 = _v6_groups(text)
    if v6:
        return Optional[String](_v6_text(v6.value()))
    return Optional[String]()
