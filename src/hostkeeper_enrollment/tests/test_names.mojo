# =============================================================================
# test_names.mojo -- the names enrollment deals in: host ids, roles, service
# names, the SHA-256 of a public key and MAC addresses.
# =============================================================================
#
# The port of `names_follow_their_grammars` and `a_key_hash_has_one_spelling`
# (crates/hostkeeper-enrollment/tests/units.rs) and of the two MAC tests that
# touch only the names (tests/macs.rs: `a_mac_reads_in_every_spelling_and_is_
# written_in_one`, `only_a_universally_administered_unicast_mac_is_the_makers`).
# The key hash expected here is komira's SHA-256 of the key's bytes, never the
# code under test. The Rust `Debug` forms (`KeyHash(..)`, `MacAddress(..)`) have
# no Mojo counterpart: a value writes as itself.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower, sha256
from crypto.cert import P256PrivateKey

from hostkeeper_enrollment.names import (
    BadName,
    HostId,
    KeyHash,
    MacAddress,
    Role,
    ServiceName,
)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _prefix(text: String, count: Int) -> String:
    var out = String()
    var bytes = text.as_bytes()
    for i in range(count):
        out += chr(Int(bytes[i]))
    return out^


def _host_refusal(text: String) raises -> BadName:
    var caught = Optional[BadName]()
    try:
        _ = HostId.parse(text)
    except e:
        caught = Optional[BadName](e)
    if not caught:
        raise Error(String("read as a host id: ") + text)
    return caught.take()


def _role_refusal(text: String) raises -> BadName:
    var caught = Optional[BadName]()
    try:
        _ = Role.parse(text)
    except e:
        caught = Optional[BadName](e)
    if not caught:
        raise Error(String("read as a role: ") + text)
    return caught.take()


def _service_refusal(text: String) raises -> BadName:
    var caught = Optional[BadName]()
    try:
        _ = ServiceName.parse(text)
    except e:
        caught = Optional[BadName](e)
    if not caught:
        raise Error(String("read as a service name: ") + text)
    return caught.take()


def _mac_refusal(text: String) raises -> BadName:
    var caught = Optional[BadName]()
    try:
        _ = MacAddress.parse(text)
    except e:
        caught = Optional[BadName](e)
    if not caught:
        raise Error(String("read as a MAC address: ") + text)
    return caught.take()


def _mac(text: String) raises -> MacAddress:
    return MacAddress.parse(text)


# Proves a host id of 1 to 63 bytes of a-z, 0-9 and - that neither starts nor
# ends with - is read as itself, and anything else is refused with the name,
# the text and the grammar. Catches a host id outside its grammar being
# accepted, or one inside it refused, at each boundary.
def test_host_ids_follow_their_grammar() raises:
    var ok = List[String]()
    ok.append("a")
    ok.append("0")
    ok.append("web-1")
    ok.append("a-b-c")
    ok.append(_repeat("a", 63))
    for i in range(len(ok)):
        assert_equal(HostId.parse(ok[i]).as_str(), ok[i])
    var bad = List[String]()
    bad.append("")
    bad.append("-a")
    bad.append("a-")
    bad.append("A")
    bad.append("a_b")
    bad.append("a.b")
    bad.append("a b")
    bad.append(_repeat("a", 64))
    for i in range(len(bad)):
        var refused = _host_refusal(bad[i])
        assert_equal(refused.what, "host id", bad[i])
        assert_equal(refused.value, bad[i], bad[i])
        assert_equal(refused.grammar, HostId.GRAMMAR, bad[i])
    assert_equal(
        String(_host_refusal("A")),
        'host id "A" does not match its grammar '
        "(1 to 63 of a-z, 0-9 and -, not starting or ending with -)",
    )
    assert_equal(String(HostId.parse("web-1")), "web-1")


# Proves a role is 1 to 32 bytes of the host id alphabet and the refusal names
# a role. Catches a role limit of another length, or a role that may start with
# - or hold upper case.
def test_roles_follow_their_grammar() raises:
    assert_equal(Role.parse(_repeat("a", 32)).as_str(), _repeat("a", 32))
    assert_equal(Role.parse("web").as_str(), "web")
    var bad = List[String]()
    bad.append("")
    bad.append(_repeat("a", 33))
    bad.append("Web")
    bad.append("-web")
    for i in range(len(bad)):
        var refused = _role_refusal(bad[i])
        assert_equal(refused.what, "role", bad[i])
        assert_equal(refused.grammar, Role.GRAMMAR, bad[i])
    assert_equal(
        String(_role_refusal("Web")),
        'role "Web" does not match its grammar '
        "(1 to 32 of a-z, 0-9 and -, not starting or ending with -)",
    )


# Proves a service name is 1 to 255 of the POSIX portable filename characters
# that does not begin with - or . (and may end with -). Catches a service name
# that starts with a dot or a dash accepted, or a / or a + let through.
def test_service_names_follow_their_grammar() raises:
    var ok = List[String]()
    ok.append("api")
    ok.append("Api_v2")
    ok.append("a-b")
    ok.append("api-")
    ok.append("a.b")
    ok.append("_x")
    ok.append("0")
    ok.append(_repeat("a", 255))
    for i in range(len(ok)):
        assert_equal(ServiceName.parse(ok[i]).as_str(), ok[i])
    var bad = List[String]()
    bad.append("")
    bad.append("-api")
    bad.append(".api")
    bad.append("a+b")
    bad.append("a b")
    bad.append("a/b")
    bad.append(_repeat("a", 256))
    for i in range(len(bad)):
        var refused = _service_refusal(bad[i])
        assert_equal(refused.what, "service name", bad[i])
        assert_equal(refused.grammar, ServiceName.GRAMMAR, bad[i])
    assert_equal(
        String(_service_refusal("-api")),
        'service name "-api" does not match its grammar '
        "(1 to 255 of A-Z, a-z, 0-9, ., _ and -, not beginning with - or .)",
    )


# Proves names compare by their text and order by it, so a set of them has one
# order. Catches a comparison by identity or a name that ignores its text.
def test_names_compare_and_order_by_their_text() raises:
    assert_true(HostId.parse("web-1") == HostId.parse("web-1"))
    assert_false(HostId.parse("web-1") == HostId.parse("web-2"))
    assert_true(HostId.parse("a") < HostId.parse("b"))
    assert_false(HostId.parse("b") < HostId.parse("a"))
    assert_true(Role.parse("db") == Role.parse("db"))
    assert_true(Role.parse("db") < Role.parse("web"))
    assert_true(ServiceName.parse("api") == ServiceName.parse("api"))
    assert_true(ServiceName.parse("api") < ServiceName.parse("web"))


# Proves a key hash has one spelling (64 lower-case hex digits), that it is the
# SHA-256 of the key's bytes, and that wrong lengths and upper case are no hash.
# Catches a key hash with a second spelling (upper-case hex), of the wrong
# length, or not the SHA-256 of the key.
def test_a_key_hash_has_one_spelling() raises:
    var key = P256PrivateKey.generate()
    var spki = key.public_key_der()
    var hash = KeyHash.of_spki(Span(spki))
    var independent = sha256(Span(spki))
    var expected = hex_lower(Span(independent))
    assert_equal(hash.to_hex(), expected)
    assert_equal(len(hash.to_hex().as_bytes()), 64)
    assert_equal(String(hash), expected)
    var bytes = hash.as_bytes()
    assert_equal(len(bytes), 32)
    for i in range(32):
        assert_equal(bytes[i], independent[i])

    var from_hex = KeyHash.from_hex(expected)
    assert_true(Bool(from_hex))
    assert_true(from_hex.value() == hash)
    assert_false(Bool(KeyHash.from_hex(expected.upper())))
    assert_false(Bool(KeyHash.from_hex(_prefix(expected, 62))))
    assert_false(Bool(KeyHash.from_hex("zz")))
    var from_bytes = KeyHash.from_bytes(Span(bytes))
    assert_true(Bool(from_bytes))
    assert_true(from_bytes.value() == hash)
    var short = List[UInt8]()
    for _ in range(31):
        short.append(0)
    assert_false(Bool(KeyHash.from_bytes(Span(short))))


# Proves the constant-time comparison answers as equality does for equal hashes
# and for hashes differing in the first byte, the last byte or one bit.
# Catches a comparison that stops at the first byte, or that compares only part.
def test_key_hashes_compare_over_every_byte() raises:
    var base = List[UInt8]()
    for i in range(32):
        base.append(UInt8(i))
    var hash = KeyHash.from_bytes(Span(base)).value().copy()
    assert_true(hash.equals_in_constant_time(hash))
    for at in [0, 15, 31]:
        var other = base.copy()
        other[at] = other[at] ^ 1
        var changed = KeyHash.from_bytes(Span(other)).value().copy()
        assert_false(hash.equals_in_constant_time(changed), String(at))
        assert_false(changed.equals_in_constant_time(hash), String(at))
        assert_false(hash == changed)


# Proves a MAC reads in every spelling (colon, dash, none; either case), is
# written in one (lower case, colon-separated) and that text that is not six
# octets is refused with the grammar. Catches `aa:bb:..` and `AA-BB-..` read as
# two machines, a MAC written in more than one spelling, and text that is not
# six octets (five or seven octets, mixed or misplaced separators, a non-hex
# digit, a sign, a multi-byte character) read as a MAC.
def test_a_mac_reads_in_every_spelling_and_is_written_in_one() raises:
    var one = _mac("0c:c4:7a:1f:ab:02")
    var spellings = List[String]()
    spellings.append("0C:C4:7A:1F:AB:02")
    spellings.append("0c-c4-7a-1f-ab-02")
    spellings.append("0C-c4-7A-1f-AB-02")
    spellings.append("0CC47A1FAB02")
    spellings.append("0cc47a1fab02")
    for i in range(len(spellings)):
        assert_true(_mac(spellings[i]) == one, spellings[i])
    assert_equal(String(one), "0c:c4:7a:1f:ab:02")
    var octets = one.octets()
    var want: List[UInt8] = [0x0C, 0xC4, 0x7A, 0x1F, 0xAB, 0x02]
    assert_equal(len(octets), 6)
    for i in range(6):
        assert_equal(octets[i], want[i])
    var bad = List[String]()
    bad.append("")
    bad.append("0c:c4:7a:1f:ab")
    bad.append("0c:c4:7a:1f:ab:02:03")
    bad.append("0c:c4:7a-1f:ab:02")
    bad.append("0c:c4:7a:1f:ab:0g")
    bad.append("0c.c4.7a.1f.ab.02")
    bad.append("0cc:4:7a:1f:ab:02")
    bad.append("0c:c47:a1:fab:02:")
    bad.append("0cc47a1fab0")
    bad.append("0cc47a1fab0233")
    bad.append("0cc47a1fab+2")
    bad.append("0cc47a1fabé")
    bad.append("0c:c4:7a:1f:ab:é")
    for i in range(len(bad)):
        var refused = _mac_refusal(bad[i])
        assert_equal(refused.what, "MAC address", bad[i])
        assert_equal(refused.value, bad[i], bad[i])
        assert_equal(refused.grammar, MacAddress.GRAMMAR, bad[i])
    assert_equal(
        String(_mac_refusal("0c:c4:7a:1f:ab")),
        'MAC address "0c:c4:7a:1f:ab" does not match its grammar '
        "(six pairs of hex digits separated all by : or all by -, or twelve "
        "hex digits)",
    )


# Proves only a universally administered unicast address is the maker's.
# Catches a made-up address (locally administered: a bridge, a veth, a virtual
# machine's) or a multicast address treated as the maker's, which would bind
# every host that happens to share it, and the all-zero address treated as one.
def test_only_a_universally_administered_unicast_mac_is_the_makers() raises:
    assert_true(_mac("0c:c4:7a:00:00:01").is_universal_unicast())
    assert_false(_mac("02:42:ac:11:00:02").is_universal_unicast())
    assert_false(_mac("01:00:5e:00:00:fb").is_universal_unicast())
    assert_false(_mac("03:00:00:00:00:01").is_universal_unicast())
    assert_false(_mac("00:00:00:00:00:00").is_universal_unicast())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
