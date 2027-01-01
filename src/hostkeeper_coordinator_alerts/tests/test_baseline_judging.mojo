# =============================================================================
# test_baseline_judging.mojo -- the coordinator's judging of a heartbeat's health (baseline_store.judge_health): the records written
# before the baseline is put, each failure of the store or the log, a Mac, and a host in a turn of a maintenance run.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/baseline_tests.rs that judge a heartbeat's health:
# `a_short_boot_writes_one_record_and_then_holds_it_open`, `a_health_with_nothing_to_judge_puts_nothing`,
# `an_unclean_boot_is_written_for_a_linux_host_not_a_mac_or_a_turn`,
# `the_smbios_of_a_health_names_an_empty_slot_only_while_it_was_read` and `a_health_that_cannot_be_judged_says_why`. The judge's own
# rules are in test_baseline_judge.mojo and test_baseline_judge_parts.mojo. Each test's coordinator reads a clock the test sets.
#
# New: `a_host_that_is_not_heard_is_not_a_mac_and_a_turn_of_another_host_is_no_turn` (the two questions the judge asks of the
# coordinator, by themselves).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.host_health import (
    Baseline,
    BaselineDisk,
    BaselineNic,
    FilesystemUse,
    HardwareEvent,
    HostHealth,
    MemoryDevice,
    SourceState,
    SourceStatus,
)
from hostkeeper_wire import Platform

from hostkeeper_coordinator_store.maintenance_runs import Step

from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig

from hostkeeper_coordinator_alerts.baseline import Capacity, HostBaseline, Slot
from hostkeeper_coordinator_alerts.baseline_store import (
    MemoryBaselines,
    in_maintenance_turn,
    is_mac,
    judge_health,
    set_installed_memory,
)
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.log_records import host_records
from hostkeeper_coordinator_alerts.testing_baseline import (
    AFTER,
    BEFORE,
    INSTALLED,
    LOG_UNWRITABLE,
    NOW,
    UNREADABLE,
    UNWRITABLE,
    Broken,
    Turn,
    Unwritable,
    capacity,
    gib,
    hear_as,
    health,
    rig_at_now,
    seed_run,
)
from hostkeeper_coordinator_alerts.testing_hardware import host, Faulty
from hostkeeper_coordinator_alerts.baseline_store import BaselineStore
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog, MemoryLog


def _judge[
    L: HardwareLog, S: BaselineStore
](rig: GroupsRig, log: L, store: S, id: String, said: HostHealth) raises:
    """The coordinator judges `said` as the health of `id`."""
    judge_health(rig.c.core, FakeEnrolled(), log, store, host(id), said)


def _why[
    L: HardwareLog, S: BaselineStore
](rig: GroupsRig, log: L, store: S, id: String, said: HostHealth) raises -> String:
    """Why judging `said` as the health of `id` fails; empty when it does not."""
    try:
        judge_health(rig.c.core, FakeEnrolled(), log, store, host(id), said)
    except failure:
        return String(failure)
    return String()


def _codes(log: MemoryLog, id: String) raises -> List[String]:
    """The codes of the records of `id`'s log."""
    var out = List[String]()
    var written = host_records(log, host(id))
    for i in range(len(written)):
        out.append(written[i].code.copy())
    return out^


# Proves: the incident end to end through the coordinator: a host whose inventory names 256 GiB in 16 modules reports 268320876 kB, then
# 251543660 kB in a new boot: the first report of the new boot is not judged, the report two minutes after it is, one `capacity_short`
# record is written to the host's log (stamped with the host and the coordinator's time) before the baseline holds it open, and a later
# heartbeat of the same short boot writes nothing more.
# Catches: records and baseline written in the wrong order, a record that is not in the log, and the same shortage written at every
# heartbeat.
def test_a_short_boot_writes_one_record_and_then_holds_it_open() raises:
    var rig = rig_at_now()
    var store = MemoryBaselines()
    var log = MemoryLog()
    set_installed_memory(store, "s1", INSTALLED, 16)
    _judge(rig, log, store, "s1", health("b1", BEFORE))
    rig.unix.set(NOW + 3_600)
    _judge(rig, log, store, "s1", health("b2", AFTER))
    assert_equal(len(host_records(log, host("s1"))), 0)

    rig.unix.set(NOW + 3_720)
    _judge(rig, log, store, "s1", health("b2", AFTER))
    var written = host_records(log, host("s1"))
    assert_equal(len(written), 1)
    var record = written[0].copy()
    assert_equal(record.host_id, "s1")
    assert_equal(record.observed_unix, NOW + 3_720)
    assert_equal(record.time_unix, NOW + 3_720)
    assert_equal(record.component, "memory")
    assert_equal(record.state, "asserted")
    assert_equal(record.code, "capacity_short")
    assert_true("16 GiB" in record.message, record.message)
    var held = store.get("s1").value().copy()
    assert_equal(len(held.open), 1)
    assert_equal(held.open[0].event_id, record.event_id)
    assert_equal(held.high, capacity(BEFORE))

    rig.unix.set(NOW + 3_750)
    _judge(rig, log, store, "s1", health("b2", AFTER))
    assert_equal(len(host_records(log, host("s1"))), 1)
    assert_true(store.get("s1").value() == held)


# Proves: a health with no capacity and no boot leaves the store untouched, and a health with a boot only is kept as the host's boot.
# Catches: a baseline written for every heartbeat, and one created with nothing in it.
def test_a_health_with_nothing_to_judge_puts_nothing() raises:
    var rig = rig_at_now()
    var store = MemoryBaselines()
    var log = MemoryLog()
    var nothing = HostHealth(
        List[HardwareEvent](), None, String(), 0, False, List[SourceState](), List[FilesystemUse]()
    )
    _judge(rig, log, store, "s1", nothing)
    assert_equal(len(store.all()), 0)
    var boot_only = HostHealth(
        List[HardwareEvent](), None, "b1", 0, False, List[SourceState](), List[FilesystemUse]()
    )
    _judge(rig, log, store, "s1", boot_only)
    var held = store.get("s1").value().copy()
    assert_equal(held.boot_id, "b1")
    assert_equal(held.boot_first_unix, NOW)
    assert_equal(held.last, Capacity())


def _unclean(boot: String, mem: UInt64) raises -> HostHealth:
    """A health of the boot `boot` whose daemon found no clean shutdown before it."""
    var said = health(boot, mem)
    said.clean_previous_shutdown = False
    return said^


# Proves: a boot after no clean shutdown is an `unexpected_reboot` record of a Linux host, none of a Mac (whose daemon writes its
# own), and none of a host in a turn of a maintenance run that has started, though one whose turn waits for its start is written.
# Catches: a Mac's reboot written twice, a maintenance reboot raised, and a host that merely waits for its turn excused.
def test_an_unclean_boot_is_written_for_a_linux_host_not_a_mac_or_a_turn() raises:
    var rig = rig_at_now()
    var store = MemoryBaselines()
    var log = MemoryLog()
    hear_as(rig, "s1", Platform.LINUX_X86_64)
    hear_as(rig, "s2", Platform.DARWIN_ARM64)
    hear_as(rig, "s3", Platform.LINUX_X86_64)
    hear_as(rig, "s4", Platform.LINUX_X86_64)
    var turns = List[Turn]()
    turns.append(Turn("s3", Step.REBOOTING))
    turns.append(Turn("s4", Step.WAITING))
    seed_run(rig, turns)
    var ids: List[String] = ["s1", "s2", "s3", "s4"]
    for i in range(len(ids)):
        _judge(rig, log, store, ids[i], health("b1", AFTER))
        _judge(rig, log, store, ids[i], _unclean("b2", AFTER))
    assert_equal(_codes(log, "s1"), ["unexpected_reboot"])
    assert_equal(len(_codes(log, "s2")), 0)
    assert_equal(len(_codes(log, "s3")), 0)
    assert_equal(_codes(log, "s4"), ["unexpected_reboot"])


# Proves: the coordinator asks two things of itself for the judge: a host never heard of is no Mac, a host heard as a Mac is, and a
# host is in a turn only when a run holds it at a step that has started and not ended (a host of no run, and a host of a run whose
# turn is done or waits, is not).
# Catches: a host taken for a Mac before it was heard, and a turn read from another host's row.
def test_a_host_that_is_not_heard_is_not_a_mac_and_a_turn_of_another_host_is_no_turn() raises:
    var rig = rig_at_now()
    hear_as(rig, "m1", Platform.DARWIN_ARM64)
    hear_as(rig, "l1", Platform.LINUX_ARM64)
    assert_true(is_mac(rig.c.core, host("m1")))
    assert_true(not is_mac(rig.c.core, host("l1")))
    assert_true(not is_mac(rig.c.core, host("nobody")))
    assert_true(not in_maintenance_turn(rig.c.core, host("m1")))
    var turns = List[Turn]()
    turns.append(Turn("m1", Step.DONE))
    turns.append(Turn("l1", Step.PUTTING_BACK))
    seed_run(rig, turns)
    assert_true(not in_maintenance_turn(rig.c.core, host("m1")))
    assert_true(in_maintenance_turn(rig.c.core, host("l1")))
    assert_true(not in_maintenance_turn(rig.c.core, host("nobody")))


def _modules(boot: String, first: UInt64, second: UInt64, status: SourceStatus) raises -> HostHealth:
    """A health of the boot `boot` whose memory devices are two modules of `first` and `second` GiB (0: a slot with no module) and
    whose `smbios` source is `status`."""
    var said = health(boot, 268_435_456)
    var devices = List[MemoryDevice]()
    devices.append(MemoryDevice("DIMM D1", gib(first)))
    devices.append(MemoryDevice("DIMM D2", gib(second)))
    said.baseline.value().memory_devices = devices^
    said.sources.append(SourceState("sel", SourceStatus(SourceStatus.SOURCE_STATUS_OK), String()))
    said.sources.append(SourceState("smbios", status, String()))
    return said^


# Proves: the SMBIOS slots of a health reach the judge as they are: a module that reads 0 bytes is an empty slot the record names
# `DIMM D2 empty`, only while the `smbios` source is read (a source of another name that is read does not count, and an unreadable one
# is not judged), and a slot that is listed with its module is no shortage.
# Catches: an empty slot dropped before the judge, the SMBIOS trusted when it was unreadable, and another source's state taken for it.
def test_the_smbios_of_a_health_names_an_empty_slot_only_while_it_was_read() raises:
    var ok = SourceStatus(SourceStatus.SOURCE_STATUS_OK)
    var unreadable = SourceStatus(SourceStatus.SOURCE_STATUS_UNREADABLE)
    var rig = rig_at_now()
    var store = MemoryBaselines()
    var log = MemoryLog()
    set_installed_memory(store, "s1", gib(32), 2)
    _judge(rig, log, store, "s1", _modules("b1", 16, 16, ok))
    rig.unix.set(NOW + 120)
    _judge(rig, log, store, "s1", _modules("b1", 16, 16, ok))
    assert_equal(len(host_records(log, host("s1"))), 0)
    var held = store.get("s1").value().copy()
    assert_equal(len(held.high.memory_devices), 2)
    assert_equal(held.high.memory_devices[0], Slot("DIMM D1", gib(16)))
    assert_equal(held.high.memory_devices[1], Slot("DIMM D2", gib(16)))

    rig.unix.set(NOW + 240)
    _judge(rig, log, store, "s1", _modules("b1", 16, 16, unreadable))
    _judge(rig, log, store, "s1", _modules("b1", 16, 0, unreadable))
    assert_equal(len(host_records(log, host("s1"))), 0)

    _judge(rig, log, store, "s1", _modules("b1", 16, 0, ok))
    var written = host_records(log, host("s1"))
    assert_equal(len(written), 1)
    assert_equal(written[0].subject, "DIMM D2")
    assert_true("DIMM D2 empty" in written[0].message, written[0].message)


# Proves: a heartbeat's health whose baseline cannot be read, whose records cannot be written, or whose baseline cannot be put, is not
# judged and says why: the read fails first, the records before the baseline, and a baseline that could not be put is judged again by
# the next heartbeat.
# Catches: a failure swallowed, and a baseline put after records that were not written.
def test_a_health_that_cannot_be_judged_says_why() raises:
    var rig = rig_at_now()
    var log = MemoryLog()
    assert_equal(_why(rig, log, Broken(reads=True), "s1", health("b1", AFTER)), String(UNREADABLE))
    assert_equal(_why(rig, log, Broken(writes=True), "s1", health("b1", AFTER)), String(UNWRITABLE))

    var store = MemoryBaselines()
    var none = Unwritable()
    set_installed_memory(store, "s1", INSTALLED, 16)
    _judge(rig, none, store, "s1", health("b1", BEFORE))
    rig.unix.set(NOW + 120)
    var before = store.get("s1").value().copy()
    assert_equal(_why(rig, none, store, "s1", health("b1", AFTER)), String(LOG_UNWRITABLE))
    assert_true(store.get("s1").value() == before)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
