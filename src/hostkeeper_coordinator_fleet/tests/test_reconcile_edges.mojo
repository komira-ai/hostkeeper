# =============================================================================
# test_reconcile_edges.mojo -- the canary of a rollback, the changes that cannot be written, and a rollback in a host group.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/state_safety_rollout_tests.rs, its canary half
# (a_canary_release_failure_meets_the_rollback_threshold_and_alerts, a_non_canary_failure_does_not), as the plan the first asks
# for and the failed canary `reconcile` notes in the fleet (the alert is the observer's, a later unit's), and adds tests of
# `apply` and of `reconcile` for a service made for a host group, which the Rust crate runs through its rig.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Version

from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.host_groups import GroupDesired, GroupName, HostGroup
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import ops_on_fake
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.settings import FailedHosts, GroupName as DecideGroup, GroupScope, Rollback
from hostkeeper_decide.testing import LEGACY, beat, id, role, version

from hostkeeper_coordinator_fleet.desired_groups import group_desired, of_def
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.reconcile import Change, apply, reconcile
from hostkeeper_coordinator_fleet.testing_halts import web_services
from hostkeeper_coordinator_fleet.testing_rollback import (
    AUTO,
    NOW,
    def_of,
    failure,
    farm,
    good,
    picked,
    plan_for,
    release,
    started,
)

comptime CANARY: StaticString = 'rollback = "automatic"\ncanary = { count = 1 }'
comptime CANARY_ROLLED_BACK: StaticString = "CanaryFailed(d0, 2.0); MarkBad(2.0); RollBackTo(1.0)"


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


# Proves: one release failure while the canary gate is closed meets the rollback threshold: the plan names the canary that
# failed, marks the version bad and rolls back.
# Catches: a canary outvoted by the minimum of hosts (a service whose only canary fails is left on the bad version).
def test_a_canary_release_failure_meets_the_rollback_threshold() raises:
    """A canary release failure meets the rollback threshold."""
    var shape = release()
    assert_equal(plan_for(def_of(CANARY), good(), farm(1, 1, shape[0], shape[1])), CANARY_ROLLED_BACK)
    assert_equal(plan_for(def_of(CANARY), good(), farm(6, 1, shape[0], shape[1])), CANARY_ROLLED_BACK)


# Proves: a failure after the canary has baked at the desired version is no canary's, and one failure is below the threshold; a
# service with no canary needs the minimum of hosts failing; and a host of a role the service does not cover does not bake
# the canary, so the failure of the host that does is still the canary's.
# Catches: every failure taken for a canary's, or a host outside the service counted as its canary.
def test_a_failure_after_the_canary_baked_is_not_a_canary_failure() raises:
    """A failure after the canary baked is not a canary failure."""
    var shape = release()
    var baked = started()
    baked.record_in(String(LEGACY), id("d0"), role("daemon"), beat("2.0"), NOW)
    baked.record_in(String(LEGACY), id("d1"), role("daemon"), failure(shape[0], shape[1], "2.0"), NOW)
    assert_equal(plan_for(def_of(CANARY), good(), baked), "")
    assert_equal(plan_for(def_of(AUTO), good(), farm(1, 1, shape[0], shape[1])), "")
    var outside = started()
    outside.record_in(String(LEGACY), id("s1"), role("storage"), beat("2.0"), NOW)
    outside.record_in(String(LEGACY), id("d0"), role("daemon"), failure(shape[0], shape[1], "2.0"), NOW)
    assert_equal(plan_for(def_of(CANARY), good(), outside), CANARY_ROLLED_BACK)


def _desired(text: String) raises -> StoreDesired:
    return StoreDesired.parse(String('{"version":"', text, '","min_up":{"storage":0,"frontend":0}}'))


def _failed_farm(failed_count: Int) raises -> FleetState:
    """Six daemons at 1.0 heard at 2000, the first `failed_count` of which failed a release of 2.0."""
    var shape = release()
    var state = farm(6, failed_count, shape[0], shape[1])
    picked(state, _strings("1.0", "2.0"))
    return state^


# Proves: the beat that rolls a canary service back notes in the fleet the canary that failed the release, for the version
# that failed, besides the marks and the desired state.
# Catches: a canary failure that rolls back and leaves no word of which canary it was (the alert would have nothing to name).
def test_a_rollback_notes_the_canary_that_failed_the_release() raises:
    """A rollback notes the canary that failed the release."""
    var fake = Fake()
    var seeded = OpsState()
    _ = seeded.services.insert(String(LEGACY), good())
    var ops = ops_on_fake(fake, seeded^)
    var store = DesiredStore[Fake].open(Fake())
    store.set(String(LEGACY), _desired("2.0"))
    var state = _failed_farm(1)
    reconcile(def_of(CANARY), ops, store, state, NOW)
    assert_equal(store.get(String(LEGACY)).value().version.as_str(), "1.0")
    var canaries = state.failed_canaries(String(LEGACY))
    assert_equal(len(canaries), 1)
    assert_equal(canaries[0].node_id, "d0")
    assert_equal(canaries[0].version, "2.0")


def _why(change: Change, ops_fails: Bool, desired_fails: Bool) raises -> String:
    """What `apply` of `change` refuses with when the ops store (`ops_fails`) or the desired store (`desired_fails`) cannot be
    written; empty when it makes the change."""
    var ops_fake = Fake()
    var seeded = OpsState()
    _ = seeded.services.insert(String(LEGACY), good())
    var ops = ops_on_fake(ops_fake, seeded^)
    var desired_fake = Fake()
    var store = DesiredStore[Fake].open(desired_fake.copy())
    store.set(String(LEGACY), _desired("2.0"))
    var def_ = def_of(AUTO)
    var want = of_def(store, def_).value().copy()
    if ops_fails:
        ops_fake.fail()
    if desired_fails:
        desired_fake.fail()
    var state = started()
    try:
        apply(def_, want, change, ops, store, state)
    except why:
        return String(why)
    return String()


# Proves: a change of the plan that cannot be written is refused with the reason it was not made, and names which store
# refused: the ops file for the last good version, its clearing, the bad mark and the drop of an ack, the desired state for the
# roll back; and with both stores working each change is made.
# Catches: a failed write answered as made, or a refusal that blames the wrong store.
def test_a_change_that_cannot_be_written_is_refused_with_the_store_that_refused() raises:
    """A change that cannot be written is refused with the store that refused."""
    var ops_text = String("the ops file could not be written: ")
    var changes = List[Change]()
    changes.append(Change.last_good(version("2.0")))
    changes.append(Change.clear_last_good())
    changes.append(Change.mark_bad(version("2.0")))
    changes.append(Change.drop_ack(String("d1")))
    for i in range(len(changes)):
        assert_true(_why(changes[i], True, False).startswith(ops_text))
        assert_equal(_why(changes[i], False, False), "")
    assert_true(_why(Change.roll_back_to(version("1.0")), False, True).startswith("the desired state could not be written: "))
    assert_equal(_why(Change.roll_back_to(version("1.0")), True, False), "")
    assert_equal(_why(Change.canary_failed(String("d0"), version("2.0")), True, True), "")


def _group_def() raises -> ServiceDef:
    """`tierstore` made for the host group `farm`, with the automatic rollback."""
    var made = web_services().get(String("web")).value().copy()
    made.name = "tierstore"
    made.rollback = Rollback.AUTOMATIC
    made.scope = Optional[GroupScope](GroupScope(DecideGroup(_checked="farm"), Optional[Int](), 1, FailedHosts.STOP, False))
    return made^


def _group_store(fake: Fake) raises -> DesiredStore[Fake]:
    """A store holding the group `farm`, in which `tierstore` is desired at 2.4.0."""
    var store = DesiredStore[Fake].open(fake.copy())
    var wanted = OrderedMap[GroupDesired]()
    _ = wanted.insert("tierstore", GroupDesired(version("2.4.0"), 2, Optional[String]("run-7"), Optional[Version](version("2.3.0"))))
    var groups = OrderedMap[HostGroup]()
    _ = groups.insert("farm", HostGroup(_strings("tierstore"), Policy(), 3, "alice", 1800000000, wanted^))
    var staged = store.stage_open()
    staged.after.host_groups.groups = groups^
    _ = store.commit_staged(staged^)
    return store^


# Proves: failures of a package of a host group past the threshold roll the group's desired version back to the last good one
# in the group (not the rollout file's), mark the version bad in the group's marks, and audit the mark with the group's name.
# Catches: a rollback of a group's package written to the rollout file's desired state, or its mark kept outside the group.
def test_a_rollback_in_a_group_sets_the_groups_version_and_marks_in_the_group() raises:
    """A rollback in a group sets the group's version and marks in the group."""
    var fake = Fake()
    var farm_group = Optional[GroupName](GroupName(_checked="farm"))
    var seeded = OpsState()
    var marks = ServiceOps()
    marks.last_good = Optional[Version](version("2.3.0"))
    seeded.put_marks_in(farm_group, String("tierstore"), marks^)
    var ops = ops_on_fake(fake, seeded^)
    var store = _group_store(Fake())
    var state = FleetState(0, QUIET_START)
    var shape = release()
    for i in range(6):
        var b = beat("2.3.0")
        if i < 2:
            b = failure(shape[0], shape[1], "2.4.0")
        state.record_in(String("tierstore"), id(String("d", i)), role("daemon"), b^, NOW)
    picked(state, _strings("2.3.0", "2.4.0"), String("tierstore"))
    reconcile(_group_def(), ops, store, state, NOW)
    assert_equal(group_desired(store, GroupName(_checked="farm"), "tierstore").value().version, version("2.3.0"))
    var held = ops.state().marks_in(farm_group, String("tierstore"))
    assert_equal(len(held.bad), 1)
    assert_equal(held.bad[0], version("2.4.0"))
    assert_equal(fake.audit()[0].action, "mark_bad")
    assert_equal(fake.audit()[0].detail.host_group.value(), "farm")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
