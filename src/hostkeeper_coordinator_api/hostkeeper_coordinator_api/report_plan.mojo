# =============================================================================
# report_plan.mojo -- the update plan of a service as `hostkeeper.operator.v1` says it, and the nodes a service places and has not heard.
# =============================================================================
#
# Ports `plan_in` and `plan_proto`, `stage_proto`, `live_proto`, `wait_proto` and `queue_position` of crates/hostkeeper-coordinator/src/rollouts.rs,
# and `unheard` and the unheard half of `status_in` of status.rs. They read the fleet a caller holds, the services, the desired states of every
# service and one copy of the operations state, so a status is one moment of the fleet.
#
# Differences from the Rust: the hold of an unheard node is read from the operations state's copy (the halt scope, the generation and the
# bad versions, as `halt.decide` reads them under the store's lock) instead of from the store, so the hook that fills it holds no store.
# =============================================================================

from hostkeeper_proto.rollouts import LiveReason, LiveRollout, PlanHost, PlanHostState, PlanStage, PlanWait, RolloutPlan, StageAdvance
from hostkeeper_wire import HostId, Version

from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_coordinator_fleet.bridge import group_of, halt_scope_of
from hostkeeper_coordinator_fleet.halt import stops
from hostkeeper_coordinator_fleet.membership import Membership, membership

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.halt_decide import decide as decide_scoped
from hostkeeper_decide.live import LiveWhy, is_live
from hostkeeper_decide.ordered import SMap, SSet
from hostkeeper_decide.plan import Advance
from hostkeeper_decide.queue import NamedLive, live_elsewhere, orderable
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.stage_types import HostState, Wait
from hostkeeper_decide.stages import View, current

from hostkeeper_coordinator_api.status_types import UnheardHost


def _count(n: Int) -> UInt32:
    """`n` as a `uint32`: the largest when it does not fit."""
    if n < 0:
        return 0
    if n > 4294967295:
        return UInt32(4294967295)
    return UInt32(n)


def _wait_proto(wait: Optional[Wait]) -> PlanWait:
    """The reason a plan orders nobody as the proto names it; the proto's values from `HALTED` follow the order of the variants."""
    if not wait:
        return PlanWait(PlanWait.PLAN_WAIT_NONE)
    return PlanWait(PlanWait.PLAN_WAIT_HALTED + wait.value()._index)


def _live_proto(named: NamedLive) -> LiveRollout:
    """Why the service of `named` is live; the proto's values from `UPDATING` follow the order of the variants."""
    var node = String()
    if named.live.host:
        node = named.live.host.value().as_str()
    return LiveRollout(named.name.copy(), LiveReason(LiveReason.LIVE_REASON_UPDATING + named.live.why._index), node^)


def _host_state(state: HostState) -> PlanHostState:
    if state == HostState.WAITING:
        return PlanHostState(PlanHostState.PLAN_HOST_STATE_WAITING)
    if state == HostState.UPDATING:
        return PlanHostState(PlanHostState.PLAN_HOST_STATE_UPDATING)
    if state == HostState.BAKING:
        return PlanHostState(PlanHostState.PLAN_HOST_STATE_BAKING)
    if state == HostState.DONE:
        return PlanHostState(PlanHostState.PLAN_HOST_STATE_DONE)
    return PlanHostState(PlanHostState.PLAN_HOST_STATE_FAILED)


def _stage_proto(number: Int, view: View) -> PlanStage:
    """The stage `number` (from 1) of the plan of `view`."""
    ref stage = view.stages[number - 1]
    var percent = Optional[UInt32]()
    if stage.percent:
        percent = Optional[UInt32](_count(stage.percent.value()))
    var advance = StageAdvance(StageAdvance.STAGE_ADVANCE_AUTO)
    if stage.advance == Advance.MANUAL:
        advance = StageAdvance(StageAdvance.STAGE_ADVANCE_MANUAL)
    var members = List[PlanHost]()
    for i in range(len(view.members)):
        ref m = view.members[i]
        if m.stage == number:
            members.append(PlanHost(m.id.as_str(), m.role.copy(), _host_state(m.state), m.deferring))
    return PlanStage(_count(number), percent^, _count(stage.hosts), advance, members^)


def queue_position(holding: List[NamedLive], limit: Int) -> Optional[UInt32]:
    """Where a plan held by `holding` stands in the queue when the cluster lets `limit` services be live: one past those queued ahead of it
    that get no place; none when none is queued."""
    var queued = 0
    for i in range(len(holding)):
        if holding[i].live.why == LiveWhy.QUEUED:
            queued += 1
    var free = limit - (len(holding) - queued)
    if free < 1:
        free = 1
    if queued == 0:
        return Optional[UInt32]()
    var ahead = queued - free
    if ahead < 0:
        ahead = 0
    return Optional[UInt32](_count(ahead + 1))


def plan_proto(
    services: Services, all: SMap[Desired], def_: ServiceDef, want: Desired, halted: Bool, fleet: Fleet, now: Int
) -> RolloutPlan:
    """The plan of `def_` for its desired state `want` at `now`, with why it waits: a halt or a bad version, the pause, the quiet start,
    then, for a plan that takes no place of `--live-rollouts`, what the plan holds or `nothing_to_order`; else the other services'
    rollouts, then what the plan holds."""
    var view = current(def_, want, fleet, now)
    var wanted = Optional[Desired](want.copy())
    var live_on = List[NamedLive]()
    var yields = (
        len(view.members) > 0 and not is_live(def_, wanted, fleet, now) and not orderable(def_, wanted, fleet, now)
    )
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
        var live = live_elsewhere(services, all, def_.name, fleet, now)
        if live:
            live_on = live.take()
            waiting = Optional[Wait](Wait.ROLLOUT_ELSEWHERE)
        else:
            waiting = view.wait(def_, want, fleet, now)
    var nothing_to_order = yields and not waiting and not view.finished()
    var stages = List[PlanStage]()
    for i in range(len(view.stages)):
        stages.append(_stage_proto(i + 1, view))
    var wait = _wait_proto(waiting)
    if nothing_to_order:
        wait = PlanWait(PlanWait.PLAN_WAIT_NOTHING_TO_ORDER)
    var paused_by = Optional[String]()
    var pause_reason = Optional[String]()
    if view.paused:
        paused_by = Optional[String](view.paused.value().by.copy())
        pause_reason = Optional[String](view.paused.value().reason.copy())
    var waiting_on = List[String]()
    var why = List[LiveRollout]()
    for i in range(len(live_on)):
        waiting_on.append(live_on[i].name.copy())
        why.append(_live_proto(live_on[i]))
    var group = String()
    if def_.group():
        group = def_.group().value().as_str()
    return RolloutPlan(
        view.version.as_str(),
        stages^,
        _count(view.current),
        _count(len(view.members)),
        wait,
        Bool(view.paused),
        paused_by^,
        pause_reason^,
        view.finished(),
        waiting_on^,
        group^,
        why^,
        queue_position(live_on, fleet.live_limit(def_)),
    )


def plan_in(
    def_: ServiceDef,
    services: Services,
    want: Optional[Desired],
    all: SMap[Desired],
    ops: OpsState,
    fleet: Fleet,
    now: Int,
) -> Optional[RolloutPlan]:
    """The plan of `def_` for its desired state `want` (none without one) at `now`, over every service's desired state `all` and the
    operations state `ops`."""
    if not want:
        return Optional[RolloutPlan]()
    ref desired = want.value()
    var halted = stops(ops.marks_in(group_of(def_), def_.name), desired.version)
    if not halted:
        var marks = ops.services.get(def_.name)
        if marks:
            for i in range(len(marks.value().bad)):
                if marks.value().bad[i] == desired.version:
                    halted = True
    return Optional[RolloutPlan](plan_proto(services, all, def_, desired, halted, fleet, now))


def hold_of(
    ops: OpsState, services: Services, wants: SMap[Desired], service: String, fleet: Fleet, id: HostId, now: Int
) -> Optional[String]:
    """The rule that holds an order of `service` for the host `id`, by its name, as `halt.decide` finds it: a standing halt, a halt of
    the host's own, a version marked bad, then the decision's own rules."""
    var def_ = services.get(service)
    var group = Optional[GroupName]()
    if def_:
        group = group_of(def_.value())
    var scope = halt_scope_of(ops.halt_in(group, service), ops.halt_seen_in(group, service))
    var issued = ops.halt_generation_in(group, service)
    var bad = List[Version]()
    var marks = ops.services.get(service)
    if marks:
        bad = marks.value().bad.copy()
    var why = decide_scoped(scope, issued, bad, services, wants, service, fleet, id, now).why()
    if why:
        return Optional[String](String(why.value().as_str()))
    return Optional[String]()


def unheard_of(
    def_: ServiceDef, services: Services, wants: SMap[Desired], ops: OpsState, fleet: Fleet, now: Int
) -> List[UnheardHost]:
    """The nodes `def_` places that it has no heartbeat of at `now`, by node id, each with where it stands and the rule that holds it: a
    node the service has no word of and could not be told to install it (`not_selected`) is left out."""
    var heard = SSet()
    var group = def_.group()
    var hosts = fleet.hosts_of(def_.name)
    for i in range(len(hosts)):
        if not group or hosts[i].host.role_name() == group.value().as_str():
            _ = heard.add(hosts[i].id.as_str())
    var out = List[UnheardHost]()
    var nodes = fleet.nodes()
    for i in range(len(nodes)):
        ref id = nodes[i].id
        if heard.contains(id.as_str()) or not fleet.is_assigned(def_, id):
            continue
        var where = membership(def_, id, nodes[i].node, ops, now)
        if where == Membership.NOT_SELECTED:
            continue
        var reason = Optional[String]()
        for j in range(len(ops.excluded)):
            if ops.excluded[j].service == def_.name and ops.excluded[j].node_id == id.as_str():
                reason = Optional[String](ops.excluded[j].reason.copy())
                break
        out.append(
            UnheardHost(
                id.as_str(),
                fleet.role_in(def_.name, id),
                nodes[i].node.is_live(now),
                where,
                reason^,
                hold_of(ops, services, wants, def_.name, fleet, id, now),
            )
        )
    return out^
