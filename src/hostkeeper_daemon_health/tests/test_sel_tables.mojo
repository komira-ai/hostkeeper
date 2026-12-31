# =============================================================================
# test_sel_tables.mojo -- the SEL's tables of IPMI 2.0 (sensor types, sensor-specific offsets, threshold offsets, generic
# discrete states), read through their lookups.
# =============================================================================
#
# New in the Mojo port: the Rust keeps its tables as constant slices and tests them through the entries that use them (the
# kinds fixture). The Mojo keeps them as text, one row a line, so these tests read every row through its lookup, and the
# rows' fields at their ends.
# Not ported: none (the Rust has no test of the tables apart from the decoder's).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareComponent, HardwareSeverity

from hostkeeper_daemon_health.sel_tables import (
    THRESHOLD_COUNT,
    Kind,
    Level,
    generic,
    hex_pad,
    sensor_offset,
    sensor_type,
    threshold,
)


# Proves the table names 44 sensor types, each by its code, with its name and part, and none outside it. Catches a type dropped
# from the table, a part wrong, or a code the table does not have named.
def test_the_table_names_forty_four_sensor_types() raises:
    var found = 0
    for code in range(256):
        if sensor_type(UInt8(code)):
            found += 1
    assert_equal(found, 44)
    var memory = sensor_type(0x0C)
    assert_true(Bool(memory))
    assert_equal(memory.value().name, "Memory")
    assert_equal(memory.value().component.value, HardwareComponent.HARDWARE_COMPONENT_MEMORY)
    assert_equal(Int(memory.value().code), 0x0C)
    assert_equal(sensor_type(0x04).value().name, "Fan")
    assert_equal(sensor_type(0x04).value().component.value, HardwareComponent.HARDWARE_COMPONENT_THERMAL)
    assert_equal(sensor_type(0x08).value().component.value, HardwareComponent.HARDWARE_COMPONENT_POWER)
    assert_equal(sensor_type(0x07).value().component.value, HardwareComponent.HARDWARE_COMPONENT_CPU)
    assert_equal(sensor_type(0x0D).value().component.value, HardwareComponent.HARDWARE_COMPONENT_DISK)
    assert_equal(sensor_type(0x05).value().component.value, HardwareComponent.HARDWARE_COMPONENT_BOARD)
    assert_false(Bool(sensor_type(0x00)))
    assert_false(Bool(sensor_type(0xC5)))


# Proves the table has 96 sensor-specific offsets, each with its text, phrase, code, severity and kind, the first and last of the
# memory's among them. Catches an offset dropped, or a row whose severity, kind or code is read from the wrong column.
def test_the_table_has_ninety_six_sensor_specific_offsets() raises:
    var found = 0
    for code in range(256):
        for offset in range(16):
            if sensor_offset(UInt8(code), UInt8(offset)):
                found += 1
    assert_equal(found, 96)
    var corrected = sensor_offset(0x0C, 0).value().copy()
    assert_equal(corrected.text, "Correctable ECC")
    assert_equal(corrected.phrase, "corrected ECC errors")
    assert_equal(corrected.code, "memory_corrected")
    assert_equal(corrected.severity.value, HardwareSeverity.HARDWARE_SEVERITY_INFO)
    assert_true(corrected.kind == Kind.CORRECTED)
    assert_equal(corrected.offset, 0)
    var uncorrectable = sensor_offset(0x0C, 1).value().copy()
    assert_equal(uncorrectable.text, "Uncorrectable ECC")
    assert_equal(uncorrectable.code, "memory_uncorrectable")
    assert_equal(uncorrectable.severity.value, HardwareSeverity.HARDWARE_SEVERITY_CRITICAL)
    assert_true(uncorrectable.kind == Kind.EVENT)
    var disabled = sensor_offset(0x0C, 4).value().copy()
    assert_true(disabled.kind == Kind.CONDITION)
    assert_false(Bool(sensor_offset(0x0C, 15)))
    assert_false(Bool(sensor_offset(0xC5, 3)))
    var warning = False
    for code in range(256):
        for offset in range(16):
            var row = sensor_offset(UInt8(code), UInt8(offset))
            if row and row.value().severity.value == HardwareSeverity.HARDWARE_SEVERITY_WARNING:
                warning = True
    assert_true(warning, "the table has a warning")


# Proves the twelve threshold offsets have their text, side, level and direction, and none outside 0 to 11 is one. Catches a
# threshold read as the other side or direction, or the table index off by one.
def test_the_twelve_threshold_offsets_have_side_level_and_direction() raises:
    assert_equal(THRESHOLD_COUNT, 12)
    var outward = 0
    for offset in range(THRESHOLD_COUNT):
        var row = threshold(offset)
        assert_true(Bool(row), String(offset))
        if row.value().outward:
            outward += 1
    assert_equal(outward, 6)
    var first = threshold(0).value().copy()
    assert_equal(first.text, "Lower Non-critical going low")
    assert_true(first.lower)
    assert_true(first.level == Level.NON_CRITICAL)
    assert_true(first.outward)
    var second = threshold(1).value().copy()
    assert_false(second.outward)
    var critical = threshold(2).value().copy()
    assert_equal(critical.text, "Lower Critical going low")
    assert_true(critical.level == Level.CRITICAL)
    var upper = threshold(9).value().copy()
    assert_false(upper.lower)
    assert_true(upper.level == Level.CRITICAL)
    assert_true(threshold(4).value().level == Level.NON_RECOVERABLE)
    assert_false(Bool(threshold(-1)))
    assert_false(Bool(threshold(12)))
    assert_equal(String(Level.NON_CRITICAL), "NonCritical")
    assert_equal(String(Level.CRITICAL), "Critical")
    assert_equal(String(Level.NON_RECOVERABLE), "NonRecoverable")
    assert_equal(String(Kind.EVENT), "Event")
    assert_equal(String(Kind.CONDITION), "Condition")
    assert_equal(String(Kind.CORRECTED), "Corrected")
    assert_true(Level.CRITICAL != Level.NON_CRITICAL)
    assert_true(Kind.EVENT != Kind.CONDITION)


# Proves the generic discrete event types 2 to 12 name their states by offset, and an offset past a row, an event type of no row and
# an event type of the threshold (1) or the sensor-specific (0x6f) kind name none. Catches a state read from the wrong offset.
def test_the_generic_discrete_states_are_named_by_offset() raises:
    var rows = 0
    var states = 0
    for event_type in range(256):
        var any = False
        for offset in range(16):
            var name = generic(UInt8(event_type), UInt8(offset))
            if name:
                any = True
                states += 1
        if any:
            rows += 1
    assert_equal(rows, 11)
    assert_true(states > 11)
    assert_equal(generic(0x02, 0).value(), "Transition to Idle")
    assert_equal(generic(0x02, 2).value(), "Transition to Busy")
    assert_false(Bool(generic(0x02, 3)))
    assert_equal(generic(0x0B, 1).value(), "Redundancy Lost")
    assert_equal(generic(0x07, 8).value(), "Informational")
    assert_false(Bool(generic(0x01, 0)))
    assert_false(Bool(generic(0x6F, 0)))
    assert_false(Bool(generic(0x0D, 0)))


# Proves a number is written as lower-case hex padded with zeros to the width, and never cut. Catches a hex digit in upper case, a
# number not padded, or one wider than its width cut.
def test_hex_is_padded_and_lower_case() raises:
    assert_equal(hex_pad(0, 2), "00")
    assert_equal(hex_pad(0xAB, 2), "ab")
    assert_equal(hex_pad(0x1A4, 4), "01a4")
    assert_equal(hex_pad(0x1234, 2), "1234")
    assert_equal(hex_pad(0xDEADBEEF, 8), "deadbeef")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
