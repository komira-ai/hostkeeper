# =============================================================================
# test_rollouts_plan.mojo -- the plan of a service as `hostkeeper.operator.v1` says it.
# =============================================================================
#
# New behaviour tests of `plan_in`, `plan_proto`, `queue_position`, `live_proto`, `stage_proto` and `wait_proto` of
# crates/hostkeeper-coordinator/src/rollouts.rs, and of the builders `with_live_rollouts` and `with_quiet` of `Core`. The Rust
# crate reaches them through `Releases.Status` (H11) and the answers of the three calls (test_rollouts_calls.mojo); the
# decision's own view of the same waits is hostkeeper_decide's test_live.mojo and test_queue.mojo. Not ported: the Rust tests of
# plan_status_tests.rs, which read the status (H11).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.rollouts import LiveReason, PlanHostState, PlanWait, RolloutPlan, StageAdvance

from hostkeeper_wire import HostId, ServiceBeat, Version

from hostkeeper_decide.live import Live, LiveWhy
from hostkeeper_decide.queue import NamedLive
from hostkeeper_decide.stage_types import Wait
from hostkeeper_decide.testing import id

from hostkeeper_coordinator_fleet.rollouts_calls import plan_now
from hostkeeper_coordinator_fleet.rollouts_plan import live_proto, queue_position, wait_proto
from hostkeeper_coordinator_fleet.testing import DB, WEB, ask, beat_of, new_daemon, runs, web_rig
from hostkeeper_coordinator_fleet.testing_calls import set_plain
from hostkeeper_coordinator_fleet.testing_rollouts import (
    DAEMON,
    Farm,
    STAGES,
    Setup,
    all_in,
    beat_at,
    farm_rig,
    halt_by_operator,
    mark_bad,
    pause,
    sizes,
    stage_hosts,
    waiting_rig,
)


def _plan_of(rig: Setup) raises -> RolloutPlan:
    """The plan of `web` as it stands now."""
    var def_ = rig.rig.core.services.get(String(WEB)).value().copy()
    return plan_now(rig.rig.core, def_, rig.rig.core.fleet_state().fleet).value().copy()


def _named(why: LiveWhy) raises -> NamedLive:
    return NamedLive(String("db"), Live(why, Optional[HostId](id("d1"))))


# Proves: the waits a plan has, from the decision's, are the proto's: every `Wait` has its own word and no wait is `none`.
# Catches: two waits sharing a word, or a wait with none.
def test_every_wait_has_its_own_word_of_the_proto() raises:
    """Every wait has its own word of the proto."""
    assert_equal(wait_proto(Optional[Wait]()).value, PlanWait.PLAN_WAIT_NONE)
    assert_equal(wait_proto(Optional[Wait](Wait.HALTED)).value, PlanWait.PLAN_WAIT_HALTED)
    assert_equal(wait_proto(Optional[Wait](Wait.PAUSED)).value, PlanWait.PLAN_WAIT_PAUSED)
    assert_equal(wait_proto(Optional[Wait](Wait.QUIET)).value, PlanWait.PLAN_WAIT_QUIET)
    assert_equal(wait_proto(Optional[Wait](Wait.ROLLOUT_ELSEWHERE)).value, PlanWait.PLAN_WAIT_ROLLOUT_ELSEWHERE)
    assert_equal(wait_proto(Optional[Wait](Wait.MANUAL_ADVANCE)).value, PlanWait.PLAN_WAIT_MANUAL_ADVANCE)
    assert_equal(wait_proto(Optional[Wait](Wait.FAILED_HOST)).value, PlanWait.PLAN_WAIT_FAILED_HOST)
    assert_equal(wait_proto(Optional[Wait](Wait.BELOW_MIN_UP)).value, PlanWait.PLAN_WAIT_BELOW_MIN_UP)
    assert_equal(wait_proto(Optional[Wait](Wait.UPDATING)).value, PlanWait.PLAN_WAIT_UPDATING)
    assert_equal(wait_proto(Optional[Wait](Wait.DEFERRING)).value, PlanWait.PLAN_WAIT_DEFERRING)
    assert_equal(wait_proto(Optional[Wait](Wait.BAKING)).value, PlanWait.PLAN_WAIT_BAKING)


# Proves: why a service is live is told as the proto says it, with the host that makes it so (none for a plan under way or a queued
# service).
# Catches: a reason told as another, or a host named for a service that waits in the queue.
def test_why_a_service_is_live_is_told_with_its_host() raises:
    """Why a service is live is told with its host."""
    assert_equal(live_proto(_named(LiveWhy.UPDATING)).reason.value, LiveReason.LIVE_REASON_UPDATING)
    assert_equal(live_proto(_named(LiveWhy.PROMOTION_PENDING)).reason.value, LiveReason.LIVE_REASON_PROMOTION_PENDING)
    assert_equal(live_proto(_named(LiveWhy.ORDERED)).reason.value, LiveReason.LIVE_REASON_ORDERED)
    assert_equal(live_proto(_named(LiveWhy.BAKING)).reason.value, LiveReason.LIVE_REASON_BAKING)
    assert_equal(live_proto(_named(LiveWhy.QUEUED)).reason.value, LiveReason.LIVE_REASON_QUEUED)
    assert_equal(live_proto(_named(LiveWhy.PLAN_UNDER_WAY)).reason.value, LiveReason.LIVE_REASON_PLAN_UNDER_WAY)
    var told = live_proto(_named(LiveWhy.UPDATING))
    assert_equal(told.service, "db")
    assert_equal(told.node_id, "d1")
    var queued = live_proto(NamedLive(String("cfg"), Live(LiveWhy.QUEUED, Optional[HostId]())))
    assert_equal(queued.service, "cfg")
    assert_equal(queued.node_id, "")


# Proves: a plan held by services that are live and queued stands one past those queued ahead of it that get no place the live ones
# leave; none when none is queued, and never before the first.
# Catches: a position that counts the live services, or one that goes below 1 when `--live-rollouts` is large.
def test_a_queued_plan_stands_past_those_ahead_of_it() raises:
    """A queued plan stands past those ahead of it."""
    var live = List[NamedLive]()
    live.append(_named(LiveWhy.UPDATING))
    assert_false(Bool(queue_position(live, 1)))
    assert_false(Bool(queue_position(List[NamedLive](), 1)))
    var one_queued = live.copy()
    one_queued.append(_named(LiveWhy.QUEUED))
    assert_equal(queue_position(one_queued, 1).value(), UInt32(1))
    var two_queued = one_queued.copy()
    two_queued.append(_named(LiveWhy.QUEUED))
    assert_equal(queue_position(two_queued, 1).value(), UInt32(2))
    assert_equal(queue_position(two_queued, 2).value(), UInt32(2))
    assert_equal(queue_position(two_queued, 3).value(), UInt32(1))
    var three_queued = two_queued.copy()
    three_queued.append(_named(LiveWhy.QUEUED))
    assert_equal(queue_position(three_queued, 2).value(), UInt32(3))
    assert_equal(queue_position(three_queued, 9).value(), UInt32(1))


# Proves: a service with no desired version has no plan; one waiting for an operator says `manual_advance`, its stages' sizes and
# percents, `auto` and `manual`, and each stage's hosts with their states and roles.
# Catches: a plan made for a service that has no version, or a stage that loses its percent, its advance or its members.
def test_a_plan_says_its_stages_hosts_and_wait() raises:
    """A plan says its stages, hosts and wait."""
    var bare = Setup(web_rig(String(STAGES)), Farm())
    var def_ = bare.rig.core.services.get(String(WEB)).value().copy()
    assert_false(Bool(plan_now(bare.rig.core, def_, bare.rig.core.fleet_state().fleet)))

    var s = waiting_rig()
    var plan = _plan_of(s)
    assert_equal(plan.waiting.value, PlanWait.PLAN_WAIT_MANUAL_ADVANCE)
    assert_equal(plan.version, "2.0")
    assert_equal(sizes(plan), "2,4,8")
    assert_equal(plan.host_group, "")
    assert_equal(len(plan.waiting_on), 0)
    assert_equal(len(plan.waiting_on_why), 0)
    assert_false(Bool(plan.queue_position))
    assert_equal(plan.stages[0].percent.value(), UInt32(25))
    assert_equal(plan.stages[0].advance.value, StageAdvance.STAGE_ADVANCE_AUTO)
    assert_equal(plan.stages[1].percent.value(), UInt32(50))
    assert_equal(plan.stages[1].advance.value, StageAdvance.STAGE_ADVANCE_MANUAL)
    assert_equal(plan.stages[2].advance.value, StageAdvance.STAGE_ADVANCE_AUTO)
    assert_equal(stage_hosts(plan, 1), all_in("d1,d2", "done"))
    assert_equal(stage_hosts(plan, 2), all_in("d3,d4", "waiting"))
    assert_equal(plan.stages[0].members[0].role, DAEMON)
    assert_false(plan.stages[0].members[0].deferring)


# Proves: a halt of the service, and a version marked bad, are each `halted` in the plan; a pause is `paused`; a coordinator within
# its quiet start is `quiet`; a plan whose every host has rolled is finished and waits for nothing.
# Catches: a halt or a bad version that the plan does not say, or a finished plan that still waits.
def test_a_plan_says_why_it_waits() raises:
    """A plan says why it waits."""
    var halted = waiting_rig()
    halt_by_operator(halted.rig, "hold everything")
    assert_equal(_plan_of(halted).waiting.value, PlanWait.PLAN_WAIT_HALTED)

    var bad = waiting_rig()
    mark_bad(bad.rig, "2.0")
    assert_equal(_plan_of(bad).waiting.value, PlanWait.PLAN_WAIT_HALTED)

    var paused = waiting_rig()
    _ = pause(paused.rig)
    assert_equal(_plan_of(paused).waiting.value, PlanWait.PLAN_WAIT_PAUSED)

    var quiet = waiting_rig()
    quiet.rig.restart()
    _ = quiet.round()
    assert_equal(_plan_of(quiet).waiting.value, PlanWait.PLAN_WAIT_QUIET)

    var done = farm_rig(String())
    done.farm.finish(done.rig, "2.0", 12)
    var plan = _plan_of(done)
    assert_true(plan.finished)
    assert_equal(plan.waiting.value, PlanWait.PLAN_WAIT_NONE)


# Proves: while another service has a host updating and `--live-rollouts` is 1, the plan of a service that has not started waits
# `rollout_elsewhere`, names that service and why it is live (updating, on the host), and has no place in a queue; with the builder
# `with_live_rollouts(2)` it does not wait for it, and names none.
# Catches: a plan that does not say which rollout holds it, and a builder that does not change how many rollouts may be live.
def test_a_plan_names_the_rollout_that_holds_it_and_live_rollouts_lets_more() raises:
    """A plan names the rollout that holds it and `with_live_rollouts` lets more."""
    var s = Setup(web_rig(String()), Farm())
    set_plain(s.rig, String(WEB), "2.0", 1)
    set_plain(s.rig, String(DB), "2.0", 2)
    var first = List[ServiceBeat]()
    first.append(runs(String(WEB), "1.0"))
    var db = runs(String(DB), "1.0")
    db.updating = Optional[Version](Version.parse("2.0"))
    first.append(db^)
    _ = ask(s.rig, "d1", String(DAEMON), beat_of(new_daemon(), first^))
    var second = List[ServiceBeat]()
    second.append(runs(String(WEB), "1.0"))
    second.append(runs(String(DB), "2.0"))
    _ = ask(s.rig, "d2", String(DAEMON), beat_of(new_daemon(), second^))

    var plan = _plan_of(s)
    assert_equal(plan.waiting.value, PlanWait.PLAN_WAIT_ROLLOUT_ELSEWHERE)
    assert_equal(len(plan.waiting_on), 1)
    assert_equal(plan.waiting_on[0], "db")
    assert_equal(plan.waiting_on_why[0].service, "db")
    assert_equal(plan.waiting_on_why[0].reason.value, LiveReason.LIVE_REASON_UPDATING)
    assert_equal(plan.waiting_on_why[0].node_id, "d1")
    assert_false(Bool(plan.queue_position))

    var moved = s.rig.core^
    s.rig.core = moved^.with_live_rollouts(2)
    var freed = _plan_of(s)
    assert_equal(len(freed.waiting_on), 0)
    assert_true(freed.waiting.value != PlanWait.PLAN_WAIT_ROLLOUT_ELSEWHERE)


# Proves: the builder `with_quiet` makes a coordinator quiet for as long as it is given after its start: a plan is `quiet` for a
# longer start and not for one of no seconds.
# Catches: a builder that leaves the default quiet start in place.
def test_the_quiet_start_is_the_one_the_coordinator_is_built_with() raises:
    """The quiet start is the one the coordinator is built with."""
    var s = waiting_rig()
    s.rig.restart()
    var moved = s.rig.core^
    s.rig.core = moved^.with_quiet(0)
    _ = s.round()
    assert_true(_plan_of(s).waiting.value != PlanWait.PLAN_WAIT_QUIET)
    var longer = s.rig.core^
    s.rig.core = longer^.with_quiet(5000)
    assert_equal(_plan_of(s).waiting.value, PlanWait.PLAN_WAIT_QUIET)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
