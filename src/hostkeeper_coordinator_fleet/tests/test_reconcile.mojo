# =============================================================================
# test_reconcile.mojo -- what a rollback writes: the marks, the desired state and the audit, and what survives a crash.
# =============================================================================
#
# The effects half of crates/hostkeeper-coordinator/src/rollback_tests.rs (its pure half is test_rollback.mojo's), which the
# Rust crate runs on a coordinator over the files of a directory with a rig of heartbeats. Here `reconcile` runs on a fleet
# state, an ops store and a desired store over fake backends, so each test is the Rust test of the same behaviour less its
# replies and status; the Rust tests themselves, over a coordinator answering heartbeats, are test_rollback_rig.mojo's, under
# these names:
#
#   - release_failures_past_the_threshold_roll_desired_back_and_mark_the_version_bad,
#   - a_crash_between_the_two_writes_is_completed_by_the_next_beat (a mark that cannot be written, the ops store over a backend
#     of its own: a write that fails in the desired store alone is the desired store's tests'),
#   - a_restart_after_the_mark_and_before_the_desired_write_finishes_the_rollback,
#   - a_standing_halt_stops_the_rollback, last_good_and_bad_survive_a_restart (the backend holds both marks),
#   - min_version_clears_last_good_on_the_coordinator, a_last_good_that_cannot_be_written_is_not_recorded,
#   - a_mark_that_cannot_be_written_stays_raised_and_the_rollback_waits,
#   - a_manual_service_records_nothing_and_creates_no_ops_file.
#
# Not here, the replies and the status of the coordinator (the decision's and the convergence's tests hold them, and
# test_rollback_rig.mojo asserts them over a coordinator): a_marked_version_is_held_in_the_status_and_ordered_to_nobody,
# a_manual_service_stays_blocked_on_the_failed_version, an_automatic_service_with_no_last_good_stays_blocked.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Class, Health, Heartbeat, Outcome, Phase, UpdateResult, Version

from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import OpsStore, ops_on_fake

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.testing import LEGACY, beat, id, role, version

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.reconcile import reconcile
from hostkeeper_coordinator_fleet.testing_rollback import picked

comptime AUTO: StaticString = 'rollback = "automatic"'
comptime NOW = 2000


def _def(extra: String) raises -> ServiceDef:
    var text = String('[[service]]\nname = "kbf"\n', extra, '\nroles = ["daemon"]\n')
    return Services.parse(text).get(String(LEGACY)).value().copy()


def _desired(text: String) raises -> StoreDesired:
    return StoreDesired.parse(String('{"version":"', text, '","min_up":{"storage":0,"frontend":0}}'))


def _failed_beat() raises -> Heartbeat:
    var b = beat("1.0")
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.phase = Optional[Phase](Phase.AFTER_COMMIT)
    report.class_ = Optional[Class](Class.RELEASE)
    b.last_update = Optional[UpdateResult](report^)
    return b^


def _farm(failed_count: Int, now: Int = NOW) raises -> FleetState:
    """Six daemons at 1.0 heard at `now`, the first `failed_count` of which failed a release of 2.0."""
    var state = FleetState(0, QUIET_START)
    for i in range(6):
        var b = beat("1.0")
        if i < failed_count:
            b = _failed_beat()
        state.record_in(String(LEGACY), id(String("d", i)), role("daemon"), b^, now)
    picked(state, ["1.0", "2.0"])
    return state^


def _good(state: OpsState) raises -> OpsState:
    var held = state.copy()
    var marks = ServiceOps()
    marks.last_good = Optional[Version](version("1.0"))
    _ = held.services.insert(String(LEGACY), marks^)
    return held^


def _marks(ops: OpsStore[Fake]) -> ServiceOps:
    return ops.marks(String(LEGACY))


def _wanted(store: DesiredStore[Fake]) -> String:
    return store.get(String(LEGACY)).value().version.as_str()


# Proves: two hosts of six failing a release after the commit put the desired state back to the last good version, mark the
# failed version bad, both in the backend, with a `mark_bad` line by the coordinator for the service; one failure alone does
# nothing, and the failures that stay in the hosts' last updates mark nothing again.
# Catches: a rollback that is not written, a mark written twice, or one failure that rolls a service back.
def test_failures_past_the_threshold_roll_desired_back_and_mark_the_version_bad() raises:
    """Failures past the threshold roll desired back and mark the version bad."""
    var fake = Fake()
    var ops = ops_on_fake(fake, _good(OpsState()))
    var store = DesiredStore[Fake].open(fake.copy())
    store.set(String(LEGACY), _desired("2.0"))
    var automatic = _def(AUTO)
    var state = _farm(1)
    reconcile(automatic, ops, store, state, NOW)
    assert_equal(_wanted(store), "2.0")
    assert_equal(len(_marks(ops).bad), 0)
    state = _farm(2)
    reconcile(automatic, ops, store, state, NOW)
    assert_equal(_wanted(store), "1.0")
    assert_equal(len(_marks(ops).bad), 1)
    assert_equal(_marks(ops).bad[0], version("2.0"))
    assert_equal(len(fake.ops().services.get(String(LEGACY)).value().bad), 1)
    assert_equal(fake.ops().services.get(String(LEGACY)).value().last_good.value(), version("1.0"))
    var lines = fake.audit()
    assert_equal(len(lines), 1)
    assert_equal(lines[0].action, "mark_bad")
    assert_equal(lines[0].by, "coordinator")
    assert_equal(lines[0].detail.service.value(), "kbf")
    assert_equal(lines[0].detail.reason.value(), "2.0 failed its release on enough hosts")
    reconcile(automatic, ops, store, state, NOW)
    assert_equal(_wanted(store), "1.0")
    assert_equal(len(_marks(ops).bad), 1)


# Proves: a mark that cannot be written stays raised in memory, so the version is not ordered, and the desired state is left
# for the next beat: the rollback is not made on the beat whose write failed, and the next beat, once the write works,
# finishes it.
# Catches: a rollback made over a mark that was not kept, or a mark lost with the failed write.
def test_a_mark_that_cannot_be_written_stays_raised_and_the_rollback_waits() raises:
    """A mark that cannot be written stays raised and the rollback waits."""
    var ops_fake = Fake()
    var ops = ops_on_fake(ops_fake, _good(OpsState()))
    var desired_fake = Fake()
    var store = DesiredStore[Fake].open(desired_fake.copy())
    store.set(String(LEGACY), _desired("2.0"))
    var state = _farm(2)
    ops_fake.fail()
    reconcile(_def(AUTO), ops, store, state, NOW)
    assert_equal(len(_marks(ops).bad), 1)
    assert_equal(_wanted(store), "2.0")
    assert_false(Bool(ops_fake.ops().services.get(String(LEGACY))))
    ops_fake.heal()
    reconcile(_def(AUTO), ops, store, state, NOW)
    assert_equal(_wanted(store), "1.0")


# Proves: the file says 2.0 is bad and the desired state still wants it (a stop between the two writes): the first beat finishes
# the rollback, writing the desired state alone.
# Catches: a mark written again, or a desired state left on a version marked bad.
def test_a_restart_after_the_mark_and_before_the_desired_write_finishes_the_rollback() raises:
    """A restart after the mark and before the desired write finishes the rollback."""
    var fake = Fake()
    var seeded = OpsState()
    var marks = ServiceOps()
    marks.last_good = Optional[Version](version("1.0"))
    marks.bad.append(version("2.0"))
    _ = seeded.services.insert(String(LEGACY), marks^)
    var ops = ops_on_fake(fake, seeded^)
    var store = DesiredStore[Fake].open(fake.copy())
    store.set(String(LEGACY), _desired("2.0"))
    var state = _farm(0)
    reconcile(_def(AUTO), ops, store, state, NOW)
    assert_equal(_wanted(store), "1.0")
    assert_equal(len(fake.audit()), 0)
    assert_equal(len(_marks(ops).bad), 1)


# Proves: a standing halt stops the rollback: the failures do not move the desired state and mark nothing.
# Catches: a halted service rolled back.
def test_a_standing_halt_stops_the_rollback() raises:
    """A standing halt stops the rollback."""
    var fake = Fake()
    var seeded = OpsState()
    var marks = ServiceOps()
    marks.last_good = Optional[Version](version("1.0"))
    marks.halt = Optional[Halt](Halt(String("d1"), String("tainted"), version("2.0"), Optional[UpdateResult](), HaltOrigin.HOOK))
    _ = seeded.services.insert(String(LEGACY), marks^)
    var ops = ops_on_fake(fake, seeded^)
    var store = DesiredStore[Fake].open(fake.copy())
    store.set(String(LEGACY), _desired("2.0"))
    var state = _farm(2)
    reconcile(_def(AUTO), ops, store, state, NOW)
    assert_equal(_wanted(store), "2.0")
    assert_equal(len(_marks(ops).bad), 0)


# Proves: the last good version is recorded on the beat that finds the farm converged and baked, in the backend with a
# `last_good` line; a write that fails records nothing, and a manual service records nothing and writes nothing at all.
# Catches: a last good version recorded in memory only, or kept for a write that failed, or a manual service's file touched.
def test_last_good_is_recorded_when_converged_and_a_failed_write_records_nothing() raises:
    """Last good is recorded when converged and a failed write records nothing."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var store = DesiredStore[Fake].open(fake.copy())
    store.set(String(LEGACY), _desired("1.0"))
    var state = _farm(0)
    fake.fail()
    reconcile(_def(AUTO), ops, store, state, NOW)
    assert_false(Bool(_marks(ops).last_good))
    fake.heal()
    var commits = fake.commits()
    reconcile(_def(AUTO), ops, store, state, NOW)
    assert_equal(_marks(ops).last_good.value(), version("1.0"))
    assert_equal(fake.ops().services.get(String(LEGACY)).value().last_good.value(), version("1.0"))
    assert_equal(fake.audit()[len(fake.audit()) - 1].action, "last_good")
    var manual_fake = Fake()
    var manual = ops_on_fake(manual_fake, OpsState())
    var manual_store = DesiredStore[Fake].open(manual_fake.copy())
    manual_store.set(String(LEGACY), _desired("1.0"))
    var before = manual_fake.commits()
    var again = _farm(0)
    reconcile(_def(""), manual, manual_store, again, NOW)
    assert_equal(manual_fake.commits(), before)
    assert_equal(len(manual_fake.audit()), 0)
    assert_true(commits > 0)


# Proves: a desired state set to `min_version` forgets the last good version, in the backend too, with a `clear_last_good`
# line, and a failure at it is not rolled back or marked.
# Catches: a last good version below the floor kept as a rollback target.
def test_min_version_clears_last_good_and_a_failure_at_it_is_not_rolled_back() raises:
    """The min version clears last good and a failure at it is not rolled back."""
    var fake = Fake()
    var ops = ops_on_fake(fake, _good(OpsState()))
    var store = DesiredStore[Fake].open(fake.copy())
    store.set(String(LEGACY), _desired("2.0"))
    var floored = _def(String(AUTO, '\nmin_version = "2.0"'))
    var state = _farm(0)
    reconcile(floored, ops, store, state, NOW)
    assert_false(Bool(_marks(ops).last_good))
    assert_false(Bool(fake.ops().services.get(String(LEGACY)).value().last_good))
    assert_equal(fake.audit()[0].action, "clear_last_good")
    var failing = _farm(2)
    reconcile(floored, ops, store, failing, NOW)
    assert_equal(_wanted(store), "2.0")
    assert_equal(len(_marks(ops).bad), 0)


# Proves: a last good version below the floor is not a rollback target: the failed version is marked bad and the desired
# state is left where it is.
# Catches: a service rolled back below its floor.
def test_a_last_good_below_the_floor_is_not_a_rollback_target() raises:
    """A last good below the floor is not a rollback target."""
    var fake = Fake()
    var ops = ops_on_fake(fake, _good(OpsState()))
    var store = DesiredStore[Fake].open(fake.copy())
    store.set(String(LEGACY), _desired("2.0"))
    var state = _farm(2)
    reconcile(_def(String(AUTO, '\nmin_version = "1.5"')), ops, store, state, NOW)
    assert_equal(len(_marks(ops).bad), 1)
    assert_equal(_wanted(store), "2.0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
