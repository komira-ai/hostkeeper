# =============================================================================
# test_sdr.mojo -- the sensor names the BMC's sensor data records give: the fixture `fixtures/sdr/names.sdr` (a full, a compact
# and an event-only sensor record, a locator that names none, a name in Unicode), and records cut short or naming nothing, each
# passed over.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/sdr_tests.rs, whole (4 tests): full_compact_and_event_only_records_name_their_sensors,
# a_name_is_found_by_owner_and_number_the_unit_first, records_cut_short_or_with_no_name_are_passed_over and
# sdr_info_is_read_from_its_fourteen_bytes.
# Not ported: none.
#
# Where the Mojo differs from the Rust: the fixture is read from `fixtures/sdr/names.sdr` at run time, not included; a name is
# an `Optional[String]` (the Rust's `Option<&str>`); the records are slices copied by `_head`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_health.sdr import SdrInfo, SensorNames, parse_info
from hostkeeper_daemon_health.testing_ipmi_bmc import NAMES_SDR_FILE, read_fixture


def _head(bytes: List[UInt8], n: Int) -> List[UInt8]:
    """The first `n` bytes of `bytes`."""
    var out = List[UInt8]()
    for i in range(n):
        out.append(bytes[i])
    return out^


def _put(mut bytes: List[UInt8], at: Int, text: String):
    """Writes the bytes of `text` into `bytes` from `at`."""
    var raw = text.as_bytes()
    for i in range(len(raw)):
        bytes[at + i] = raw[i]


def _assert_name(names: SensorNames, owner: UInt8, lun: UInt8, number: UInt8, want: String) raises:
    var got = names.name(owner, lun, number)
    assert_true(Bool(got), want)
    assert_equal(got.value(), want)


def _assert_unnamed(names: SensorNames, owner: UInt8, lun: UInt8, number: UInt8) raises:
    assert_false(Bool(names.name(owner, lun, number)))


def _le32(value: UInt32) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(4):
        out.append(UInt8((value >> UInt32(8 * i)) & 0xFF))
    return out^


# Proves a sensor record of one of the three types that name a sensor gives its sensor's name from the right offset, and a record
# of another type or a name in another encoding gives none: the fixture names five sensors by owner, unit and number, and passes
# over the locator and the Unicode name. Catches a sensor record of one of the three types not read, a name read from the wrong
# offset, or a record of another type or a name in another encoding read as a name.
def test_full_compact_and_event_only_records_name_their_sensors() raises:
    var records = read_fixture(NAMES_SDR_FILE)
    assert_equal(len(records), 7)
    var names = SensorNames()
    var named = List[Bool]()
    for i in range(len(records)):
        named.append(names.add(records[i]))
    var expected: List[Bool] = [True, True, True, True, True, False, False]
    for i in range(7):
        assert_equal(named[i], expected[i], String(i))
    _assert_name(names, 0x20, 0, 0x30, "CPU1 Temp")
    _assert_name(names, 0x20, 0, 0x53, "DIMM_D1")
    _assert_name(names, 0x20, 0, 0x31, "CPU1 Status")
    _assert_name(names, 0x20, 0, 0x41, "FAN3")
    _assert_name(names, 0x20, 0, 0x62, "PSU2 Status")
    _assert_unnamed(names, 0x20, 0, 0x54)  # a name in Unicode is not read
    _assert_unnamed(names, 0x20, 0, 0x99)
    assert_equal(names.count(), 5)


# Proves the owner and the number must match to find a name, the unit is matched first, and any unit serves when none matches.
# Catches a sensor of one owner named by another's record, or a SEL entry whose logical unit differs from its record's left
# unnamed.
def test_a_name_is_found_by_owner_and_number_the_unit_first() raises:
    var names = SensorNames()
    var compact = read_fixture(NAMES_SDR_FILE)[1].copy()
    assert_true(names.add(compact))
    var other_unit = compact.copy()
    other_unit[6] = 0x02
    _put(other_unit, 32, "DIMM_X9")
    assert_true(names.add(other_unit))
    _assert_name(names, 0x20, 0, 0x53, "DIMM_D1")
    _assert_name(names, 0x20, 2, 0x53, "DIMM_X9")
    _assert_name(names, 0x20, 1, 0x53, "DIMM_D1")  # no name on unit 1: the first
    _assert_unnamed(names, 0x2C, 0, 0x53)  # another owner's sensor


# Proves a record shorter than its type, than its name's type/length byte or than the length that byte says is passed over, so
# are a name of spaces and a name that is empty, and a name ends at its first NUL; a name added twice is kept once. Catches a record
# cut short read past its end, or a name of spaces or NULs kept.
def test_records_cut_short_or_with_no_name_are_passed_over() raises:
    var compact = read_fixture(NAMES_SDR_FILE)[1].copy()
    var names = SensorNames()
    assert_false(names.add(_head(compact, 3)), "no record type")
    assert_false(names.add(_head(compact, 31)), "no type/length byte")
    assert_false(names.add(_head(compact, 35)), "a name shorter than its length")
    var blank = compact.copy()
    _put(blank, 32, "   ")
    blank[35] = 0
    _put(blank, 36, "abc")
    assert_false(names.add(blank), "a name of spaces, then a NUL")
    var nul = compact.copy()
    nul[35] = 0
    assert_true(names.add(nul))
    _assert_name(names, 0x20, 0, 0x53, "DIM")
    var one = SensorNames()
    assert_true(one.add(nul))
    assert_true(names == one)
    assert_true(names.add(nul), "the same sensor again")
    assert_equal(names.count(), 1)
    assert_true(SensorNames() == SensorNames())
    assert_false(names == SensorNames())
    assert_true(names != SensorNames())


# Proves a name is trimmed of white space as Rust's `str::trim` does, the Latin-1 no-break space and next-line characters
# included, and that a Latin-1 name above 0x7F is the character of that code point. Catches a name kept with its padding, or a
# Latin-1 byte written into the name as itself, which is not UTF-8.
def test_a_latin_1_name_is_trimmed_and_read_as_characters() raises:
    var compact = read_fixture(NAMES_SDR_FILE)[1].copy()
    var names = SensorNames()
    _put(compact, 32, "DIMM_D1")
    compact[32] = 0xA0  # a no-break space
    compact[33] = 0xE9  # e with an acute accent
    compact[38] = 0x85  # a next-line character
    assert_true(names.add(compact))
    var got = names.name(0x20, 0, 0x53)
    assert_true(Bool(got))
    assert_equal(got.value(), String("éMM_D"))


# Proves the SDR's last addition and erase are read from their bytes and a state shorter than 14 bytes is refused. Catches the
# SDR's last addition or erase read from the wrong bytes, or a short answer read.
def test_sdr_info_is_read_from_its_fourteen_bytes() raises:
    var data: List[UInt8] = [0x51, 0x07, 0x00, 0xFF, 0xFF]
    data.extend(_le32(1_794_000_000))
    data.extend(_le32(1_793_000_000))
    data.append(0x00)
    var info = parse_info(data)
    assert_true(Bool(info))
    assert_true(info.value() == SdrInfo(1_794_000_000, 1_793_000_000))
    assert_equal(String(info.value()), "SdrInfo { added: 1794000000, erased: 1793000000 }")
    assert_true(info.value() != SdrInfo(1, 1_793_000_000))
    assert_false(Bool(parse_info(_head(data, 13))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
