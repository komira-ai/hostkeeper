# =============================================================================
# test_maintenance_xcode_calls.mojo -- a run of `probe` that names an Xcode archive, at `Maintenance.Schedule`, `Get` and `List`
# (maintenance_schedule.mojo, maintenance_service.mojo, maintenance_xcode.mojo).
# =============================================================================
#
# Ports the `Schedule` halves of crates/hostkeeper-coordinator/src/maintenance_xcode_check_tests.rs:
# an_archive_that_is_not_a_held_sha256_of_a_run_of_probe_alone_is_invalid, an_archive_is_store_failed_while_the_store_cannot_be_read,
# a_run_with_an_archive_holds_only_hosts_of_groups_that_keep_xcode and the_run_shows_its_archive_in_every_answer.
# Not ported here: an_archive_is_invalid_on_a_coordinator_without_an_xcode_store (the no-store answer is `require_archive`'s, pinned by
# test_maintenance_xcode_check.mojo; the rig's farm always has a store); the order tests of the file (probe turn orders) are
# test_decide_maintenance_order.mojo's (step M2).
# Differences: the group that keeps no Xcode is `bare`, of batch 1 with no `xcode_keep`; the store's directory is moved away and back
# with `RealFs.rename`; a host is a Mac heard by a heartbeat that lists `probe` on demand.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MacUpdateFacts, MaintenanceKind, MaintenanceReport
from hostkeeper_proto.operator_maintenance import MaintenanceHostStep, MaintenanceRefusal, ScheduleMaintenanceRequest

from hostkeeper_coordinator_store.maintenance_runs import Kind

from hostkeeper_wire import Platform

from hostkeeper_coordinator_xcode.xcode_fs import RealFs

from hostkeeper_coordinator_groups.testing_host_groups import SELF

from hostkeeper_coordinator_maintenance.testing import clean_mac, mac_report
from hostkeeper_coordinator_maintenance.testing_calls import (
    FIRST,
    GROUP,
    MaintRig,
    asking,
    batch_policy,
    hosts_request,
    ids,
    schedule_refusal,
)

comptime _R = MaintenanceRefusal
comptime MAC = "m1"
comptime BARE = "bare"


def _probe_report() -> MaintenanceReport:
    """A report of a Mac whose daemon lists `probe` on demand, with nothing due."""
    var out = mac_report(Optional[MacUpdateFacts](clean_mac()))
    out.on_demand.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_PROBE))
    return out^


def _probe_of(names: List[String], sha256: String) -> ScheduleMaintenanceRequest:
    """A confirmed `Schedule` of `probe` alone for `names`, naming the archive `sha256` (empty: none), which may take a last host."""
    var request = hosts_request(names)
    request.kinds.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_PROBE))
    request.xcode_sha256 = sha256.copy()
    request.take_last_host = True
    return request^


def _farm() raises -> MaintRig:
    """The group `GROUP` (keeping one Xcode) holding the Mac `m1`, and the group `bare` (keeping none) holding the Mac `b1`, each
    heard to list `probe` on demand."""
    var rig = MaintRig()
    rig.put_group(GROUP, batch_policy(1, 0, keep=1))
    rig.put_group(BARE, batch_policy(1, 0))
    rig.member(GROUP, MAC)
    rig.member(BARE, "b1")
    rig.hear_report(MAC, True, _probe_report(), Platform.DARWIN_ARM64)
    rig.hear_report("b1", True, _probe_report(), Platform.DARWIN_ARM64)
    return rig^


def _with(sha256: String, named: List[Int]) -> ScheduleMaintenanceRequest:
    var request = _probe_of(ids(MAC), sha256)
    request.kinds = List[MaintenanceKind]()
    for i in range(len(named)):
        request.kinds.append(MaintenanceKind(named[i]))
    return request^


# Proves: a `Schedule` that names an archive is `invalid_request` when the text is not 64 lower-case hex characters (upper case, too
# short, too long, not hex), when the kinds are not exactly `probe` (none, another kind, `probe` with another), and when the store
# does not hold an archive of that SHA-256; each leaves the state and the audit as they were, and the same request naming the held
# archive is taken.
# Catches: a run that stores an archive name no daemon can fetch, or one that rides on a run of updates, whose hosts would be ordered
# an archive to check.
def test_an_archive_that_is_not_a_held_sha256_of_a_run_of_probe_alone_is_invalid() raises:
    var rig = _farm()
    var held = rig.farm.add("27.2", "27B52").sha256.copy()
    var before = rig.snapshot()
    var probe = List[Int]()
    probe.append(MaintenanceKind.MAINTENANCE_KIND_PROBE)
    var none = List[Int]()
    var linux = List[Int]()
    linux.append(MaintenanceKind.MAINTENANCE_KIND_LINUX)
    var both = List[Int]()
    both.append(MaintenanceKind.MAINTENANCE_KIND_PROBE)
    both.append(MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(held.byte_length(), 64)
    assert_equal(schedule_refusal(rig, _with(held.upper(), probe)), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_equal(schedule_refusal(rig, _with(String(held[byte=0:63]), probe)), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_equal(schedule_refusal(rig, _with(held + "0", probe)), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_equal(schedule_refusal(rig, _with("g" * 64, probe)), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_equal(schedule_refusal(rig, _with(held, none)), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_equal(schedule_refusal(rig, _with(held, linux)), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_equal(schedule_refusal(rig, _with(held, both)), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_equal(schedule_refusal(rig, _with("f" * 64, probe)), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_true(rig.snapshot().same(before))
    _ = rig.schedule(_with(held, probe))


# Proves: a `Schedule` that names an archive while the store's directory cannot be read is `store_failed` and stores nothing, and,
# once the directory is back, is taken.
# Catches: a store fault answered as a missing archive (`invalid_request`, which sends the operator to upload what is already there),
# or a run stored without the check being possible.
def test_an_archive_is_store_failed_while_the_store_cannot_be_read() raises:
    var rig = _farm()
    var held = rig.farm.add("27.2", "27B52").sha256.copy()
    var before = rig.snapshot()
    var away = rig.farm.dir + "-away"
    var fs = RealFs()
    fs.rename(rig.farm.dir, away)
    assert_equal(schedule_refusal(rig, _probe_of(ids(MAC), held)), _R.MAINTENANCE_REFUSAL_STORE_FAILED)
    assert_true(rig.snapshot().same(before))
    fs.rename(away, rig.farm.dir)
    _ = rig.schedule(_probe_of(ids(MAC), held))


# Proves: a run that names an archive holds a host of a group that keeps Xcode, waiting with the kind `probe`, and leaves out a host of
# a group that keeps none, as one that does not list `probe`; with such a host alone it is `nothing_due`, and stores nothing. A run
# without an archive still holds the host of the group that keeps none.
# Catches: a probe turn ordered to a host the store refuses (its `GET` answers 403), which would drain the host for a fetch that cannot
# happen.
def test_a_run_with_an_archive_holds_only_hosts_of_groups_that_keep_xcode() raises:
    var rig = _farm()
    var held = rig.farm.add("27.2", "27B52").sha256.copy()
    var before = rig.snapshot()
    assert_equal(schedule_refusal(rig, _probe_of(ids("b1"), held)), _R.MAINTENANCE_REFUSAL_NOTHING_DUE)
    assert_true(rig.snapshot().same(before))

    var answer = rig.schedule(_probe_of(ids(MAC, "b1"), held))

    assert_equal(len(answer.hosts), 1)
    assert_equal(answer.hosts[0].host_id, MAC)
    assert_equal(len(answer.hosts[0].kinds), 1)
    assert_equal(answer.hosts[0].kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_PROBE)
    assert_equal(answer.hosts[0].step.value, MaintenanceHostStep.MAINTENANCE_HOST_STEP_WAITING)
    var stored = rig.runs()
    assert_equal(len(stored[0].hosts), 1)
    assert_equal(stored[0].hosts[0].host_id, MAC)
    assert_equal(len(stored[0].kinds), 1)
    assert_true(stored[0].kinds[0] == Kind.PROBE)

    var plain = rig.schedule(_probe_of(ids("b1"), ""))
    assert_equal(len(plain.hosts), 1)
    assert_equal(plain.hosts[0].host_id, "b1")


# Proves: the run's `xcode_sha256` is in the answer of a `Schedule` with `confirm` and, as it would be, without it (which stores
# nothing), is stored with the run, and is shown by `Get` and by `List`; a run without an archive shows it empty.
# Catches: an archive that the operator cannot read back from the run, so that nothing says what a probe run checked.
def test_the_run_shows_its_archive_in_every_answer() raises:
    var rig = _farm()
    var held = rig.farm.add("27.2", "27B52").sha256.copy()
    var dry = asking(_probe_of(ids(MAC), held))
    var before = rig.snapshot()
    var answer = rig.schedule(dry^)
    assert_equal(answer.run.value().xcode_sha256, held)
    assert_true(rig.snapshot().same(before))

    answer = rig.schedule(_probe_of(ids(MAC), held))
    assert_equal(answer.run.value().id, FIRST)
    assert_equal(answer.run.value().xcode_sha256, held)
    assert_equal(rig.runs()[0].xcode_sha256, held)
    assert_equal(rig.get(FIRST).run.value().xcode_sha256, held)
    var listed = rig.list(List[Int](), 0)
    assert_equal(len(listed), 1)
    assert_equal(listed[0].xcode_sha256, held)

    var runs = rig.runs()
    runs[0].xcode_sha256 = String()
    rig.store_runs(runs^)
    assert_equal(rig.get(FIRST).run.value().xcode_sha256, "")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
