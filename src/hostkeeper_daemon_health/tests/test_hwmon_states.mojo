# =============================================================================
# test_hwmon_states.mojo -- what the hwmon source's state and mark come to when the tree changes between reads: the directory
# absent or not a directory, a hot sensor gone or unreadable, more chips than the bound, and files that are not what they should be.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/hwmon.rs, in part (7 of its 20 tests):
# no_hwmon_directory_is_unsupported_and_one_not_listed_is_unreadable, a_hot_sensor_no_longer_listed_is_deasserted,
# a_hot_sensor_that_cannot_be_read_stays_asserted, more_chips_than_the_bound_are_unreadable_and_end_nothing,
# a_crit_that_cannot_be_read_is_unreadable_and_keeps_the_assertion,
# the_last_hot_sensor_gone_ends_its_assertion_and_the_source_is_unsupported and
# a_chip_listing_no_sensor_after_one_was_hot_is_unsupported_with_the_end. The rest are in test_hwmon.mojo, except
# the_keeper_holds_the_assertion_and_reports_the_state (the `HealthKeeper` and `poll` come with the heartbeat loop, step H18).
#
# Where the Mojo differs from the Rust: a record is compared through `describe` (the generated `HardwareEvent` has no equality).
# New in the Mojo port: a_file_that_is_not_text_or_not_a_file_is_unreadable, which holds the reasons of a sensor file that is not
# UTF-8 or is a directory (the Rust reads them through `read_to_string` and `File::open`, whose errors it prints).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import SourceStatus

from hostkeeper_steps._sys import join, mkdir_p, remove_tree, unlink, write_private

from hostkeeper_daemon_health.hwmon import MAX_CHIPS, NO_SENSOR, HwmonMark, list
from hostkeeper_daemon_health.testing_smart import (
    assert_events,
    assert_no_events,
    assert_nothing_but,
    assert_status,
    deasserted,
    one,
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

comptime UNSUPPORTED = SourceStatus.SOURCE_STATUS_UNSUPPORTED
comptime UNREADABLE = SourceStatus.SOURCE_STATUS_UNREADABLE


# Proves a host with no `sys/class/hwmon` reads `unsupported` (no mark kept), and one where it cannot be listed reads
# `unreadable` with the error. Catches a missing directory read as a failing one.
def test_no_hwmon_directory_is_unsupported_and_one_not_listed_is_unreadable() raises:
    var root = Root.new("hwmon-absent")
    remove_tree(join(root.path(), "sys/class/hwmon"))
    var source = root.source()
    var done = source.read(Optional[String](), NOW)
    assert_nothing_but(done, UNSUPPORTED, "sys/class/hwmon is absent")
    write_private(join(root.path(), "sys/class/hwmon"), String("x").as_bytes())
    done = source.read(Optional[String](), NOW)
    assert_equal(done.status.value, UNREADABLE)
    assert_true(done.reason.startswith("sys/class/hwmon is not listed: "), done.reason)
    _ = root^


# Proves a hot sensor that is no longer listed (its chip gone, the others listed) is deasserted with the reason as the message,
# no `raw`, and about its assertion. Catches an assertion that outlives the disk that raised it.
def test_a_hot_sensor_no_longer_listed_is_deasserted() raises:
    var root = Root.new("hwmon-gone")
    var chip = root.chip(0, "nvme")
    sensor(chip, 1, "Composite", 90_000, 84_850)
    var other = root.chip(1, "coretemp")
    sensor(other, 1, "Core 0", 40_000, 100_000)
    var source = root.source()
    var first = first_take(source, NOW)
    remove_tree(chip)
    var later = NOW + 60
    var got = then_take(source, first.kept, later)
    assert_events(
        got.result.events,
        one(
            hwmon_record(
                "hwmon:nvme/Composite:cool:" + String(later),
                "nvme/Composite",
                deasserted(),
                "Sensor nvme/Composite is no longer listed",
                "",
                "hwmon:nvme/Composite:hot:" + String(NOW),
                later,
            )
        ),
    )
    assert_equal(len(HwmonMark.parse(got.kept).hot), 0)
    _ = root^


# Proves a hot sensor that cannot be read is neither ended nor asserted again, and the mark is kept as it was. Catches a bad read
# ending an assertion the sensor still holds.
def test_a_hot_sensor_that_cannot_be_read_stays_asserted() raises:
    var root = Root.new("hwmon-unread")
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, "Core 0", 100_000, 100_000)
    var source = root.source()
    var first = first_take(source, NOW)
    set_value(chip, 1, "input", "garbage")
    var got = then_take(source, first.kept, NOW + 60)
    assert_equal(got.result.status.value, UNREADABLE)
    assert_no_events(got.result)
    assert_equal(got.kept, first.kept)
    _ = root^


# Proves more chips than the bound are unreadable (the reason says how many), the first are read, and no assertion is ended by a
# listing that is not whole. Catches a host with many chips ending the assertions of the ones it did not look at.
def test_more_chips_than_the_bound_are_unreadable_and_end_nothing() raises:
    var root = Root.new("hwmon-many")
    var first = root.chip(0, "coretemp")
    sensor(first, 1, "Core 0", 100_000, 100_000)
    var source = root.source()
    var kept = first_take(source, NOW)
    for n in range(1, MAX_CHIPS + 1):
        _ = root.chip(n + 100, "acpitz")
    unlink(join(first, "temp1_crit"))
    var got = then_take(source, kept.kept, NOW + 60)
    assert_status(got.result, UNREADABLE, String(MAX_CHIPS + 1) + " chips listed, the first " + String(MAX_CHIPS) + " read")
    assert_no_events(got.result)
    assert_equal(got.kept, kept.kept, "an incomplete listing ends no assertion")
    _ = root^


# Proves a `crit` that does not parse is unreadable with `temp<n>_crit:` in the reason, and the assertion is kept (not taken for
# gone). Catches a sensor whose threshold file is damaged ending its own assertion.
def test_a_crit_that_cannot_be_read_is_unreadable_and_keeps_the_assertion() raises:
    var root = Root.new("hwmon-bad-crit")
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, "Core 0", 100_000, 100_000)
    var source = root.source()
    var first = first_take(source, NOW)
    set_value(chip, 1, "crit", "x")
    var got = then_take(source, first.kept, NOW + 60)
    assert_status(got.result, UNREADABLE, 'coretemp/Core 0: temp1_crit: "x" is not a number')
    assert_no_events(got.result)
    assert_equal(got.kept, first.kept)
    _ = root^


# Proves the last hot sensor gone with its directory ends its assertion, the source reads `unsupported` (absent) and keeps the
# mark that ended it, and a read after that, with nothing left to end, keeps the mark. Catches an assertion that outlives the
# driver.
def test_the_last_hot_sensor_gone_ends_its_assertion_and_the_source_is_unsupported() raises:
    var root = Root.new("hwmon-last-gone")
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, "Core 0", 100_000, 100_000)
    var source = root.source()
    var first = first_take(source, NOW)
    remove_tree(join(root.path(), "sys/class/hwmon"))
    var got = then_take(source, first.kept, NOW + 60)
    assert_status(got.result, UNSUPPORTED, "sys/class/hwmon is absent")
    assert_equal(len(got.result.events), 1)
    assert_equal(got.result.events[0].message, "Sensor coretemp/Core 0 is no longer listed")
    assert_equal(got.result.events[0].about, "hwmon:coretemp/Core 0:hot:" + String(NOW))
    assert_equal(len(HwmonMark.parse(got.kept).hot), 0)
    var after = source.read(Optional[String](got.kept.copy()), NOW + 120)
    assert_nothing_but(after, UNSUPPORTED, "sys/class/hwmon is absent")
    _ = root^


# Proves a chip that lists no sensor after one was hot reads `unsupported` (no sensor to judge) with the end of the assertion and
# the mark. Catches the assertion of a sensor that lost its threshold file staying up for good.
def test_a_chip_listing_no_sensor_after_one_was_hot_is_unsupported_with_the_end() raises:
    var root = Root.new("hwmon-no-sensor-left")
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, "Core 0", 100_000, 100_000)
    var source = root.source()
    var first = first_take(source, NOW)
    unlink(join(chip, "temp1_crit"))
    var got = then_take(source, first.kept, NOW + 60)
    assert_status(got.result, UNSUPPORTED, String(NO_SENSOR))
    assert_equal(len(got.result.events), 1)
    assert_true(Bool(got.result.mark))
    _ = root^


# Proves a sensor file that is not UTF-8 or is not a file is a sensor that could not be read with the reason, a label that cannot
# be read is the sensor's file name, and a chip whose `name` cannot be read is passed over. Catches an unreadable file stopping
# the whole read, or a label error leaking into a subject.
def test_a_file_that_is_not_text_or_not_a_file_is_unreadable() raises:
    var root = Root.new("hwmon-odd-files")
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, "Core 0", 50_000, 100_000)
    var bad = List[UInt8]()
    bad.append(0xFF)
    bad.append(0x0A)
    write_private(join(chip, "temp1_input"), Span(bad))
    var listing = list(root.path())
    assert_equal(listing.problem.value(), "coretemp/Core 0: stream did not contain valid UTF-8")
    unlink(join(chip, "temp1_input"))
    mkdir_p(join(chip, "temp1_input"))
    listing = list(root.path())
    assert_true(listing.problem.value().startswith("coretemp/Core 0: "), listing.problem.value())
    assert_true(listing.problem.value().endswith("(os error 21)"), listing.problem.value())
    unlink(join(chip, "temp1_label"))
    mkdir_p(join(chip, "temp1_label"))
    listing = list(root.path())
    assert_true(listing.problem.value().startswith("coretemp/temp1: "), listing.problem.value())
    var nameless = join(root.path(), "sys/class/hwmon/hwmon5")
    mkdir_p(join(nameless, "name"))
    sensor(nameless, 1, "Core 1", 40_000, 100_000)
    listing = list(root.path())
    assert_equal(len(listing.listed), 1)
    assert_equal(listing.listed[0], "coretemp/temp1")
    assert_false(Bool(listing.too_many))
    _ = root^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
