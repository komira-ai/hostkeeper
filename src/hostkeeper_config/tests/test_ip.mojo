# =============================================================================
# test_ip.mojo -- IpAddr, the port of the address parsers of Rust's std::net
# (`IpAddr`, `Ipv4Addr` and `Ipv6Addr` `from_str`) and of their Display.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import IpAddr


def _octets(address: IpAddr) -> List[Int]:
    var out = List[Int]()
    var bytes = address.octets()
    for i in range(len(bytes)):
        out.append(Int(bytes[i]))
    return out^


def _v6(segments: List[Int]) -> List[Int]:
    """The 16 octets of 8 groups of 16 bits."""
    var out = List[Int]()
    for i in range(len(segments)):
        out.append(segments[i] // 256)
        out.append(segments[i] % 256)
    return out^


def _same(got: List[Int], want: List[Int]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True


def _expect(address: Optional[IpAddr], v4: Bool, want: List[Int], text: String) raises:
    if not address:
        raise Error(String("refused: ") + text)
    var value = address.value().copy()
    assert_equal(value.is_v4(), v4, text)
    assert_true(_same(_octets(value), want), text)


# Proves the IPv4 forms Rust takes are taken, with their four octets, by both
# `parse` and `parse_v4`, and refused by `parse_v6`. Catches an octet misread or
# an IPv4 text taken for IPv6.
def test_ipv4_forms_are_accepted_with_their_octets() raises:
    var texts = List[String]()
    var octets = List[List[Int]]()
    texts.append("192.0.2.10")
    octets.append([192, 0, 2, 10])
    texts.append("0.0.0.0")
    octets.append([0, 0, 0, 0])
    texts.append("255.255.255.255")
    octets.append([255, 255, 255, 255])
    for i in range(len(texts)):
        _expect(IpAddr.parse(texts[i]), True, octets[i], texts[i])
        _expect(IpAddr.parse_v4(texts[i]), True, octets[i], texts[i])
        assert_false(Bool(IpAddr.parse_v6(texts[i])), texts[i])


# Proves the IPv6 forms Rust takes are taken, with their sixteen octets, by both
# `parse` and `parse_v6`, and refused by `parse_v4`: the unspecified and loopback
# addresses, a full form, a form with `::` at the start and at the end, upper
# case digits and an embedded IPv4 address. Catches a group misplaced around
# `::` or an IPv6 text taken for IPv4.
def test_ipv6_forms_are_accepted_with_their_octets() raises:
    var texts = List[String]()
    var octets = List[List[Int]]()
    texts.append("::")
    octets.append(_v6([0, 0, 0, 0, 0, 0, 0, 0]))
    texts.append("::1")
    octets.append(_v6([0, 0, 0, 0, 0, 0, 0, 1]))
    texts.append("2001:db8::10")
    octets.append(_v6([0x2001, 0xDB8, 0, 0, 0, 0, 0, 0x10]))
    texts.append("0:0:0:0:0:0:0:1")
    octets.append(_v6([0, 0, 0, 0, 0, 0, 0, 1]))
    texts.append("::ffff:192.0.2.1")
    octets.append(_v6([0, 0, 0, 0, 0, 0xFFFF, 0xC000, 0x0201]))
    texts.append("1:2:3:4:5:6:7:8")
    octets.append(_v6([1, 2, 3, 4, 5, 6, 7, 8]))
    texts.append("1::")
    octets.append(_v6([1, 0, 0, 0, 0, 0, 0, 0]))
    texts.append("1:2:3:4:5:6:7::")
    octets.append(_v6([1, 2, 3, 4, 5, 6, 7, 0]))
    texts.append("ABCD::ef")
    octets.append(_v6([0xABCD, 0, 0, 0, 0, 0, 0, 0xEF]))
    for i in range(len(texts)):
        _expect(IpAddr.parse(texts[i]), False, octets[i], texts[i])
        _expect(IpAddr.parse_v6(texts[i]), False, octets[i], texts[i])
        assert_false(Bool(IpAddr.parse_v4(texts[i])), texts[i])


# Proves the texts Rust refuses are refused by all three parsers: the empty
# text, a leading zero, a part past 255, the wrong number of parts, white space,
# a sign, an empty part, brackets, a doubled or tripled `::`, a non-hex digit,
# too many groups, a group of five digits, a short embedded IPv4 address, a zone
# and a port. Catches a loose grammar taking what an address may not be.
def test_the_texts_rust_refuses_are_refused() raises:
    var bad = List[String]()
    bad.append("")
    bad.append("192.0.02.1")
    bad.append("256.0.0.0")
    bad.append("1.2.3")
    bad.append("192.0.2.1.5")
    bad.append("192.0.2.1 ")
    bad.append(" 192.0.2.1")
    bad.append("+192.0.2.1")
    bad.append("1..2.3")
    bad.append("[::1]")
    bad.append("::1::")
    bad.append(":::")
    bad.append("g::1")
    bad.append("1:2:3:4:5:6:7:8:9")
    bad.append("12345::")
    bad.append("1:2:3:4:5:6:7:8::")
    bad.append("::ffff:1.2.3")
    bad.append("::1%eth0")
    bad.append("192.0.2.1:80")
    for i in range(len(bad)):
        assert_false(Bool(IpAddr.parse(bad[i])), bad[i])
        assert_false(Bool(IpAddr.parse_v4(bad[i])), bad[i])
        assert_false(Bool(IpAddr.parse_v6(bad[i])), bad[i])


# Proves the same text parsed twice is equal, different addresses are not, and
# an IPv4 address is never equal to an IPv6 address even with the same embedded
# bytes. Catches an equality that ignores the family or a part of the address.
def test_equality_and_the_two_families_are_distinct() raises:
    var a = IpAddr.parse("192.0.2.10").value().copy()
    var b = IpAddr.parse("192.0.2.10").value().copy()
    var c = IpAddr.parse("192.0.2.11").value().copy()
    assert_true(a == b)
    assert_false(a != b)
    assert_false(a == c)
    assert_true(a != c)
    assert_true(a == IpAddr.v4(UInt8(192), UInt8(0), UInt8(2), UInt8(10)))
    var mapped = IpAddr.parse("::ffff:192.0.2.1").value().copy()
    var v4 = IpAddr.parse("192.0.2.1").value().copy()
    assert_false(mapped == v4)
    assert_true(mapped != v4)
    assert_true(v4.is_v4())
    assert_false(mapped.is_v4())
    var loopback = IpAddr.parse("::1").value().copy()
    var segments = List[UInt16]()
    for i in range(7):
        segments.append(UInt16(0))
    segments.append(UInt16(1))
    assert_true(loopback == IpAddr.v6(segments))
    assert_true(IpAddr.parse("::1").value() == IpAddr.parse("0:0:0:0:0:0:0:1").value())
    assert_true(IpAddr.parse("ABCD::ef").value() == IpAddr.parse("abcd::EF").value())


# Proves an address prints as Rust's Display writes it: IPv4 dotted, IPv6 in the
# shortest form with the longest run of zero groups as `::`, and an IPv4-mapped
# address with its IPv4 tail. Catches a printed address that Rust would write
# differently, which a refusal text or a stored address would then show.
def test_addresses_print_as_rust_displays_them() raises:
    assert_equal(String(IpAddr.parse("192.0.2.10").value()), "192.0.2.10")
    assert_equal(String(IpAddr.parse("::1").value()), "::1")
    assert_equal(String(IpAddr.parse("2001:db8::10").value()), "2001:db8::10")
    assert_equal(
        String(IpAddr.parse("::ffff:192.0.2.1").value()), "::ffff:192.0.2.1"
    )
    assert_equal(
        String(IpAddr.parse("1:0:0:1:0:0:0:1").value()), "1:0:0:1::1"
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
