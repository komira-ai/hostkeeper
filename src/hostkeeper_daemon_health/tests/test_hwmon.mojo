# =============================================================================
# test_hwmon.mojo -- the hwmon temperatures over a scratch root's `sys/class/hwmon`: a sensor at its critical threshold asserted
# once and deasserted under its hysteresis, the drivers judged and the ones passed over, the values' ranges and a file's length,
# the subjects, and the files that are not what they should be.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/hwmon.rs, in part (12 of its 20 tests):
# a_sensor_at_its_crit_is_asserted_once_and_deasserted_under_its_margin,
# a_coretemp_core_at_its_crit_is_a_warning_asserted_and_deasserted, one_millidegree_under_crit_is_not_asserted,
# the_drivers_hysteresis_ends_the_assertion_when_it_is_under_crit, only_the_named_drivers_with_a_crit_are_judged,
# a_value_out_of_bounds_or_not_a_number_is_unreadable_and_the_rest_judged, the_ends_of_the_ranges_are_readings,
# a_sensor_with_no_label_is_named_by_its_file, chips_of_one_driver_are_named_by_their_device, a_long_subject_is_cut_to_its_bound,
# an_entry_with_no_name_is_passed_over and a_mark_that_does_not_parse_is_empty. The rest are in test_hwmon_states.mojo, except
# the_keeper_holds_the_assertion_and_reports_the_state.
#
# Not ported: the_keeper_holds_the_assertion_and_reports_the_state (the `HealthKeeper` and `poll` come with the heartbeat loop,
# step H18; the source's name and interval it also asserts are asserted by the_source_names_itself_and_its_interval).
#
# Where the Mojo differs from the Rust: a record is compared through `describe` (the generated `HardwareEvent` has no equality);
# the device links are made with `hostkeeper_steps._sys.symlink`. New in the Mojo port, for what the Rust reaches through
# more of the source than its tests name: the_source_names_itself_and_its_interval, a_reading_is_a_whole_number_of_millidegrees,
# a_device_link_with_no_name_falls_back_to_its_directory, degrees_are_truncated_toward_zero and the_mark_keeps_its_sensors_by_subject.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import SourceStatus

from hostkeeper_steps._sys import join, mkdir_p, symlink, write_private

from hostkeeper_daemon_health.hwmon import (
    CODE_THERMAL,
    HWMON_EVERY_SECS,
    MAX_MILLI,
    MIN_MILLI,
    NO_SENSOR,
    SOURCE,
    HwmonMark,
    Listing,
    Sensor,
    Why,
    judge,
    list,
)
from hostkeeper_daemon_health.testing_smart import (
    assert_events,
    assert_no_events,
    assert_nothing_but,
    assert_status,
    asserted,
    deasserted,
    one,
    repeat,
    warning,
)
from hostkeeper_daemon_health.testing_smart_hwmon import (
    NOW,
    Root,
    first_take,
    hwmon_record,
    sensor,
    set_value,
    then_take,
)

comptime OK = SourceStatus.SOURCE_STATUS_OK
comptime UNREADABLE = SourceStatus.SOURCE_STATUS_UNREADABLE


def _subjects(listing: Listing) -> List[String]:
    var out = List[String]()
    for i in range(len(listing.sensors)):
        out.append(listing.sensors[i].subject.copy())
    return out^


def _assert_subjects(listing: Listing, expected: List[String]) raises:
    var got = _subjects(listing)
    assert_equal(len(got), len(expected), String(len(got)) + " sensors")
    for i in range(len(got)):
        assert_equal(got[i], expected[i])


# Proves a sensor at its `crit` is asserted once (a warning, the thermal component, the facts of the files as `raw`), stays quiet
# while it is hot and while it is over its 5 degree margin, and is deasserted (about the assertion) at the margin. Catches an
# assertion made on every read, or one that never ends.
def test_a_sensor_at_its_crit_is_asserted_once_and_deasserted_under_its_margin() raises:
    var root = Root.new("hwmon-hot")
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, "Package id 0", 100_000, 100_000)
    var source = root.source()
    var subject = "coretemp/Package id 0"
    var hot = first_take(source, NOW)
    assert_status(hot.result, OK, "")
    var assertion = "hwmon:" + subject + ":hot:" + String(NOW)
    assert_events(
        hot.result.events,
        one(
            hwmon_record(
                assertion,
                subject,
                asserted(),
                "Sensor coretemp/Package id 0 at 100 C, at or over its critical 100 C",
                "hwmon0 coretemp: temp1_input=100000 temp1_crit=100000 clear_at=95000",
                "",
                NOW,
            )
        ),
    )
    set_value(chip, 1, "input", "101000")
    var still = then_take(source, hot.kept, NOW + 60)
    assert_no_events(still.result)
    set_value(chip, 1, "input", "95001")
    var warm = then_take(source, still.kept, NOW + 120)
    assert_no_events(warm.result)
    set_value(chip, 1, "input", "95000")
    var later = NOW + 180
    var cool = then_take(source, warm.kept, later)
    assert_events(
        cool.result.events,
        one(
            hwmon_record(
                "hwmon:" + subject + ":cool:" + String(later),
                subject,
                deasserted(),
                "Sensor coretemp/Package id 0 back to 95 C, under its critical 100 C",
                "hwmon0 coretemp: temp1_input=95000 temp1_crit=100000 clear_at=95000",
                assertion,
                later,
            )
        ),
    )
    assert_equal(len(HwmonMark.parse(cool.kept).hot), 0)
    _ = root^


# Proves a coretemp core at its `crit` gives an `asserted` `thermal_critical` record of severity `warning`, and its cooling to its
# `crit_hyst` the `deasserted` record about it, a `warning` too: a CPU that throttles itself back under load raises an alert and
# is shown, and is never a critical fault. Catches a core at its critical temperature reported as a critical fault, which
# cordons the host for repair and holds every release from it.
def test_a_coretemp_core_at_its_crit_is_a_warning_asserted_and_deasserted() raises:
    var root = Root.new("hwmon-core-warning")
    var chip = root.chip(1, "coretemp")
    sensor(chip, 19, "Core 17", 100_000, 100_000)
    set_value(chip, 19, "crit_hyst", "90000")
    var source = root.source()
    var hot = first_take(source, NOW)
    assert_equal(len(hot.result.events), 1)
    assert_equal(hot.result.events[0].state.value, asserted().value)
    assert_equal(hot.result.events[0].severity.value, warning().value)
    assert_equal(hot.result.events[0].code, String(CODE_THERMAL))
    assert_equal(hot.result.events[0].subject, "coretemp/Core 17")
    set_value(chip, 19, "input", "90000")
    var cool = then_take(source, hot.kept, NOW + 60)
    assert_equal(len(cool.result.events), 1)
    assert_equal(cool.result.events[0].state.value, deasserted().value)
    assert_equal(cool.result.events[0].severity.value, warning().value)
    assert_equal(cool.result.events[0].about, hot.result.events[0].event_id)
    _ = root^


# Proves a reading one millidegree under `crit` is not asserted. Catches a threshold read as `>=` of the next degree.
def test_one_millidegree_under_crit_is_not_asserted() raises:
    var root = Root.new("hwmon-under")
    var chip = root.chip(0, "k10temp")
    sensor(chip, 1, "Tctl", 99_999, 100_000)
    var source = root.source()
    var got = first_take(source, NOW)
    assert_no_events(got.result)
    assert_status(got.result, OK, "")
    _ = root^


# Proves a driver's `crit_hyst` ends the assertion when it is under `crit`, and one at `crit` is ignored for 5 degrees under it.
# Catches a hysteresis at the threshold that ends an assertion the sensor is still at.
def test_the_drivers_hysteresis_ends_the_assertion_when_it_is_under_crit() raises:
    var root = Root.new("hwmon-hyst")
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, "Core 0", 105_000, 100_000)
    set_value(chip, 1, "crit_hyst", "90000")
    var listing = list(root.path())
    assert_equal(listing.sensors[0].clear_at, 90_000)
    set_value(chip, 1, "crit_hyst", "100000")
    listing = list(root.path())
    assert_equal(listing.sensors[0].clear_at, 95_000, "a hysteresis at crit is not under it")
    var mark = HwmonMark()
    set_value(chip, 1, "crit_hyst", "90000")
    var hot = judge(list(root.path()), mark, NOW)
    assert_equal(len(hot), 1)
    set_value(chip, 1, "input", "92000")
    assert_equal(len(judge(list(root.path()), mark, NOW)), 0)
    set_value(chip, 1, "input", "90000")
    var cool = judge(list(root.path()), mark, NOW)
    assert_equal(cool[0].state.value, deasserted().value)
    _ = root^


# Proves only the three named drivers are judged, and a sensor with no `crit`, no input or a `crit` outside 1 to 200 degrees is
# passed over: the source is `unsupported`. Catches a thermal zone of another driver, or a sensor with no threshold, alerting.
def test_only_the_named_drivers_with_a_crit_are_judged() raises:
    var root = Root.new("hwmon-drivers")
    var acpi = root.chip(0, "acpitz")
    sensor(acpi, 1, "zone", 120_000, 100_000)
    var nocrit = root.chip(1, "coretemp")
    set_value(nocrit, 1, "input", "120000")
    set_value(nocrit, 2, "label", "no input")
    set_value(nocrit, 2, "crit", "100000")
    var bad = root.chip(2, "nvme")
    sensor(bad, 1, "Composite", 120_000, 0)
    sensor(bad, 2, "Sensor 1", 120_000, MAX_MILLI + 1)
    var source = root.source()
    var done = source.read(Optional[String](), NOW)
    assert_nothing_but(done, SourceStatus.SOURCE_STATUS_UNSUPPORTED, "no coretemp, k10temp or nvme sensor with a critical threshold")
    assert_equal(String(NO_SENSOR), "no coretemp, k10temp or nvme sensor with a critical threshold")
    _ = root^


# Proves an input out of range, or that is not a number, is a sensor that could not be read (the reason names it), the sensors
# beside it are judged, and a number is read to 64 bytes. Catches a bad sensor hiding a hot one beside it.
def test_a_value_out_of_bounds_or_not_a_number_is_unreadable_and_the_rest_judged() raises:
    var root = Root.new("hwmon-bounds")
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, "Core 0", MAX_MILLI + 1, 100_000)
    sensor(chip, 2, "Core 1", 100_000, 100_000)
    var source = root.source()
    var done = source.read(Optional[String](), NOW)
    assert_status(done, UNREADABLE, "coretemp/Core 0: 200001 is outside -40000 to 200000")
    assert_equal(len(done.events), 1, "Core 1 is judged")
    assert_equal(done.events[0].subject, "coretemp/Core 1")
    set_value(chip, 1, "input", "hot")
    done = source.read(Optional[String](), NOW)
    assert_equal(done.reason, 'coretemp/Core 0: "hot" is not a number')
    set_value(chip, 1, "input", "1" + repeat("0", 100))
    done = source.read(Optional[String](), NOW)
    assert_equal(
        done.reason, 'coretemp/Core 0: "1' + repeat("0", 63) + '" is not a number', "a file is read to 64 bytes"
    )
    _ = root^


# Proves the ends of the ranges (-40 and 200 degrees, a `crit` of 1 millidegree and of 200 degrees) are readings, and one past
# them is not. Catches an off-by-one at a bound.
def test_the_ends_of_the_ranges_are_readings() raises:
    var root = Root.new("hwmon-ends")
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, "low", MIN_MILLI, 1)
    sensor(chip, 2, "high", MAX_MILLI, MAX_MILLI)
    var listing = list(root.path())
    assert_false(Bool(listing.problem))
    assert_equal(len(listing.sensors), 2)
    assert_equal(listing.sensors[0].input, MIN_MILLI)
    assert_equal(listing.sensors[0].crit, 1)
    assert_equal(listing.sensors[1].input, MAX_MILLI)
    assert_equal(listing.sensors[1].crit, MAX_MILLI)
    set_value(chip, 1, "input", String(MIN_MILLI - 1))
    listing = list(root.path())
    assert_equal(listing.problem.value(), "coretemp/low: -40001 is outside -40000 to 200000")
    _ = root^


# Proves a reading is a whole number as `str::parse` reads it: a leading `+` is allowed, as are any number of leading zeros; an
# empty file, a lone sign, a letter in it and a number past 64 bits are not numbers; and the largest and smallest 64-bit numbers
# are numbers outside the range. Catches a reading that the Rust would refuse accepted, or the reverse (a long run of zeros
# refused as too long).
def test_a_reading_is_a_whole_number_of_millidegrees() raises:
    var root = Root.new("hwmon-numbers")
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, "Core 0", 1, 100_000)
    set_value(chip, 1, "input", "+95000")
    var listing = list(root.path())
    assert_false(Bool(listing.problem))
    assert_equal(listing.sensors[0].input, 95_000)
    var cases = List[String]()
    var reasons = List[String]()
    cases.append("")
    reasons.append('"" is not a number')
    cases.append("-")
    reasons.append('"-" is not a number')
    cases.append("12a")
    reasons.append('"12a" is not a number')
    cases.append("99999999999999999999")
    reasons.append('"99999999999999999999" is not a number')
    cases.append("9223372036854775808")
    reasons.append('"9223372036854775808" is not a number')
    cases.append("-9223372036854775809")
    reasons.append('"-9223372036854775809" is not a number')
    cases.append("9223372036854775807")
    reasons.append("9223372036854775807 is outside -40000 to 200000")
    cases.append("-9223372036854775808")
    reasons.append("-9223372036854775808 is outside -40000 to 200000")
    set_value(chip, 1, "input", "0000000000000000000000000000095000")
    listing = list(root.path())
    assert_false(Bool(listing.problem), "leading zeros are no overflow")
    assert_equal(listing.sensors[0].input, 95_000)
    set_value(chip, 1, "input", "-0000000000000000000000000000000001")
    listing = list(root.path())
    assert_equal(listing.sensors[0].input, -1)
    for i in range(len(cases)):
        set_value(chip, 1, "input", cases[i])
        listing = list(root.path())
        assert_equal(listing.problem.value(), "coretemp/Core 0: " + reasons[i], cases[i])
    _ = root^


# Proves a sensor with no label, or an empty one, is named by its file (`temp<n>`). Catches an empty subject.
def test_a_sensor_with_no_label_is_named_by_its_file() raises:
    var root = Root.new("hwmon-nolabel")
    var chip = root.chip(0, "coretemp")
    set_value(chip, 2, "input", "40000")
    set_value(chip, 2, "crit", "100000")
    set_value(chip, 3, "input", "40000")
    set_value(chip, 3, "crit", "100000")
    set_value(chip, 3, "label", "")
    var expected = List[String]()
    expected.append("coretemp/temp2")
    expected.append("coretemp/temp3")
    _assert_subjects(list(root.path()), expected)
    _ = root^


# Proves chips of one driver are named by their `device` (the last part of the link), a chip with no link by its directory, and a
# chip alone of its driver by the driver. Catches two NVMe disks' sensors sharing a subject, one hiding the other's assertion.
def test_chips_of_one_driver_are_named_by_their_device() raises:
    var root = Root.new("hwmon-two-nvme")
    var first = root.chip(1, "nvme")
    symlink("../../devices/pci0000:00/nvme/nvme0", join(first, "device"))
    sensor(first, 1, "Composite", 40_000, 84_850)
    var second = root.chip(2, "nvme")
    symlink("../../devices/pci0000:00/nvme/nvme1", join(second, "device"))
    sensor(second, 1, "Composite", 40_000, 84_850)
    var third = root.chip(3, "nvme")
    sensor(third, 1, "Composite", 40_000, 84_850)
    var solo = root.chip(4, "coretemp")
    symlink("../../devices/platform/coretemp.0", join(solo, "device"))
    sensor(solo, 1, "Package id 0", 40_000, 100_000)
    var expected = List[String]()
    expected.append("nvme0/Composite")
    expected.append("nvme1/Composite")
    expected.append("hwmon3/Composite")
    expected.append("coretemp/Package id 0")
    _assert_subjects(list(root.path()), expected)
    _ = root^


# Proves a device link that ends in a slash or a dot is named by its last part, and one that leads to `..` has no name, so the
# chip's directory names it. Catches a chip named by an empty or a parent name.
def test_a_device_link_with_no_name_falls_back_to_its_directory() raises:
    var root = Root.new("hwmon-device-names")
    var first = root.chip(1, "nvme")
    symlink("../../devices/nvme/nvme7/", join(first, "device"))
    sensor(first, 1, "Composite", 40_000, 84_850)
    var second = root.chip(2, "nvme")
    symlink("../../devices/nvme/nvme8/.", join(second, "device"))
    sensor(second, 1, "Composite", 40_000, 84_850)
    var third = root.chip(3, "nvme")
    symlink("../..", join(third, "device"))
    sensor(third, 1, "Composite", 40_000, 84_850)
    var expected = List[String]()
    expected.append("nvme7/Composite")
    expected.append("nvme8/Composite")
    expected.append("hwmon3/Composite")
    _assert_subjects(list(root.path()), expected)
    _ = root^


# Proves a subject is cut to its 32 bytes, and the record's `event_id` still fits its bound. Catches a long label producing a
# record the coordinator refuses.
def test_a_long_subject_is_cut_to_its_bound() raises:
    var root = Root.new("hwmon-long")
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, repeat("x", 40), 100_000, 100_000)
    var source = root.source()
    var got = first_take(source, NOW)
    var subject = "coretemp/" + repeat("x", 32 - "coretemp/".byte_length())
    assert_equal(got.result.events[0].subject, subject)
    assert_equal(got.result.events[0].event_id, "hwmon:" + subject + ":hot:" + String(NOW))
    assert_true(got.result.events[0].event_id.byte_length() <= 64)
    _ = root^


# Proves an entry with no `name` file, and a plain file among the chips, are passed over, and a chip beside them is read. Catches
# a stray entry of `sys/class/hwmon` failing the whole read.
def test_an_entry_with_no_name_is_passed_over() raises:
    var root = Root.new("hwmon-nameless")
    var nameless = join(root.path(), "sys/class/hwmon/hwmon9")
    mkdir_p(nameless)
    sensor(nameless, 1, "Core 0", 100_000, 100_000)
    write_private(join(root.path(), "sys/class/hwmon/hwmon8"), String("x").as_bytes())
    var source = root.source()
    var done = source.read(Optional[String](), NOW)
    assert_nothing_but(done, SourceStatus.SOURCE_STATUS_UNSUPPORTED, NO_SENSOR)
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, "Core 1", 40_000, 100_000)
    var expected = List[String]()
    expected.append("coretemp/Core 1")
    _assert_subjects(list(root.path()), expected)
    _ = root^


# Proves the whole degrees in a message are the millidegrees divided by 1000 toward zero. Catches a negative reading printed a
# degree too low.
def test_degrees_are_truncated_toward_zero() raises:
    var listing = Listing()
    listing.sensors.append(Sensor("s", -5500, 100_000, 95_000, "raw"))
    listing.listed.append("s")
    var mark = HwmonMark()
    mark.insert("s", "hwmon:s:hot:1")
    var events = judge(listing, mark, NOW)
    assert_equal(len(events), 1)
    assert_equal(events[0].message, "Sensor s back to -5 C, under its critical 100 C")


# Proves the source says its token and its interval (a minute). Catches a source that polls at another pace than the design's.
def test_the_source_names_itself_and_its_interval() raises:
    var root = Root.new("hwmon-names")
    var source = root.source()
    assert_equal(source.name(), String(SOURCE))
    assert_equal(source.every_secs(), HWMON_EVERY_SECS)
    assert_equal(source.every_secs(), UInt64(60))
    _ = root^


# Proves a mark that is not JSON is empty (a first read: the hot sensor is asserted). Catches a damaged mark file stopping the
# source for good.
def test_a_mark_that_does_not_parse_is_empty() raises:
    var root = Root.new("hwmon-bad-mark")
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, "Core 0", 100_000, 100_000)
    var source = root.source()
    var got = then_take(source, "{", NOW)
    assert_equal(len(got.result.events), 1)
    _ = root^


# Proves the mark keeps its sensors by subject whatever the order they are set in, a subject set again takes the new assertion, a
# text is escaped as JSON, a mark of another shape is empty, and forgetting a subject that is not there changes nothing. Catches
# a mark that differs from the Rust's `BTreeMap`.
def test_the_mark_keeps_its_sensors_by_subject() raises:
    var mark = HwmonMark()
    mark.insert("b", "2")
    mark.insert("a", "1")
    mark.insert("b", "22")
    mark.insert('c"', "3")
    mark.insert("ab", "4")
    assert_equal(mark.to_json(), '{"hot":{"a":"1","ab":"4","b":"22","c\\"":"3"}}')
    mark.remove("a")
    mark.remove("zz")
    assert_equal(len(mark.hot), 3)
    assert_false(Bool(mark.get("a")))
    assert_equal(mark.get("b").value(), "22")
    assert_equal(HwmonMark().to_json(), '{"hot":{}}')
    var shapes = List[String]()
    shapes.append("[]")
    shapes.append("null")
    shapes.append('{"hot":[]}')
    shapes.append('{"hot":{"k":5}}')
    shapes.append('{"hot":{"k":"a"},"hot":{"k":"b"}}')
    for i in range(len(shapes)):
        assert_equal(len(HwmonMark.from_text(Optional[String](shapes[i].copy())).hot), 0, shapes[i])
    assert_equal(len(HwmonMark.from_text(Optional[String]()).hot), 0)
    assert_equal(len(HwmonMark.parse("{}").hot), 0)
    var loaded = HwmonMark.from_text(Optional[String]('{"other":1,"hot":{"k":"id","j":"id2"}}'))
    assert_equal(len(loaded.hot), 2)
    assert_equal(loaded.hot[0].subject, "j")
    var twice = HwmonMark.from_text(Optional[String]('{"hot":{"k":"first","k":"last"}}'))
    assert_equal(len(twice.hot), 1)
    assert_equal(twice.hot[0].assertion, "last")
    assert_equal(String(Why("because")), "because")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
