# =============================================================================
# test_sel.mojo -- the SEL's pure parts at their boundaries: the answers of `Get SEL Info` and `Get SEL Entry` cut short, the
# three kinds of SEL time and the boundary between them, the calendar of the raw line across a leap day, a year's end and a
# century that is not leap, an entry's bytes read field by field, and a fan's threshold entries of every offset and direction,
# none of them `critical`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/sel_tests.rs, whole (9 tests): sel_info_is_read_from_its_fourteen_bytes,
# the_next_id_is_the_first_two_bytes, a_sel_time_is_a_date_pre_init_or_unspecified, the_raw_line_dates_are_utc_calendar_dates,
# an_entry_is_read_field_by_field, a_condition_is_keyed_by_generator_unit_sensor_type_and_offset,
# a_fan_below_its_lower_critical_threshold_is_a_warning_not_critical,
# a_fan_below_its_lower_non_recoverable_threshold_is_a_warning_not_critical and
# no_fan_threshold_entry_of_any_level_or_direction_is_critical.
# Not ported: none.
#
# New in the Mojo port: the Debug texts of the values (`SelInfo`, `NextRecord`, `SelTime`, `SelRecord`) and the inequality of
# each, which the Rust derives and the Mojo writes by hand.
#
# Where the Mojo differs from the Rust: the `judged` tuple is a text of the five fields; an entry is a `List[UInt8]`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareComponent, HardwareSeverity

from hostkeeper_daemon_health.sdr import SensorNames
from hostkeeper_daemon_health.sel import (
    LAST_RECORD,
    PRE_INIT_MAX,
    SEL_RECORD_LEN,
    Decoded,
    NextRecord,
    SelInfo,
    SelRecord,
    SelTime,
    decode,
    parse_info,
    split_next,
)
from hostkeeper_daemon_health.sel_tables import Kind
from hostkeeper_daemon_health.testing_ipmi import bytes_of


def _le32(value: UInt32) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(4):
        out.append(UInt8((value >> UInt32(8 * i)) & 0xFF))
    return out^


def _head(bytes: List[UInt8], n: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(n):
        out.append(bytes[i])
    return out^


# Proves the SEL's count, last addition and last erase are read from their bytes and an answer of 13 bytes is refused. Catches the
# SEL's count, last addition or last erase read from the wrong bytes, or a short answer read as a SEL.
def test_sel_info_is_read_from_its_fourteen_bytes() raises:
    var data = bytes_of(0x51, 0x34, 0x12, 0xFF, 0xFF)
    data.extend(_le32(1_795_662_012))
    data.extend(_le32(1_790_000_000))
    data.append(0x02)
    var info = parse_info(data)
    assert_true(Bool(info))
    assert_true(info.value() == SelInfo(0x1234, 1_795_662_012, 1_790_000_000))
    assert_true(info.value() != SelInfo(0x1235, 1_795_662_012, 1_790_000_000))
    assert_false(Bool(parse_info(_head(data, 13))))
    assert_equal(String(info.value()), "SelInfo { entries: 4660, added: 1795662012, erased: 1790000000 }")


# Proves the next record id is the first two bytes, little-endian, and the record is what follows; an answer shorter than the id
# is refused. Catches the next record id read big-endian, or an answer shorter than it taken as one.
def test_the_next_id_is_the_first_two_bytes() raises:
    var split = split_next(bytes_of(0xA5, 0x01, 7, 8))
    assert_true(Bool(split))
    assert_true(split.value() == NextRecord(0x01A5, bytes_of(7, 8)))
    assert_true(split.value() != NextRecord(0x01A5, bytes_of(7)))
    assert_true(split.value() != NextRecord(0x01A4, bytes_of(7, 8)))
    var last = split_next(bytes_of(0xFF, 0xFF))
    assert_true(Bool(last))
    assert_true(last.value() == NextRecord(LAST_RECORD, List[UInt8]()))
    assert_false(Bool(split_next(bytes_of(0xA5))))
    assert_equal(String(last.value()), "NextRecord { next: 65535, record: 0 bytes }")


# Proves a time at the pre-init bound is pre-init, one past it a date, the unspecified time is none, and neither of the last two
# has a Unix second but a date. Catches a time at the pre-init bound read as a date, one past it as pre-init, or the unspecified
# time read as a date.
def test_a_sel_time_is_a_date_pre_init_or_unspecified() raises:
    assert_true(SelTime.of(PRE_INIT_MAX) == SelTime(SelTime.PRE_INIT, PRE_INIT_MAX))
    assert_true(SelTime.of(PRE_INIT_MAX + 1) == SelTime(SelTime.AT, PRE_INIT_MAX + 1))
    assert_true(SelTime.of(UInt32.max) == SelTime(SelTime.UNSPECIFIED))
    assert_true(SelTime.of(0) == SelTime(SelTime.PRE_INIT, 0))
    assert_true(SelTime.of(0) != SelTime(SelTime.UNSPECIFIED))
    assert_equal(SelTime(SelTime.AT, 1_795_662_012).unix(), UInt64(1_795_662_012))
    assert_equal(SelTime(SelTime.PRE_INIT, 4660).unix(), UInt64(0))
    assert_equal(SelTime(SelTime.UNSPECIFIED).unix(), UInt64(0))
    assert_equal(String(SelTime(SelTime.AT, 7)), "At(7)")
    assert_equal(String(SelTime(SelTime.PRE_INIT, 7)), "PreInit(7)")
    assert_equal(String(SelTime(SelTime.UNSPECIFIED)), "Unspecified")


# Proves the raw line's calendar is right at a leap day, at a year's end and in a century year that is not leap, and a pre-init
# and an unspecified time are laid out as `ipmitool` lays them out. Catches the raw line's calendar off by a day at a leap day, at
# a year's end, or in a century year that is not leap.
def test_the_raw_line_dates_are_utc_calendar_dates() raises:
    assert_equal(SelTime(SelTime.AT, 1_835_395_200).columns(), "02/29/2028 | 00:00:00")
    assert_equal(SelTime(SelTime.AT, 1_798_761_599).columns(), "12/31/2026 | 23:59:59")
    assert_equal(SelTime(SelTime.AT, 1_798_761_600).columns(), "01/01/2027 | 00:00:00")
    assert_equal(SelTime(SelTime.AT, 4_107_587_696).columns(), "03/01/2100 | 12:34:56")
    assert_equal(SelTime(SelTime.PRE_INIT, 4660).columns(), "Pre-Init | 0000004660")
    assert_equal(SelTime(SelTime.UNSPECIFIED).columns(), "Unspecified | Unspecified")


def _entry_bytes() -> List[UInt8]:
    return bytes_of(0xA4, 0x01, 0x02, 0xBC, 0xA0, 0x07, 0x6B, 0x41, 0x13, 0x04, 0x0C, 0x53, 0xEF, 0xA1, 0x00, 0x03)


# Proves an entry of 16 bytes is read field by field (the record id, type and time, the generator and its logical unit, not its
# channel, the sensor, the direction bit apart from the event type, the three event data bytes and the offset in the low nibble of
# the first), and an entry of another length is refused. Catches an entry of another length than 16 read, or a field read from the
# wrong byte or bits.
def test_an_entry_is_read_field_by_field() raises:
    var bytes = _entry_bytes()
    var parsed = SelRecord.parse(bytes)
    assert_true(Bool(parsed))
    var record = parsed.value().copy()
    var expected = SelRecord(
        0x01A4,
        0x02,
        SelTime(SelTime.AT, 1_795_662_012),
        0x41,
        0x03,
        0x0C,
        0x53,
        True,
        0x6F,
        bytes_of(0xA1, 0x00, 0x03),
        bytes.copy(),
    )
    assert_true(record == expected)
    assert_equal(String(record), "SelRecord { id: 420, record_type: 2, time: At(1795662012) }")
    assert_equal(Int(record.offset()), 1)
    assert_false(record.is_oem())
    assert_equal(SEL_RECORD_LEN, 16)
    assert_false(Bool(SelRecord.parse(_head(bytes, 15))))
    var long = bytes.copy()
    long.append(0)
    assert_false(Bool(SelRecord.parse(long)))
    var oem = bytes.copy()
    oem[2] = 0xC0
    assert_true(SelRecord.parse(oem).value().is_oem())
    oem[2] = 0xE0
    # An OEM entry with no timestamp has no time, whatever its bytes.
    assert_true(SelRecord.parse(oem).value().time == SelTime(SelTime.UNSPECIFIED))
    # Each field that differs makes the entries differ.
    var other = bytes.copy()
    other[10] = 0x0D
    assert_true(SelRecord.parse(other).value() != record)
    other = bytes.copy()
    other[12] = 0x6F
    assert_true(SelRecord.parse(other).value() != record)
    other = bytes.copy()
    other[13] = 0xA2
    assert_true(SelRecord.parse(other).value() != record)


def _condition(generator: Int, lun: Int, number: Int, event_type: Int, data1: Int) raises -> String:
    var bytes = List[UInt8](length=SEL_RECORD_LEN, fill=UInt8(0))
    bytes[2] = 0x02
    var time = _le32(1_795_662_012)
    for i in range(4):
        bytes[3 + i] = time[i]
    bytes[7] = UInt8(generator)
    bytes[8] = UInt8(lun)
    bytes[10] = 0x08
    bytes[11] = UInt8(number)
    bytes[12] = UInt8(event_type)
    bytes[13] = UInt8(data1)
    return decode(SelRecord.parse(bytes).value(), SensorNames()).condition


# Proves a condition's key tells two logical units, two sensors, two event types and two offsets apart. Catches a key that does not,
# so a deassertion would end another condition.
def test_a_condition_is_keyed_by_generator_unit_sensor_type_and_offset() raises:
    assert_equal(_condition(0x20, 0, 0x62, 0x6F, 0x01), "20.0:62:6f:1")
    assert_equal(_condition(0x20, 0x11, 0x62, 0x6F, 0x01), "20.1:62:6f:1")
    assert_equal(_condition(0x2C, 0, 0x62, 0x6F, 0x01), "2c.0:62:6f:1")
    assert_equal(_condition(0x20, 0, 0x63, 0x6F, 0x01), "20.0:63:6f:1")
    assert_equal(_condition(0x20, 0, 0x62, 0x0B, 0x01), "20.0:62:0b:1")
    assert_equal(_condition(0x20, 0, 0x62, 0x6F, 0xA2), "20.0:62:6f:2")


# The fan threshold entry of `kinds.sel` whose event data 1 is `data1` (its offset in the low nibble), asserted or, with
# `deassertion`, deasserted: FAN3 (sensor 0x41) of the BMC, decoded with no SDR names.
def _fan_entry(data1: Int, deassertion: Bool) raises -> Decoded:
    var bytes = bytes_of(0x16, 0x00, 0x02, 0xA6, 0xB1, 0x06, 0x6B, 0x20, 0x00, 0x04, 0x04, 0x41, 0x01, data1, 0xFF, 0xFF)
    if deassertion:
        bytes[12] |= 0x80
    return decode(SelRecord.parse(bytes).value(), SensorNames())


# The part, severity, kind, code and message of `decoded`, as one text.
def _judged(decoded: Decoded) -> String:
    return (
        String(decoded.component.value)
        + "/"
        + String(decoded.severity.value)
        + "/"
        + String(decoded.kind)
        + "/"
        + decoded.code
        + "/"
        + decoded.message
    )


def _judged_of(component: Int, severity: Int, kind: Kind, code: String, message: String) -> String:
    return String(component) + "/" + String(severity) + "/" + String(kind) + "/" + code + "/" + message


# Proves a fan below its lower critical threshold (`kinds.sel`'s entry 0x0016, IPMI 2.0 table 42-2 offset 0x02, event data 1
# `0x52`) is a `thermal` `warning` condition `fan_threshold`, told by its message which threshold it passed. Catches a fan that
# idles at its board's factory lower limit read as a failed fan, a `critical` record that cordons a healthy host for repair.
def test_a_fan_below_its_lower_critical_threshold_is_a_warning_not_critical() raises:
    assert_equal(
        _judged(_fan_entry(0x52, False)),
        _judged_of(
            HardwareComponent.HARDWARE_COMPONENT_THERMAL,
            HardwareSeverity.HARDWARE_SEVERITY_WARNING,
            Kind.CONDITION,
            "fan_threshold",
            "Fan below its lower critical threshold on Fan #0x41",
        ),
    )


# Proves a fan below its lower non-recoverable threshold (`kinds.sel`'s entry 0x0029, offset 0x04) is a `thermal` `warning`
# condition `fan_threshold` too. Catches the deepest lower fan threshold still read as a failed fan, which cordons its host.
def test_a_fan_below_its_lower_non_recoverable_threshold_is_a_warning_not_critical() raises:
    assert_equal(
        _judged(_fan_entry(0x04, False)),
        _judged_of(
            HardwareComponent.HARDWARE_COMPONENT_THERMAL,
            HardwareSeverity.HARDWARE_SEVERITY_WARNING,
            Kind.CONDITION,
            "fan_threshold",
            "Fan below its lower non-recoverable threshold on Fan #0x41",
        ),
    )


# Proves no fan threshold entry is `critical`, of every offset 0x0 to 0xf, asserted and deasserted: each threshold passed outward
# (below a lower one, above an upper one, of any level) is a `warning` `fan_threshold`, each crossed back toward normal an `info`
# `bmc_threshold`, each deassertion `info`, and the four offsets past the table `info`. Catches any level or direction of a fan
# reading that could still raise a `critical` record, the only fan record that would cordon a host.
def test_no_fan_threshold_entry_of_any_level_or_direction_is_critical() raises:
    var outward: List[Int] = [0x0, 0x2, 0x4, 0x7, 0x9, 0xB]
    for offset in range(16):
        var asserted = _fan_entry(offset, False)
        var is_outward = False
        for i in range(len(outward)):
            if outward[i] == offset:
                is_outward = True
        if is_outward:
            assert_equal(asserted.severity.value, HardwareSeverity.HARDWARE_SEVERITY_WARNING, String(offset))
            assert_equal(asserted.code, "fan_threshold")
        else:
            assert_equal(asserted.severity.value, HardwareSeverity.HARDWARE_SEVERITY_INFO, String(offset))
            assert_equal(asserted.code, "bmc_threshold")
        var deasserted = _fan_entry(offset, True)
        assert_equal(deasserted.severity.value, HardwareSeverity.HARDWARE_SEVERITY_INFO, String(offset))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
