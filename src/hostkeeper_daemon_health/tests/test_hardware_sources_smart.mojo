# =============================================================================
# test_hardware_sources_smart.mojo -- SMART and the hwmon temperatures through the daemon's keeper: the keeper holds the records and
# reports each source's state.
# =============================================================================
#
# The port of the two keeper tests the smart group left to this step: the_keeper_holds_the_records_and_reports_the_state of
# crates/hostkeeper-daemon/tests/smart.rs and the_keeper_holds_the_assertion_and_reports_the_state of tests/hwmon.rs. Their other
# tests are in test_smart_*.mojo, test_hwmon.mojo and test_hwmon_states.mojo.
#
# Where the Mojo differs from the Rust: the recorded `smartctl` output is `testing_smart_fixtures.sata_failing`; the reason of the
# missing tool is cut to its bound with `cut`, as the keeper cuts it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.host_health import SourceStatus

from hostkeeper_steps._sys import unlink, write_private

from hostkeeper_daemon_health.hardware_sources import poll
from hostkeeper_daemon_health.health_bounds import MAX_SOURCE_REASON, cut
from hostkeeper_daemon_health.hwmon import CODE_THERMAL, HWMON_EVERY_SECS, SOURCE as HWMON
from hostkeeper_daemon_health.smart import SMART_EVERY_SECS, SOURCE as SMART
from hostkeeper_daemon_health.testing_hardware_sources import staying_keeper
from hostkeeper_daemon_health.testing_ipmi import TestUnixClock
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon_health.testing_smart import NOW, SATA_KEY, Host
from hostkeeper_daemon_health.testing_smart_fixtures import sata_failing
from hostkeeper_daemon_health.testing_smart_hwmon import Root, sensor


# Proves the keeper holds what SMART reads and reports its state: with `smartctl` not installed the source is `unsupported`, naming
# the missing tool, and is no first read (no mark); once it is installed and a disk fails, the poll holds the two records, the state
# is `ok` and the failing disk's record is named by its key and the second it was read at, the mark naming the disk. Catches a tool
# missing taken for a first read, a state not reported, or a record not held.
def test_the_keeper_holds_the_records_and_reports_the_state() raises:
    var host = Host.new("smart_keeper")
    var state = Scratch.new("smart_keeper_state")
    var keeper = staying_keeper(state.path)
    var clock = TestUnixClock(NOW)
    unlink(host.smartctl())
    var source = host.source()
    assert_equal(source.name(), SMART)
    assert_equal(source.every_secs(), SMART_EVERY_SECS)
    assert_equal(poll(source, keeper, clock), 0)
    var sources = keeper.health().sources.copy()
    assert_equal(len(sources), 1)
    assert_equal(sources[0].source, SMART)
    assert_equal(sources[0].status.value, SourceStatus.SOURCE_STATUS_UNSUPPORTED)
    assert_equal(sources[0].reason, cut(host.smartctl() + " is not installed", MAX_SOURCE_REASON))
    assert_true(not keeper.mark(SMART), "the tool missing is no first read")
    write_private(host.smartctl(), String("").as_bytes())
    host.disk("sda")
    host.says("sda", 24, sata_failing())
    assert_equal(poll(source, keeper, clock), 2)
    var health = keeper.health()
    assert_equal(health.sources[0].status.value, SourceStatus.SOURCE_STATUS_OK)
    assert_equal(health.sources[0].reason, "")
    assert_equal(health.events[0].event_id, "smart:" + SATA_KEY + ":failing:" + String(NOW))
    assert_true(String(SATA_KEY) in keeper.mark(SMART).value())
    _ = state^
    _ = host^


# Proves the keeper holds the hwmon assertion and reports the state: a sensor at its critical temperature is one record at the first
# poll and none at the next while it stays hot, the source `ok`. Catches an assertion raised at every poll, or a state not reported.
def test_the_keeper_holds_the_assertion_and_reports_the_state() raises:
    var root = Root.new("hwmon_keeper")
    var state = Scratch.new("hwmon_keeper_state")
    var keeper = staying_keeper(state.path)
    var chip = root.chip(0, "coretemp")
    sensor(chip, 1, "Core 0", 100_000, 100_000)
    var source = root.source()
    assert_equal(source.name(), HWMON)
    assert_equal(source.every_secs(), HWMON_EVERY_SECS)
    var clock = TestUnixClock(NOW)
    assert_equal(poll(source, keeper, clock), 1)
    assert_equal(poll(source, keeper, clock), 0, "still hot: no record")
    var health = keeper.health()
    assert_equal(len(health.sources), 1)
    assert_equal(health.sources[0].source, HWMON)
    assert_equal(health.sources[0].status.value, SourceStatus.SOURCE_STATUS_OK)
    assert_equal(health.sources[0].reason, "")
    assert_equal(health.events[0].code, CODE_THERMAL)
    _ = state^
    _ = root^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
