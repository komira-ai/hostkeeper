# =============================================================================
# rollouts_plan.mojo -- the plan of a service as `hostkeeper.operator.v1` says it.
# =============================================================================
#
# The port of `plan_in`, `plan_proto`, `queue_position`, `live_proto`, `stage_proto` and `wait_proto` of
# crates/hostkeeper-coordinator/src/rollouts.rs: the update plan of a service for its desired state at a time, with why it
# waits: a halt or a bad version, the pause, the quiet start, then, for a plan that takes no place of `--live-rollouts` (not
# live, nothing it can order now), what the plan holds, or `nothing_to_order` when only rules of its hosts hold it; else the
# other services' rollouts (naming the services whose live rollouts hold it, and why each is live), then what the plan holds.
# The answers of `Rollouts.Advance`, `Pause` and `Resume` (rollouts_calls.mojo, group_rollouts.mojo of the groups package) and
# the status (H11) carry it.
#
# Differences from the Rust: the proto enums are numbers (`PlanWait`, `PlanHostState`, `StageAdvance`, `LiveReason`); the
# desired states of every service are a decision `SMap`, which the caller makes (`Core.desired_for`).
# =============================================================================

from hostkeeper_proto.rollouts import (
    LiveReason,
    LiveRollout,
    PlanHost,
    PlanHostState,
    PlanStage as ProtoStage,
    PlanWait,
    RolloutPlan,
    StageAdvance,
)

from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.live import LiveWhy, is_live
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.plan import Advance, PlanStage
from hostkeeper_decide.queue import NamedLive, live_elsewhere
from hostkeeper_decide.queue import orderable as queue_orderable
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.stage_types import HostState, Wait
from hostkeeper_decide.stages import View, current

from hostkeeper_coordinator_fleet.bridge import group_of
from hostkeeper_coordinator_fleet.halt import stops


def _u32(n: Int) -> UInt32:
    """`n` as a `u32`, the largest when it is too big (`u32::try_from(n).unwrap_or(u32::MAX)`)."""
    if n > Int(UInt32.max):
        return UInt32.max
    return UInt32(n)


def plan_in(
    def_: ServiceDef,
    services: Services,
    want: Optional[Desired],
    all: SMap[Desired],
    ops: OpsState,
    fleet: Fleet,
    now: Int,
) -> Optional[RolloutPlan]:
    """The plan of `def_` for its desired state `want` (none without one) at `now`, as the status answers it, over every
    service's desired state `all` and the ops state `ops`."""
    if not want:
        return Optional[RolloutPlan]()
    ref wanted = want.value()
    var halted = stops(ops.marks_in(group_of(def_), def_.name), wanted.version)
    var own = ops.services.get(def_.name)
    if own:
        for i in range(len(own.value().bad)):
            if own.value().bad[i] == wanted.version:
                halted = True
    return Optional[RolloutPlan](plan_proto(services, all, def_, wanted, halted, fleet, now))


def plan_proto(
    services: Services, all: SMap[Desired], def_: ServiceDef, want: Desired, halted: Bool, fleet: Fleet, now: Int
) -> RolloutPlan:
    """The plan of `def_` for its desired state `want` at `now` as `hostkeeper.operator.v1` says it, with why it waits (the
    module's header). `halted` says a halt or a bad version holds it."""
    var view = current(def_, want, fleet, now)
    var live_on = List[NamedLive]()
    var some = Optional[Desired](want.copy())
    # A plan that is not live and has nothing it can order now takes no place of `--live-rollouts`: it says its own reason,
    # not the services that hold the places.
    var yields = len(view.members) > 0 and not is_live(def_, some, fleet, now) and not queue_orderable(def_, some, fleet, now)
    var waiting = Optional[Wait]()
    if view.finished():
        pass
    elif halted:
        waiting = Optional[Wait](Wait.HALTED)
    elif view.paused:
        waiting = Optional[Wait](Wait.PAUSED)
    elif fleet.is_quiet(now):
        waiting = Optional[Wait](Wait.QUIET)
    elif yields:
        waiting = view.wait(def_, want, fleet, now)
    else:
        var held = live_elsewhere(services, all, def_.name, fleet, now)
        if held:
            live_on = held.take()
            waiting = Optional[Wait](Wait.ROLLOUT_ELSEWHERE)
        else:
            waiting = view.wait(def_, want, fleet, now)
    # Nothing of the plan's own holds it, and yet it orders nobody: each host left is held by a rule of its own host.
    var nothing_to_order = yields and not waiting and not view.finished()
    var stages = List[ProtoStage]()
    for i in range(len(view.stages)):
        stages.append(stage_proto(i + 1, view.stages[i], view))
    var plan_wait = PlanWait(PlanWait.PLAN_WAIT_NOTHING_TO_ORDER) if nothing_to_order else wait_proto(waiting)
    var paused_by = Optional[String]()
    var pause_reason = Optional[String]()
    if view.paused:
        paused_by = Optional[String](view.paused.value().by.copy())
        pause_reason = Optional[String](view.paused.value().reason.copy())
    var waiting_on = List[String]()
    for i in range(len(live_on)):
        waiting_on.append(live_on[i].name.copy())
    var group_text = String()
    var group = group_of(def_)
    if group:
        group_text = group.value().as_str()
    var position = queue_position(live_on, fleet.live_limit(def_))
    var why = List[LiveRollout]()
    for i in range(len(live_on)):
        why.append(live_proto(live_on[i]))
    return RolloutPlan(
        view.version.as_str(),
        stages^,
        _u32(view.current),
        _u32(len(view.members)),
        plan_wait,
        Bool(view.paused),
        paused_by^,
        pause_reason^,
        view.finished(),
        waiting_on^,
        group_text^,
        why^,
        position^,
    )


def queue_position(holding: List[NamedLive], limit: Int) -> Optional[UInt32]:
    """Where a plan held by `holding` stands in the queue, when the cluster lets `limit` services be live: the places the live
    services leave go to the first queued, so the plan is the one past those queued ahead of it that do not get a place; none
    when none is queued."""
    var queued = 0
    for i in range(len(holding)):
        if holding[i].live.why == LiveWhy.QUEUED:
            queued += 1
    if queued == 0:
        return Optional[UInt32]()
    var free = limit - (len(holding) - queued)
    if free < 1:
        free = 1
    var ahead = queued - free
    if ahead < 0:
        ahead = 0
    return Optional[UInt32](_u32(ahead + 1))


def live_proto(named: NamedLive) -> LiveRollout:
    """Why the service `named` is live, as `hostkeeper.operator.v1` says it."""
    var why = named.live.why
    var reason = LiveReason.LIVE_REASON_PLAN_UNDER_WAY
    if why == LiveWhy.UPDATING:
        reason = LiveReason.LIVE_REASON_UPDATING
    elif why == LiveWhy.PROMOTION_PENDING:
        reason = LiveReason.LIVE_REASON_PROMOTION_PENDING
    elif why == LiveWhy.ORDERED:
        reason = LiveReason.LIVE_REASON_ORDERED
    elif why == LiveWhy.BAKING:
        reason = LiveReason.LIVE_REASON_BAKING
    elif why == LiveWhy.QUEUED:
        reason = LiveReason.LIVE_REASON_QUEUED
    var node = String()
    if named.live.host:
        node = named.live.host.value().as_str()
    return LiveRollout(named.name.copy(), LiveReason(reason), node^)


def stage_proto(number: Int, stage: PlanStage, view: View) -> ProtoStage:
    """The stage `number` (from 1) of the plan of `view`, with the hosts that are in it."""
    var members = List[PlanHost]()
    for i in range(len(view.members)):
        ref m = view.members[i]
        if m.stage != number:
            continue
        var state = PlanHostState.PLAN_HOST_STATE_WAITING
        if m.state == HostState.UPDATING:
            state = PlanHostState.PLAN_HOST_STATE_UPDATING
        elif m.state == HostState.BAKING:
            state = PlanHostState.PLAN_HOST_STATE_BAKING
        elif m.state == HostState.DONE:
            state = PlanHostState.PLAN_HOST_STATE_DONE
        elif m.state == HostState.FAILED:
            state = PlanHostState.PLAN_HOST_STATE_FAILED
        members.append(PlanHost(m.id.as_str(), m.role.copy(), PlanHostState(state), m.deferring))
    var percent = Optional[UInt32]()
    if stage.percent:
        percent = Optional[UInt32](_u32(stage.percent.value()))
    var advance = StageAdvance.STAGE_ADVANCE_AUTO
    if stage.advance == Advance.MANUAL:
        advance = StageAdvance.STAGE_ADVANCE_MANUAL
    return ProtoStage(_u32(number), percent^, _u32(stage.hosts), StageAdvance(advance), members^)


def wait_proto(wait: Optional[Wait]) -> PlanWait:
    """The wait `wait` (none: the plan waits for nothing) as `hostkeeper.operator.v1` says it."""
    if not wait:
        return PlanWait(PlanWait.PLAN_WAIT_NONE)
    var why = wait.value()
    var out = PlanWait.PLAN_WAIT_BAKING
    if why == Wait.HALTED:
        out = PlanWait.PLAN_WAIT_HALTED
    elif why == Wait.PAUSED:
        out = PlanWait.PLAN_WAIT_PAUSED
    elif why == Wait.QUIET:
        out = PlanWait.PLAN_WAIT_QUIET
    elif why == Wait.ROLLOUT_ELSEWHERE:
        out = PlanWait.PLAN_WAIT_ROLLOUT_ELSEWHERE
    elif why == Wait.MANUAL_ADVANCE:
        out = PlanWait.PLAN_WAIT_MANUAL_ADVANCE
    elif why == Wait.FAILED_HOST:
        out = PlanWait.PLAN_WAIT_FAILED_HOST
    elif why == Wait.BELOW_MIN_UP:
        out = PlanWait.PLAN_WAIT_BELOW_MIN_UP
    elif why == Wait.UPDATING:
        out = PlanWait.PLAN_WAIT_UPDATING
    elif why == Wait.DEFERRING:
        out = PlanWait.PLAN_WAIT_DEFERRING
    return PlanWait(out)
