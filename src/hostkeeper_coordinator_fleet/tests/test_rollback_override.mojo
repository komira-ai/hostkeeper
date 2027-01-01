# =============================================================================
# test_rollback_override.mojo -- the floor `min_version` sets under a rollback, and the failures an override acknowledged.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/rollback_override_tests.rs. Ported as `test_<rust_name>`:
# setting_min_version_clears_last_good, a_last_good_below_min_version_is_never_the_rollback_target,
# min_version_is_compared_by_number_and_not_by_text, an_acked_failure_does_not_count_and_a_stale_ack_is_dropped,
# an_ack_matches_the_whole_report_and_not_one_of_the_same_target, a_min_version_that_is_the_same_release_by_number_is_the_floor.
#
# Ported at the function level (the Rust tests run a rig of heartbeats over files), under descriptive names:
# a_new_failure_after_the_override_counts_again and a_new_failure_at_the_same_target_with_another_class_or_phase_counts_again
# (both asserted by test_a_new_failure_after_the_override_counts_again: `plan` over the acks an override leaves),
# an_ack_drops_when_the_host_reports_something_else (`reconcile` drops the ack in the backend too) and
# an_ack_drops_when_the_host_is_next_ordered (`release_ack` in test_acks.mojo:
# test_an_ack_is_released_before_the_host_is_ordered_and_stands_when_it_cannot_be).
#
# Ported in test_rollback_override_rig.mojo, over a coordinator answering heartbeats:
# an_order_is_not_sent_when_its_ack_cannot_be_dropped and a_blocked_ack_drop_holds_the_order_across_a_restart.
#
# Not ported here: an_ops_file_without_failure_acked_loads_and_is_written_back_without_it (the store's own file tests).
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_wire import Class, Outcome, Phase, Token, UpdateResult, Version

from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.halts import FailureAck
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import ops_on_fake

from hostkeeper_decide.testing import LEGACY, beat, desired, id, role, version

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.reconcile import changes_text, reconcile
from hostkeeper_coordinator_fleet.testing_rollback import (
    planned,
    AUTO,
    NOW,
    ROLLED_BACK,
    def_of,
    failure,
    farm,
    good,
    plan_for,
    release,
    started,
)


def _ack_of(node: String, phase: Optional[Phase], class_: Optional[Class], target: String) raises -> FailureAck:
    """The ack of the failure `node` reported: the whole report."""
    var report = UpdateResult(version(target), Outcome.FAILED)
    report.phase = phase
    report.class_ = class_
    return FailureAck(node.copy(), report^)


def _ack(node: String, target: String) raises -> FailureAck:
    """The ack of a failure after the commit that the release is blamed for."""
    return _ack_of(node, Optional[Phase](Phase.AFTER_COMMIT), Optional[Class](Class.RELEASE), target)


def _last_good(text: String) raises -> ServiceOps:
    var marks = ServiceOps()
    marks.last_good = Optional[Version](version(text))
    return marks^


def _acked(acks: List[FailureAck]) raises -> ServiceOps:
    var marks = good()
    marks.failure_acked = acks.copy()
    return marks^


def _two(a: FailureAck, b: FailureAck) -> List[FailureAck]:
    var out = List[FailureAck]()
    out.append(a.copy())
    out.append(b.copy())
    return out^


# Proves: setting the desired state to `min_version` forgets the last good version (the version before the first release with
# hooks is no rollback target) and a failure at it rolls nothing back; any other desired version leaves it alone; and once the
# farm has converged on `min_version` that version is recorded as last good.
# Catches: a last good version below the floor kept as a rollback target, or a floor that ignores a desired version above it.
def test_setting_min_version_clears_last_good() raises:
    """Setting min_version clears last good."""
    var shape = release()
    var floored = def_of(String(AUTO, '\nmin_version = "2.0"'))
    var fleet = farm(6, 0, shape[0], shape[1])
    assert_equal(plan_for(floored, good(), fleet), "ClearLastGood")
    assert_equal(plan_for(floored, ServiceOps(), fleet), "")
    assert_equal(plan_for(floored, good(), farm(6, 6, shape[0], shape[1])), "ClearLastGood")
    assert_equal(changes_text(planned(floored, desired("3.0", 0, 0), good(), farm(6, 0, shape[0], shape[1]), OpsState(), NOW)), "")
    var at_two = started()
    for i in range(6):
        at_two.record_in(String(LEGACY), id(String("d", i + 1)), role("daemon"), beat("2.0"), NOW)
    assert_equal(plan_for(floored, good(), at_two), "LastGood(2.0)")


# Proves: a last good version below `min_version` is no rollback target, even with the desired version above the floor: the
# failed version is marked bad and the desired state stays; at the floor it is a target, and a version already marked is not
# marked twice.
# Catches: a service rolled back below its floor.
def test_a_last_good_below_min_version_is_never_the_rollback_target() raises:
    """A last good below min_version is never the rollback target."""
    var shape = release()
    var floored = def_of(String(AUTO, '\nmin_version = "1.5"'))
    var fleet = farm(6, 2, shape[0], shape[1])
    assert_equal(plan_for(floored, _last_good("1.0"), fleet), "MarkBad(2.0)")
    assert_equal(plan_for(floored, _last_good("1.5"), fleet), "MarkBad(2.0); RollBackTo(1.5)")
    assert_equal(plan_for(floored, _last_good("1.9"), fleet), "MarkBad(2.0); RollBackTo(1.9)")
    var marked = _last_good("1.0")
    marked.bad.append(version("2.0"))
    assert_equal(plan_for(floored, marked, fleet), "")
    assert_equal(plan_for(floored, _last_good("1.0"), farm(6, 1, shape[0], shape[1])), "")


# Proves: the floor compares the numbers of the version, not its text: 0.1.9 is below 0.1.10 and a build suffix does not
# matter.
# Catches: a floor compared as text.
def test_min_version_is_compared_by_number_and_not_by_text() raises:
    """The min_version is compared by number and not by text."""
    var shape = release()
    var floored = def_of(String(AUTO, '\nmin_version = "0.1.10"'))
    var fleet = farm(6, 2, shape[0], shape[1])
    assert_equal(plan_for(floored, _last_good("0.1.9+g0123456789ab-7"), fleet), "MarkBad(2.0)")
    assert_equal(
        plan_for(floored, _last_good("0.1.10+g0123456789ab-8"), fleet),
        "MarkBad(2.0); RollBackTo(0.1.10+g0123456789ab-8)",
    )
    assert_equal(plan_for(floored, _last_good("0.2"), fleet), "MarkBad(2.0); RollBackTo(0.2)")


# Proves: failure reports an operator override acked do not count: with two of six acked, two more failures are needed and one
# is not enough; an ack that no longer matches its host's report is dropped by the plan.
# Catches: an acked failure counted again, or an ack that outlives the report it was for.
def test_an_acked_failure_does_not_count_and_a_stale_ack_is_dropped() raises:
    """An acked failure does not count and a stale ack is dropped."""
    var shape = release()
    var acked = _acked(_two(_ack("d0", "2.0"), _ack("d1", "2.0")))
    var automatic = def_of(AUTO)
    assert_equal(plan_for(automatic, acked, farm(6, 2, shape[0], shape[1])), "")
    assert_equal(plan_for(automatic, acked, farm(6, 3, shape[0], shape[1])), "")
    assert_equal(plan_for(automatic, acked, farm(6, 4, shape[0], shape[1])), ROLLED_BACK)
    var state = started()
    state.record_in(String(LEGACY), id("d0"), role("daemon"), beat("1.0"), NOW)
    state.record_in(String(LEGACY), id("d1"), role("daemon"), failure(shape[0], shape[1], "2.0"), NOW)
    var stale = good()
    stale.failure_acked.append(_ack("d0", "2.0"))
    stale.failure_acked.append(_ack("d1", "2.0"))
    stale.failure_acked.append(_ack("d9", "2.0"))
    assert_equal(plan_for(automatic, stale, state), "DropAck(d0)")


# Proves: after an override of 2.0 the acked failures do not count and failures of hosts that had not failed count as before:
# one new one beside the two acked is below the threshold, two are at it; and a host that fails again at the same target with
# another class or phase has made a different report, which counts at once.
# Catches: a new failure hidden by the ack of an older one.
def test_a_new_failure_after_the_override_counts_again() raises:
    """A new failure after the override counts again."""
    var shape = release()
    var automatic = def_of(AUTO)
    var acks = _two(_ack("d1", "2.0"), _ack_of("d2", Optional[Phase](Phase.GATE_RELEASE), Optional[Class](), "2.0"))
    var marks = _acked(acks)
    var state = started()
    for i in range(6):
        var b = beat("1.0")
        if i == 1 or i == 3:
            b = failure(shape[0], shape[1], "2.0")
        elif i == 2:
            b = failure(Optional[Phase](Phase.GATE_RELEASE), Optional[Class](), "2.0")
        state.record_in(String(LEGACY), id(String("d", i)), role("daemon"), b^, NOW)
    assert_equal(plan_for(automatic, marks, state), "")
    state.record_in(String(LEGACY), id("d4"), role("daemon"), failure(Optional[Phase](Phase.AFTER_COMMIT), Optional[Class](), "2.0"), NOW)
    assert_equal(plan_for(automatic, marks, state), ROLLED_BACK)
    var again = started()
    for i in range(6):
        var b = beat("1.0")
        if i == 1:
            b = failure(Optional[Phase](Phase.AFTER_COMMIT), Optional[Class](), "2.0")
        elif i == 2:
            b = failure(shape[0], shape[1], "2.0")
        again.record_in(String(LEGACY), id(String("d", i)), role("daemon"), b^, NOW)
    assert_equal(plan_for(automatic, marks, again), "DropAck(d1); DropAck(d2); MarkBad(2.0); RollBackTo(1.0)")


# Proves: an ack matches one whole report: with the reports of four hosts the same as before, the two whose acks are for exactly
# that report stay hidden, and the two whose acks are for a report of another reason count, and their stale acks are dropped.
# Catches: an ack that hides any report of the same target.
def test_an_ack_matches_the_whole_report_and_not_one_of_the_same_target() raises:
    """An ack matches the whole report and not one of the same target."""
    var shape = release()
    var automatic = def_of(AUTO)
    var fleet = farm(6, 4, shape[0], shape[1])
    var other = _ack("d2", "2.0")
    other.report.reason = Token.parse("disk")
    var another = _ack("d3", "2.0")
    another.report.reason = Token.parse("net")
    var acks = List[FailureAck]()
    acks.append(_ack("d0", "2.0"))
    acks.append(_ack("d1", "2.0"))
    acks.append(other^)
    acks.append(another^)
    assert_equal(plan_for(automatic, _acked(acks), fleet), "DropAck(d2); DropAck(d3); MarkBad(2.0); RollBackTo(1.0)")


# Proves: a host that reports anything but the failure it was acked for loses the ack in the ops file too; when it fails again
# that counts.
# Catches: an ack kept in the file for a host that reports something else.
def test_an_ack_drops_when_the_host_reports_something_else() raises:
    """An ack drops when the host reports something else."""
    var fake = Fake()
    var seeded = OpsState()
    var marks = _last_good("1.0")
    marks.failure_acked = _two(_ack("d1", "2.0"), _ack_of("d2", Optional[Phase](Phase.GATE_RELEASE), Optional[Class](), "2.0"))
    _ = seeded.services.insert(String(LEGACY), marks^)
    var ops = ops_on_fake(fake, seeded^)
    var store = DesiredStore[Fake].open(fake.copy())
    store.set(String(LEGACY), StoreDesired.parse('{"version":"2.0","min_up":{"storage":0,"frontend":0}}'))
    var state = farm(6, 0, Optional[Phase](), Optional[Class]())
    reconcile(def_of(AUTO), ops, store, state, NOW)
    assert_equal(len(ops.marks(String(LEGACY)).failure_acked), 0)
    assert_equal(len(fake.ops().services.get(String(LEGACY)).value().failure_acked), 0)
    assert_equal(store.get(String(LEGACY)).value().version.as_str(), "2.0")


# Proves: a `min_version` and a desired version that are the same release by number (the desired one has a build suffix) are
# the same for the floor: the last good version is forgotten.
# Catches: a floor that a build suffix steps over.
def test_a_min_version_that_is_the_same_release_by_number_is_the_floor() raises:
    """A min_version that is the same release by number is the floor."""
    var shape = release()
    var floored = def_of(String(AUTO, '\nmin_version = "0.1.10"'))
    assert_equal(
        changes_text(planned(floored, desired("0.1.10+gabc-8", 0, 0), _last_good("0.9"), farm(6, 0, shape[0], shape[1]), OpsState(), NOW)),
        "ClearLastGood",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
