# =============================================================================
# test_ioreg_ids.mojo -- the identifiers of a Mac as `ioreg -rd1 -c IOPlatformExpertDevice` reports them.
# =============================================================================
#
# The port of `parse_ioreg` and its helper `value_of` of crates/hostkeeper-enroll/src/claims.rs (lines 62 to 120), which the
# collector `macos` reads the hardware serial through; the Mojo `hostkeeper_enroll` is step H18's, and this module is the one the
# collector needs. The cases are those of the Rust tests of claims.rs that are about the text of `ioreg`: the fixture of a Mac, a
# key missing, empty, malformed, repeated, and a serial or a UUID of the wrong shape. File read, staged by the BUCK `test_data` of
# this file: `fixtures/maintenance/mac/ioreg.txt`.
#
# Tests:
#   test_the_serial_and_the_platform_uuid_of_a_mac_are_read  -- the fixture gives its serial and UUID. Catches a key taken from
#       another line.
#   test_each_fault_of_the_text_is_named  -- no key, an empty value, a value without quotes or without a closing quote or with
#       text after it, a key twice; each with the exact reason naming the key. Catches a fault read as a value.
#   test_a_serial_or_uuid_of_the_wrong_shape_is_malformed  -- an empty, over-long or non-alphanumeric serial and a UUID of the wrong
#       length, wrong place of the dashes or non-hex digits are `malformed`; the longest serial (64) and a UUID of capitals are
#       read. Catches a bound off by one.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_install._text import ascii_lower

from hostkeeper_daemon_maintenance.ioreg_ids import parse_ioreg
from hostkeeper_daemon_maintenance.testing_look import repeat
from hostkeeper_daemon_maintenance.testing_mac import fixture_text

comptime _UUID = "4C1D2B3A-5E6F-4A7B-8C9D-0E1F2A3B4C5D"


def _text(serial_line: String, uuid_line: String) -> String:
    return "+-o J180dAP\n    {\n" + serial_line + "\n" + uuid_line + "\n    }\n"


def _serial(value: String) -> String:
    return "      \"IOPlatformSerialNumber\" = \"" + value + "\""


def _uuid(value: String) -> String:
    return "      \"IOPlatformUUID\" = \"" + value + "\""


def _failure(text: String) raises -> String:
    try:
        _ = parse_ioreg(text)
    except e:
        return e.copy()
    raise Error("the text was read, a failure was expected")


# Proves the fixture of a Mac gives its serial and its platform UUID. Catches a key taken from another line.
def test_the_serial_and_the_platform_uuid_of_a_mac_are_read() raises:
    var ids = parse_ioreg(fixture_text("mac/ioreg.txt"))
    assert_equal(ids.serial, "H7K2XQ9WLM")
    assert_equal(ids.platform_uuid, "4C1D2B3A-5E6F-4A7B-8C9D-0E1F2A3B4C5D")


# Proves each fault of the text is named with its key: no line, an empty value, a value with no opening quote, no closing quote or
# text after it, and a key on two lines. Catches a fault read as a value.
def test_each_fault_of_the_text_is_named() raises:
    assert_equal(_failure(""), "ioreg output has no IOPlatformSerialNumber")
    assert_equal(_failure(_text(_serial("H7K2XQ9WLM"), "")), "ioreg output has no IOPlatformUUID")
    assert_equal(_failure(_text(_serial(""), _uuid(_UUID))), "ioreg output has an empty IOPlatformSerialNumber")
    assert_equal(_failure(_text(_serial("  "), _uuid(_UUID))), "ioreg output has an empty IOPlatformSerialNumber")
    assert_equal(
        _failure(_text("      \"IOPlatformSerialNumber\" = H7K2", _uuid(_UUID))),
        "ioreg output has a malformed IOPlatformSerialNumber",
    )
    assert_equal(
        _failure(_text("      \"IOPlatformSerialNumber\" = \"H7K2", _uuid(_UUID))),
        "ioreg output has a malformed IOPlatformSerialNumber",
    )
    assert_equal(
        _failure(_text(_serial("H7K2") + " extra", _uuid(_UUID))),
        "ioreg output has a malformed IOPlatformSerialNumber",
    )
    assert_equal(
        _failure(_text(_serial("H7K2"), _uuid(_UUID)) + _serial("H7K3") + "\n"),
        "ioreg output has more than one IOPlatformSerialNumber",
    )


# Proves a serial or a UUID of the wrong shape is malformed, and the longest serial and a UUID in capitals are read. Catches a
# bound off by one, or a UUID with its dashes in the wrong place.
def test_a_serial_or_uuid_of_the_wrong_shape_is_malformed() raises:
    var serial_bad = "ioreg output has a malformed IOPlatformSerialNumber"
    assert_equal(_failure(_text(_serial(repeat("A", 65)), _uuid(_UUID))), serial_bad)
    assert_equal(_failure(_text(_serial("AB-12"), _uuid(_UUID))), serial_bad)
    assert_equal(parse_ioreg(_text(_serial(repeat("A", 64)), _uuid(_UUID))).serial, repeat("A", 64))
    var uuid_bad = "ioreg output has a malformed IOPlatformUUID"
    assert_equal(_failure(_text(_serial("H7K2"), _uuid("4C1D2B3A-5E6F-4A7B-8C9D-0E1F2A3B4C5"))), uuid_bad)
    assert_equal(_failure(_text(_serial("H7K2"), _uuid("4C1D2B3A5-E6F-4A7B-8C9D-0E1F2A3B4C5D"))), uuid_bad)
    assert_equal(_failure(_text(_serial("H7K2"), _uuid("4C1D2B3A-5E6F-4A7B-8C9D-0E1F2A3B4C5G"))), uuid_bad)
    assert_equal(parse_ioreg(_text(_serial("H7K2"), _uuid(_UUID.lower()))).platform_uuid, _UUID.lower())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
