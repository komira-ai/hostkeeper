# =============================================================================
# test_targets_refused.mojo -- the targets file that breaks a rule (targets.mojo and address.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/targets_tests.rs): a_targets_file_that_breaks_a_rule_is_refused_naming_the_flag, split
# in three (the addresses taken, the addresses refused, the other rules) so that each names the behaviour it proves.
#
# Differences from the Rust: the text of a refusal of the TOML is the Mojo one (toml_shape.mojo), pinned below.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.address import is_dns_name, is_number
from hostkeeper_console.targets import Targets


def _repeat(c: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += c
    return out^


def _entry(mac: String, address: String) -> String:
    return String('[[target]]\nmac = "', mac, '"\naddress = "', address, '"\n')


def _refused(text: String) -> String:
    try:
        _ = Targets.parse(text)
    except e:
        return String(e)
    return String("<accepted>")


def _accepted(address: String) -> Bool:
    try:
        _ = Targets.parse(_entry("0c:c4:7a:00:00:02", address))
    except:
        return False
    return True


# Proves: a label of 63 bytes, a name of 253 bytes and names with digits that are not numbers (`1234.example`, `a.0xg`) are taken.
# Catches: a limit that is off by one on the side that refuses, and a name refused for having digits.
def test_the_names_a_resolver_reads_as_names_are_taken() raises:
    var label63 = _repeat("a", 63)
    var name253 = String(label63, ".", label63, ".", label63, ".", _repeat("b", 61))
    assert_equal(len(name253.as_bytes()), 253)
    assert_true(_accepted(label63))
    assert_true(_accepted(name253))
    var names = List[String]()
    names.append("0x7g.example")
    names.append("1234.example")
    names.append("bmc-01")
    names.append("a.0xg")
    for i in range(len(names)):
        assert_true(_accepted(names[i]), names[i])


# Proves: a MAC that does not parse is refused by exact text naming the entry and the MAC as written.
# Catches: a MAC with a missing octet read as a shorter address.
def test_a_mac_that_does_not_parse_is_refused() raises:
    assert_equal(
        _refused(_entry("0c:c4:7a:00:00", "192.0.2.1")),
        '--console-targets-file: target 1: "0c:c4:7a:00:00" is not a MAC address',
    )


# Proves: an address with a port, a URL, a label that starts or ends with `-`, an empty label, a label of 64 bytes, a name over
# 253 bytes, a name whose last label is a number (`1234`, `0300.0.2.1`, `bmc.0x7f`) is refused as target 2 by exact text.
# Catches: a power command dialled at an address the operator did not mean (a numeric name a resolver reads as another IPv4
# address, a port taken as part of a name).
def test_an_address_that_is_no_address_is_refused_naming_its_entry() raises:
    var label63 = _repeat("a", 63)
    var name253 = String(label63, ".", label63, ".", label63, ".", _repeat("b", 61))
    var addresses = List[String]()
    addresses.append("192.0.2.1:623")
    addresses.append("https://bmc.example")
    addresses.append("-bmc.example")
    addresses.append("bmc-.example")
    addresses.append("bmc..example")
    addresses.append("")
    addresses.append(String(label63, "a"))
    addresses.append(String(name253, "c"))
    addresses.append("bmc_01")
    addresses.append("1234")
    addresses.append("192.0.513")
    addresses.append("0300.0.2.1")
    addresses.append("bmc.0x7f")
    addresses.append("bmc.0X1F")
    addresses.append("0x")
    addresses.append("bmc.")
    addresses.append(".bmc")
    for i in range(len(addresses)):
        assert_equal(
            _refused(String(_entry("0c:c4:7a:00:00:01", "192.0.2.1"), _entry("0c:c4:7a:00:00:02", addresses[i]))),
            String(
                "--console-targets-file: target 2: ",
                '"' + addresses[i] + '"',
                " is not an IP address or a DNS name",
            ),
        )


# Proves: a MAC named twice in two spellings, and an address named twice (by case, and an IPv4 address with the same written as
# IPv6), are refused by exact text, with the MAC and the address in their one spelling.
# Catches: two BMCs at one address, and a MAC listed twice so that the second silently wins.
def test_a_mac_or_an_address_named_twice_is_refused() raises:
    assert_equal(
        _refused(String(_entry("0c:c4:7a:00:00:02", "192.0.2.1"), _entry("0CC47A000002", "192.0.2.2"))),
        "--console-targets-file: the MAC 0c:c4:7a:00:00:02 is named twice",
    )
    assert_equal(
        _refused(String(_entry("0c:c4:7a:00:00:02", "BMC.example"), _entry("0c:c4:7a:00:00:03", "bmc.example"))),
        "--console-targets-file: the address bmc.example is named twice",
    )
    assert_equal(
        _refused(String(_entry("0c:c4:7a:00:00:02", "192.0.2.5"), _entry("0c:c4:7a:00:00:03", "::ffff:192.0.2.5"))),
        "--console-targets-file: the address 192.0.2.5 is named twice",
    )


# Proves: an unknown key, a missing key, a table array of another name, a value of another type and text that is not TOML are
# refused by text that names the flag, is one line and quotes none of the file.
# Catches: a typo that drops a target without a word.
def test_a_file_that_is_not_the_shape_is_refused_naming_the_flag() raises:
    assert_equal(
        _refused(String('[[target]]\nmac = "0c:c4:7a:00:00:02"\naddress = "192.0.2.1"\nport = 623\n')),
        "--console-targets-file: unknown field `port`, expected `mac` or `address`",
    )
    assert_equal(
        _refused(String('[[target]]\nmac = "0c:c4:7a:00:00:02"\n')), "--console-targets-file: missing field `address`"
    )
    assert_equal(_refused(String('[[target]]\naddress = "192.0.2.1"\n')), "--console-targets-file: missing field `mac`")
    assert_equal(
        _refused(String('[[targets]]\nmac = "0c:c4:7a:00:00:02"\naddress = "192.0.2.1"\n')),
        "--console-targets-file: unknown field `targets`, expected `target`",
    )
    assert_equal(
        _refused(String('[[target]]\nmac = 5\naddress = "192.0.2.1"\n')),
        "--console-targets-file: invalid type: integer `5`, expected a string",
    )
    var texts = List[String]()
    texts.append('[[target]]\nmac = "0c:c4:7a:00:00:02"\naddress = "192.0.2.1"\nport = 623\n')
    texts.append('[[target]]\nmac = "0c:c4:7a:00:00:02"\n')
    texts.append("not toml")
    texts.append('target = [["x"]]\n')
    for i in range(len(texts)):
        var text = _refused(texts[i])
        assert_true(text.startswith("--console-targets-file: "), text)
        assert_false("\n" in text, text)


# Proves: a label is a number as a resolver reads one when it is digits alone or `0x` and hex digits (the bare `0x` too), and
# not when a letter breaks either form; a name is refused when empty or too long.
# Catches: a name that ends in a number a resolver would read as an IPv4 address part.
def test_the_rules_of_a_number_and_of_a_name() raises:
    assert_true(is_number("1234"))
    assert_true(is_number("0300"))
    assert_true(is_number("0x"))
    assert_true(is_number("0X1f"))
    assert_true(is_number(""))
    assert_false(is_number("0xg"))
    assert_false(is_number("12a"))
    assert_false(is_number("x1"))
    assert_false(is_dns_name(""))
    assert_true(is_dns_name("a"))
    assert_false(is_dns_name("a.1"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
