# =============================================================================
# test_hardware_sources_sel.mojo -- the BMC's event log through the daemon's keeper and worker: the critical record first in the
# heartbeat, the reader read at each wait until stopped, and the first read's history held by the keeper.
# =============================================================================
#
# The port of the keeper and worker halves the IPMI group left to this step: the keeper assertion of the_incident_entry_gives_the_
# record_of_section_2_2_byte_for_byte (crates/hostkeeper-daemon/src/sel_normalize_tests.rs: the critical record is the first the
# keeper sends) and the_reader_reads_at_each_wait_until_stopped (src/sel_reads_tests.rs), and, new in the Mojo port, the first read's
# history of the SEL held by the keeper itself (the Rust holds it in the keeper and tests it through the rig's reads).
#
# Where the Mojo differs from the Rust: the reader of the test rig (`testing_ipmi_bmc.Rig`) is handed to a real keeper, whose state
# directory is below the rig's scratch directory.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.host_health import SourceStatus

from hostkeeper_steps._sys import mkdir_p

from hostkeeper_daemon_health.hardware_source import HISTORY_PREFIX
from hostkeeper_daemon_health.hardware_sources import poll, run
from hostkeeper_daemon_health.sel_source import POLL_SECS
from hostkeeper_daemon_health.testing_core import Keeper
from hostkeeper_daemon_health.testing_hardware_sources import ScriptedSleeper, staying_keeper
from hostkeeper_daemon_health.testing_ipmi import TestUnixClock
from hostkeeper_daemon_health.testing_ipmi_bmc import (
    CRITICAL,
    INCIDENT_BOOT,
    INCIDENT_READ,
    INFO,
    Rig,
    asked_text,
    incident_bmc,
)


def _keeper(rig: Rig) raises -> Keeper:
    var state = rig.dir.join("state")
    mkdir_p(state)
    return staying_keeper(state)


# Proves the incident's critical record is the first the keeper sends, ahead of the info records read with it, the source listed as
# read. Catches a heartbeat that sends the boot entry or the corrected errors before the uncorrectable error on the DIMM.
def test_the_critical_record_is_the_first_the_keeper_sends() raises:
    var rig = Rig.new("sel_keeper_first", incident_bmc(), INCIDENT_BOOT)
    var keeper = _keeper(rig)
    assert_equal(poll(rig.reader, keeper, TestUnixClock(INCIDENT_READ)), 3)
    var health = keeper.health()
    assert_equal(len(health.events), 3)
    assert_equal(health.events[0].event_id, "sel:01a4@1790000000")
    assert_equal(health.events[0].severity.value, CRITICAL)
    assert_equal(health.events[0].code, "memory_uncorrectable")
    assert_equal(health.events[0].subject, "DIMM D1")
    assert_equal(len(health.sources), 1)
    assert_equal(health.sources[0].source, "sel")
    assert_equal(health.sources[0].status.value, SourceStatus.SOURCE_STATUS_OK)
    assert_true(Bool(keeper.mark("sel")))


# Proves the reader read through the daemon's worker is read at once and after each wait until the sleeper stops it: three reads,
# each followed by the wait the read gave, the BMC asked for its device id three times. Catches the worker's loop ending before its
# sleeper says stop, or waiting another time than the read says.
def test_the_reader_reads_at_each_wait_until_stopped() raises:
    var bmc = incident_bmc()
    var rig = Rig.new("sel_keeper_run", bmc, INCIDENT_BOOT)
    var keeper = _keeper(rig)
    var sleeper = ScriptedSleeper(2)
    run(rig.reader, keeper, TestUnixClock(INCIDENT_READ), sleeper)
    var waits = sleeper.waits()
    assert_equal(len(waits), 3)
    for i in range(3):
        assert_equal(waits[i], POLL_SECS)
    var device_ids = 0
    for kind in asked_text(bmc.asked()).split(", "):
        if kind == "DeviceId":
            device_ids += 1
    assert_equal(device_ids, 3)
    assert_equal(rig.reader.name(), "sel")


# Proves the SEL's first read on a host, made long after its entries, is held as history by the keeper: each record `info`, its
# message starting with the history prefix, and the uncorrectable error with them. Catches an old SEL raised as news at the first
# read on a host.
def test_an_old_sel_first_read_is_held_as_history() raises:
    var rig = Rig.new("sel_keeper_history", incident_bmc(), INCIDENT_BOOT)
    var keeper = _keeper(rig)
    _ = poll(rig.reader, keeper, TestUnixClock(INCIDENT_READ + 30 * 24 * 3600))
    var events = keeper.health().events.copy()
    assert_equal(len(events), 3)
    for i in range(len(events)):
        assert_equal(events[i].severity.value, INFO, events[i].event_id)
        assert_true(events[i].message.startswith(HISTORY_PREFIX), events[i].message)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
