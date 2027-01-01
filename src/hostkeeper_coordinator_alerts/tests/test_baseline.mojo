# =============================================================================
# test_baseline.mojo -- the coordinator's side of the capacity baselines (baseline_store.mojo): the installed memory an inventory gives
# a host, the rebaseline an operator makes, and the capacity a daemon's baseline becomes.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/baseline_tests.rs that are not of the judging of a heartbeat's health:
# `the_installed_memory_is_set_read_and_cleared_keeping_the_rest`, `a_failing_store_fails_the_installed_memory_calls`,
# `a_rebaseline_with_no_report_to_baseline_to_is_refused`, `a_rebaseline_confirms_the_last_report_and_ends_the_open_assertions`,
# `a_rebaseline_that_cannot_read_or_write_is_refused_with_the_reason` and `a_capacity_holds_the_populated_slots_and_the_interfaces_with_a_carrier`.
# The judging tests (`a_short_boot_writes_one_record_and_then_holds_it_open`, `a_health_with_nothing_to_judge_puts_nothing`,
# `an_unclean_boot_is_written_for_a_linux_host_not_a_mac_or_a_turn`, `the_smbios_of_a_health_names_an_empty_slot_only_while_it_was_read`,
# `a_health_that_cannot_be_judged_says_why`) are test_baseline_judging.mojo's. Each test's coordinator reads a time the test sets.
#
# Not ported: none of the file's tests; the Rust `alerts_rebaseline_tests.rs` (the operator's call over the rebaseline) is the alerts
# calls' and is ported with them.
#
# New: `the_seam_of_the_inventory_lists_the_installed_memory_of_each_host_with_a_baseline` and
# `a_seam_over_a_store_that_fails_fails_with_the_reason` (the groups' `Baselines` seam over a `BaselineStore`: the one the inventory's
# calls read and set the installed memory through), `a_rebaseline_ends_its_records_with_the_time_of_the_coordinator`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.host_health import Baseline, BaselineDisk, BaselineNic, MemoryDevice

from hostkeeper_coordinator_groups.seams import BaselineError, Baselines
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig

from hostkeeper_coordinator_alerts.baseline import Capacity, Disk, HostBaseline, Nic, Open, Slot
from hostkeeper_coordinator_alerts.baseline_store import (
    BaselineFailure,
    BaselineStore,
    BaselinesOver,
    MemoryBaselines,
    RebaselineError,
    judge_health,
    rebaseline_capacity,
    set_installed_memory,
)
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog, MemoryLog
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.log_records import digest_id, host_records
from hostkeeper_coordinator_alerts.testing_baseline import (
    AFTER,
    BEFORE,
    INSTALLED,
    NOW,
    UNREADABLE,
    UNWRITABLE,
    LOG_UNWRITABLE,
    Broken,
    Unwritable,
    capacity,
    gib,
    health,
    rig_at_now,
    two_open,
)
from hostkeeper_coordinator_alerts.testing_hardware import host
from hostkeeper_wire import HostId


def _installed(bytes: UInt64, modules: UInt32) raises -> HostBaseline:
    var out = HostBaseline()
    out.installed_memory_bytes = bytes
    out.memory_modules = modules
    return out^


def _set_why(store: Broken, host_id: String, bytes: UInt64, modules: UInt32) raises -> String:
    """Why a set of the installed memory fails; empty when it does not."""
    try:
        set_installed_memory(store, host_id, bytes, modules)
    except failure:
        return String(failure)
    return String()


def _get_why(store: Broken, host_id: String) raises -> String:
    """Why a read of the baseline fails; empty when it does not."""
    try:
        _ = store.get(host_id)
    except failure:
        return String(failure)
    return String()


# Proves: the installed memory of a host is set, read and cleared, and each keeps the rest of the host's baseline; a host with no
# baseline holds none, is given one by a set, and is left with none by a clear.
# Catches: a set that drops the marks and open assertions a host holds, a clear that creates a baseline, and a host with none read as an
# error.
def test_the_installed_memory_is_set_read_and_cleared_keeping_the_rest() raises:
    var store = MemoryBaselines()
    assert_true(not store.get("s1"))
    set_installed_memory(store, "s1", 0, 0)
    assert_equal(len(store.all()), 0)

    set_installed_memory(store, "s1", INSTALLED, 16)
    assert_true(store.get("s1").value() == _installed(INSTALLED, 16))

    store.put("s2", two_open())
    set_installed_memory(store, "s2", INSTALLED, 16)
    var held = store.get("s2").value().copy()
    var want = two_open()
    want.installed_memory_bytes = INSTALLED
    want.memory_modules = 16
    assert_true(held == want)
    set_installed_memory(store, "s2", 0, 0)
    assert_true(store.get("s2").value() == two_open())


# Proves: a store that cannot be read fails the set of the installed memory with its reason, and one that cannot be written fails the
# set with its reason.
# Catches: a failed store answered as no installed memory, which a set would then write over the baseline held.
def test_a_failing_store_fails_the_installed_memory_calls() raises:
    var unreadable = Broken(reads=True)
    assert_equal(_get_why(unreadable, "s1"), String(UNREADABLE))
    assert_equal(_set_why(unreadable, "s1", INSTALLED, 16), String(UNREADABLE))
    var unwritable = Broken(writes=True)
    assert_equal(_set_why(unwritable, "s1", INSTALLED, 16), String(UNWRITABLE))
    assert_equal(len(unwritable.all()), 0)


# Proves: the groups' `Baselines` seam over a store lists the installed memory of each host that has a baseline (in the order of the
# hosts' ids), sets it keeping the rest of the baseline, and leaves a host with no baseline and no memory with none.
# Catches: a seam that lists hosts with no memory as having none, or one whose set drops the marks.
def test_the_seam_of_the_inventory_lists_the_installed_memory_of_each_host_with_a_baseline() raises:
    var store = MemoryBaselines()
    var seam = BaselinesOver[MemoryBaselines](store.copy())
    assert_equal(len(seam.installed_memories()), 0)
    seam.set_installed_memory("s2", INSTALLED, 16)
    seam.set_installed_memory("s1", gib(32), 2)
    seam.set_installed_memory("s3", 0, 0)
    assert_equal(len(store.all()), 2)
    var memories = seam.installed_memories()
    assert_equal(len(memories), 2)
    assert_equal(memories[0].host_id, "s1")
    assert_equal(memories[0].bytes, gib(32))
    assert_equal(memories[0].modules, 2)
    assert_equal(memories[1].host_id, "s2")
    assert_equal(memories[1].bytes, INSTALLED)
    assert_equal(memories[1].modules, 16)
    store.put("s2", two_open())
    seam.set_installed_memory("s2", gib(8), 1)
    var kept = store.get("s2").value().copy()
    assert_equal(kept.installed_memory_bytes, gib(8))
    assert_equal(kept.last, capacity(AFTER))
    assert_equal(len(kept.open), 2)


# Proves: the seam over a store that cannot be read or written fails with the store's reason, as a `BaselineError`.
# Catches: a seam that answers no installed memory for a store it could not read.
def test_a_seam_over_a_store_that_fails_fails_with_the_reason() raises:
    var unreadable = BaselinesOver[Broken](Broken(reads=True))
    var listed = String()
    try:
        _ = unreadable.installed_memories()
    except failure:
        listed = String(failure)
    assert_equal(listed, String(UNREADABLE))
    var read = String()
    try:
        unreadable.set_installed_memory("s1", INSTALLED, 16)
    except failure:
        read = String(failure)
    assert_equal(read, String(UNREADABLE))
    var unwritable = BaselinesOver[Broken](Broken(writes=True))
    var written = String()
    try:
        unwritable.set_installed_memory("s1", INSTALLED, 16)
    except failure:
        written = String(failure)
    assert_equal(written, String(UNWRITABLE))


def _rebaselined[
    L: HardwareLog, S: BaselineStore
](rig: GroupsRig, log: L, store: S, id: HostId) -> Optional[RebaselineError]:
    """The error a rebaseline of the host `id` is refused with; none when it is made."""
    try:
        _ = rebaseline_capacity(rig.c.core, FakeEnrolled(), log, store, id)
    except refused:
        return Optional[RebaselineError](refused^)
    return Optional[RebaselineError]()


def _ended(about: String, finding: String, component: String) raises -> Record:
    """The deassertion that ends the assertion `about`, as a rebaseline writes it in the boot `b1` at `NOW`."""
    var out = Record()
    out.event_id = digest_id("baseline-end", [about.copy()])
    out.host_id = "s1"
    out.time_unix = NOW
    out.observed_unix = NOW
    out.boot_id = "b1"
    out.component = component.copy()
    out.subject = finding.copy()
    out.severity = "info"
    out.state = "deasserted"
    out.source = "baseline"
    out.code = "capacity_short"
    out.message = "Capacity restored: " + finding
    out.about = about.copy()
    return out^


# Proves: a rebaseline of a host with no baseline, and of one whose last report is empty, is refused with `NO_BASELINE` and changes
# nothing.
# Catches: a rebaseline that confirms a host to nothing, which would then judge every report against an empty baseline.
def test_a_rebaseline_with_no_report_to_baseline_to_is_refused() raises:
    var rig = rig_at_now()
    var store = MemoryBaselines()
    var log = MemoryLog()
    assert_true(_rebaselined(rig, log, store, host("s1")).value() == RebaselineError.no_baseline())
    set_installed_memory(store, "s1", INSTALLED, 16)
    var before = store.get("s1").value().copy()
    assert_true(_rebaselined(rig, log, store, host("s1")).value() == RebaselineError.no_baseline())
    assert_true(store.get("s1").value() == before)
    assert_equal(len(host_records(log, host("s1"))), 0)


# Proves: a rebaseline makes the host's baseline its last report: the marks are the report's, the host is confirmed, each open
# assertion is ended by one `deasserted` record about it (info, source `baseline`, the coordinator's time), and the ids of the assertions
# ended come back oldest first; the report that was short is then judged as healthy, and a second rebaseline ends nothing and still
# succeeds.
# Catches: a rebaseline that leaves the alert up, ends them out of order, or leaves the marks high so that the host stays short.
def test_a_rebaseline_confirms_the_last_report_and_ends_the_open_assertions() raises:
    var rig = rig_at_now()
    var store = MemoryBaselines()
    var log = MemoryLog()
    store.put("s1", two_open())
    var ids = rebaseline_capacity(rig.c.core, FakeEnrolled(), log, store, host("s1"))
    assert_equal(ids, ["baseline:first", "baseline:second"])
    var want = two_open()
    want.confirmed = True
    want.high = capacity(AFTER)
    want.open = List[Open]()
    assert_true(store.get("s1").value() == want)
    var ended = host_records(log, host("s1"))
    assert_equal(len(ended), 2)
    var first = 0 if ended[0].about == "baseline:first" else 1
    assert_equal(ended[first], _ended("baseline:first", "memory", "memory"))
    assert_equal(ended[1 - first], _ended("baseline:second", "nvme1n1", "disk"))

    var again = rebaseline_capacity(rig.c.core, FakeEnrolled(), log, store, host("s1"))
    assert_equal(len(again), 0)
    assert_equal(len(host_records(log, host("s1"))), 2)
    judge_health(rig.c.core, FakeEnrolled(), log, store, host("s1"), health("b1", AFTER))
    assert_equal(len(host_records(log, host("s1"))), 2)


# Proves: a rebaseline that cannot read the baseline, cannot write the records of the ends, or cannot put the baseline, is refused with
# the reason as `STORE`, and the one that cannot write the records puts nothing.
# Catches: a baseline confirmed whose assertions were never ended in the log, and a failed store answered as having no baseline.
def test_a_rebaseline_that_cannot_read_or_write_is_refused_with_the_reason() raises:
    var rig = rig_at_now()
    var log = MemoryLog()
    assert_true(_rebaselined(rig, log, Broken(reads=True), host("s1")).value() == RebaselineError.store(String(UNREADABLE)))

    var unwritable = Broken(writes=True)
    unwritable.held.put("s1", two_open())
    assert_true(_rebaselined(rig, log, unwritable, host("s1")).value() == RebaselineError.store(String(UNWRITABLE)))

    var store = MemoryBaselines()
    store.put("s1", two_open())
    assert_true(_rebaselined(rig, Unwritable(), store, host("s1")).value() == RebaselineError.store(String(LOG_UNWRITABLE)))
    assert_true(store.get("s1").value() == two_open())


# Proves: the records a rebaseline writes are stamped with the coordinator's time when it is made, not the time of the report they end,
# and a refusal's words are the store's.
# Catches: a deassertion dated before the assertion it ends.
def test_a_rebaseline_ends_its_records_with_the_time_of_the_coordinator() raises:
    var rig = rig_at_now()
    rig.unix.set(NOW + 900)
    var store = MemoryBaselines()
    var log = MemoryLog()
    store.put("s1", two_open())
    _ = rebaseline_capacity(rig.c.core, FakeEnrolled(), log, store, host("s1"))
    var ended = host_records(log, host("s1"))
    assert_equal(len(ended), 2)
    assert_equal(ended[0].time_unix, NOW + 900)
    assert_equal(ended[0].observed_unix, NOW + 900)
    assert_equal(String(RebaselineError.store("the store is gone")), "the store is gone")
    assert_equal(String(RebaselineError.no_baseline()), "the host has no baseline to rebaseline to")


# Proves: a daemon's baseline becomes a capacity of its populated memory slots (a slot with no module is left out), its CPUs present
# (not those online), its disks with their serial digests, and the interfaces that have a carrier (one with a speed of 0 is left out).
# Catches: an empty slot or an interface with no carrier held as part of the capacity, which the marks would then hold as lost when it
# was never there.
def test_a_capacity_holds_the_populated_slots_and_the_interfaces_with_a_carrier() raises:
    var devices = List[MemoryDevice]()
    devices.append(MemoryDevice("DIMM A1", gib(4)))
    devices.append(MemoryDevice("DIMM A2", 0))
    var disks = List[BaselineDisk]()
    disks.append(BaselineDisk("nvme0n1", 100, 5))
    var nics = List[BaselineNic]()
    nics.append(BaselineNic("eno1", 1_000))
    nics.append(BaselineNic("eno2", 0))
    var said = Baseline(10, devices^, 2, 1, "off", disks^, nics^)
    var want = Capacity()
    want.mem_total_kib = 10
    want.memory_devices.append(Slot("DIMM A1", gib(4)))
    want.cpus_present = 2
    want.disks.append(Disk("nvme0n1", 100, 5))
    want.nics.append(Nic("eno1", 1_000))
    assert_equal(Capacity.of(said), want)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
