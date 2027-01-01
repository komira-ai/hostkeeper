# =============================================================================
# test_rollouts_advance.mojo -- an update plan entering the stages it may enter by itself.
# =============================================================================
#
# New behaviour tests of `advance`, `kept` and `entered` of crates/hostkeeper-coordinator/src/rollouts.rs (the position's own
# type, `View` and `reach` are hostkeeper_decide's and the store's). The Rust crate tests `advance` through the coordinator's
# rig (rollouts_state_tests.rs, stages_tests.rs, rollouts_restart_tests.rs: heartbeats answered through `heartbeat_native`); these
# tests run it on a fleet state and an ops store over a fake backend, and read the position kept and the audit directly. The
# calls an operator makes on a plan are test_rollouts_calls.mojo's, test_rollouts_refusals.mojo's, test_rollouts_not_waiting.mojo's
# and test_rollouts_unwritten.mojo's, and the position as the files backend (D5) keeps it is not ported.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Version

from hostkeeper_coordinator_store.audit import Named
from hostkeeper_coordinator_store.fake import Fake, store_failure
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import OpsStore, ops_on_fake
from hostkeeper_coordinator_store.ordered import OrderedSet
from hostkeeper_coordinator_store.rollouts import Pause, Rollout

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.rollouts import Rollout as DecideRollout
from hostkeeper_decide.stages import View
from hostkeeper_decide.testing import LEGACY, beat, desired, id, role, version

from hostkeeper_coordinator_fleet.bridge import rollout_of
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.rollouts_advance import advance, entered, kept
from hostkeeper_coordinator_fleet.testing_rollback import picked
from hostkeeper_wire import UpdateResult

comptime NOW = 2000


def _def(extra: String) raises -> ServiceDef:
    var text = String('[[service]]\nname = "kbf"\n', extra, '\nroles = ["daemon"]\n')
    return Services.parse(text).get(String(LEGACY)).value().copy()


def _farm(behind: Int, started: Int = 0) raises -> FleetState:
    """Four daemons heard at 2000, the last `behind` of which run 1.0 and the others (the first stage of a plan of percents) 2.0."""
    var state = FleetState(started, QUIET_START)
    for i in range(4):
        var running = "2.0"
        if i >= 4 - behind:
            running = "1.0"
        state.record_in(String(LEGACY), id(String("d", i)), role("daemon"), beat(running), NOW)
    picked(state, ["2.0"])
    return state^


def _want() raises -> Desired:
    """The desired state 2.0 of `kbf`, with every daemon free to update at once."""
    var out = desired("2.0", 0, 0)
    out.max_updating.set("daemon", 4)
    return out^


def _kept(ops: OpsStore[Fake]) -> Optional[Rollout]:
    return ops.state().rollout_in(Optional[GroupName](), String(LEGACY))


# Proves: a plan whose first stage is done (the first stage is entered by itself, it keeps no position) enters the second on
# the beat that finds it, keeps the position (the desired version and how far the plan has entered) with one
# `rollout_advance` line by the coordinator that names the service, the version, the stage and the hosts, and the next beat,
# with nothing more to enter, writes nothing; and a plan whose first stage is not done keeps nothing.
# Catches: a plan that never moves past a done stage, or one that writes its position at every beat.
def test_a_plan_whose_first_stage_is_done_enters_the_next_once() raises:
    """A plan whose first stage is done enters the next once."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var state = _farm(3)
    var def_ = _def("stages = [25, 100]")
    advance(def_, _want(), ops, state, NOW)
    var position = _kept(ops).value().copy()
    assert_equal(position.version.value(), version("2.0"))
    assert_equal(position.entered, UInt32(2))
    assert_equal(len(fake.audit()), 1)
    assert_equal(fake.audit()[0].action, "rollout_advance")
    assert_equal(fake.audit()[0].by, "coordinator")
    assert_equal(fake.audit()[0].detail.service.value(), "kbf")
    assert_true(fake.audit()[0].detail.reason.value().startswith("kbf 2.0: stage 2 of 2"))
    var commits = fake.commits()
    advance(def_, _want(), ops, state, NOW)
    assert_equal(fake.commits(), commits)
    var waiting = Fake()
    var first = ops_on_fake(waiting, OpsState())
    var none_done = _farm(4)
    advance(def_, _want(), first, none_done, NOW)
    assert_equal(waiting.commits(), 0)


# Proves: nothing is written when every host runs the desired version and none is installing it, when the version is marked
# bad, when a halt holds every host at it, while the coordinator is quiet after its start, and when an operator paused the
# plan.
# Catches: a position written for a plan with nothing to order, for a version that must not be ordered, or past an operator's
# pause.
def test_nothing_is_entered_for_a_rolled_service_a_bad_version_a_halt_a_quiet_start_or_a_pause() raises:
    """Nothing is entered for a rolled service, a bad version, a halt, a quiet start or a pause."""
    var def_ = _def("stages = [25, 100]")
    var rolled_fake = Fake()
    var rolled = ops_on_fake(rolled_fake, OpsState())
    var done = _farm(0)
    advance(def_, _want(), rolled, done, NOW)
    assert_equal(rolled_fake.commits(), 0)
    var bad_state = OpsState()
    var bad = ServiceOps()
    bad.bad.append(version("2.0"))
    _ = bad_state.services.insert(String(LEGACY), bad^)
    var bad_fake = Fake()
    var marked = ops_on_fake(bad_fake, bad_state^)
    var behind = _farm(3)
    advance(def_, _want(), marked, behind, NOW)
    assert_equal(bad_fake.commits(), 0)
    var halt_state = OpsState()
    var halted = ServiceOps()
    halted.halt = Optional[Halt](Halt(String("d1"), String("tainted"), version("2.0"), Optional[UpdateResult](), HaltOrigin.HOOK))
    _ = halt_state.services.insert(String(LEGACY), halted^)
    var halt_fake = Fake()
    var stopped = ops_on_fake(halt_fake, halt_state^)
    advance(def_, _want(), stopped, behind, NOW)
    assert_equal(halt_fake.commits(), 0)
    var quiet_fake = Fake()
    var quiet = ops_on_fake(quiet_fake, OpsState())
    var fresh = _farm(3, 1990)
    advance(def_, _want(), quiet, fresh, NOW)
    assert_equal(quiet_fake.commits(), 0)
    var pause_state = OpsState()
    pause_state.set_rollout_in(Optional[GroupName](), String(LEGACY), Rollout(Optional[Version](version("2.0")), 0, OrderedSet(), Optional[Pause](Pause(String("alice"), String("wait")))))
    var pause_fake = Fake()
    var paused = ops_on_fake(pause_fake, pause_state^)
    advance(def_, _want(), paused, behind, NOW)
    assert_equal(pause_fake.commits(), 0)


# Proves: a position that cannot be written is not kept in memory either, and the next beat, once the write works, enters
# the stage.
# Catches: a position kept in memory that the file lacks (a restart would enter the stage again, with another audit line).
def test_a_stage_that_cannot_be_written_is_entered_at_the_next_beat() raises:
    """A stage that cannot be written is entered at the next beat."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var state = _farm(3)
    var def_ = _def("stages = [25, 100]")
    fake.fail()
    advance(def_, _want(), ops, state, NOW)
    assert_false(Bool(_kept(ops)))
    fake.heal()
    advance(def_, _want(), ops, state, NOW)
    assert_true(Bool(_kept(ops)))


# Proves: the position `kept` keeps is the view's version, how far it has entered, the hosts done and the pause; and the
# reason of the line `entered` says the service, the version, the stage and the hosts.
# Catches: a pause dropped from the position kept (the plan would go on past it after a restart).
def test_the_position_kept_is_the_views_and_its_reason_names_the_stage() raises:
    """The position kept is the view's and its reason names the stage."""
    var state = _farm(3)
    var def_ = _def("stages = [25, 100]")
    var view = View.of(def_, _want(), Optional[DecideRollout](), state.fleet, NOW)
    var position = kept(view)
    assert_equal(position.version.value(), version("2.0"))
    assert_equal(Int(position.entered), view.entered)
    assert_false(Bool(position.paused))
    assert_equal(entered("kbf", view), String("kbf 2.0: stage ", view.current, " of ", len(view.stages), " (", view.size(), " hosts)"))


# Proves: the position `kept` keeps carries the pause an operator put on the plan, who put it and why.
# Catches: a pause dropped when the position is written (the plan would go on past it after a restart).
def test_a_pause_is_kept_with_the_position() raises:
    """A pause is kept with the position."""
    var state = _farm(3)
    var held = Rollout(Optional[Version](version("2.0")), 1, OrderedSet(), Optional[Pause](Pause(String("alice"), String("wait"))))
    var view = View.of(_def("stages = [25, 100]"), _want(), Optional[DecideRollout](rollout_of(held)), state.fleet, NOW)
    var position = kept(view)
    assert_true(Bool(position.paused))
    assert_equal(position.paused.value().by, "alice")
    assert_equal(position.paused.value().reason, "wait")


# Proves: a plan of three stages keeps the position it entered and, at the next beat, claims the stage after it from the stage
# it was kept at: each stage is entered once, with one `rollout_advance` line each.
# Catches: a stage claimed from no stage after the first (two coordinators could enter it), or a stage entered twice.
def test_a_stage_is_claimed_from_the_stage_the_position_was_kept_at() raises:
    """A stage is claimed from the stage the position was kept at."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var state = _farm(3)
    var def_ = _def("stages = [25, 50, 100]")
    advance(def_, _want(), ops, state, NOW)
    assert_equal(_kept(ops).value().entered, UInt32(2))
    state.record_in(String(LEGACY), id("d1"), role("daemon"), beat("2.0"), NOW)
    advance(def_, _want(), ops, state, NOW)
    assert_equal(_kept(ops).value().entered, UInt32(3))
    assert_equal(len(fake.audit()), 2)


# Proves: a stage another coordinator entered first is not entered again: nothing is written, no position is kept, and the
# next beat that wins the claim enters it.
# Catches: two coordinators that both write the line of one stage.
def test_a_stage_another_coordinator_entered_first_is_not_entered_again() raises:
    """A stage another coordinator entered first is not entered again."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var state = _farm(3)
    var def_ = _def("stages = [25, 100]")
    fake.lose_claims()
    advance(def_, _want(), ops, state, NOW)
    assert_equal(fake.commits(), 0)
    assert_false(Bool(_kept(ops)))
    fake.heal()
    advance(def_, _want(), ops, state, NOW)
    assert_true(Bool(_kept(ops)))


# Proves: a stage whose claim cannot be made is not entered and nothing is written, and the next beat, once the claim works,
# enters it.
# Catches: a stage entered over a claim that failed.
def test_a_stage_whose_claim_cannot_be_made_is_entered_at_the_next_beat() raises:
    """A stage whose claim cannot be made is entered at the next beat."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var state = _farm(3)
    var def_ = _def("stages = [25, 100]")
    fake.refuse_claims(store_failure())
    advance(def_, _want(), ops, state, NOW)
    assert_equal(fake.commits(), 0)
    assert_false(Bool(_kept(ops)))
    fake.heal()
    advance(def_, _want(), ops, state, NOW)
    assert_true(Bool(_kept(ops)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
