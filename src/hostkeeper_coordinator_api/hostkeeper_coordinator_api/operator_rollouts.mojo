# =============================================================================
# operator_rollouts.mojo -- the `Rollouts` service: `Advance`, `Pause` and `Resume` of an update plan.
# =============================================================================
#
# The port of `rollout_advance`, `rollout_pause` and `rollout_resume` of crates/hostkeeper-coordinator/src/rollouts.rs, of their
# variants for a coordinator that holds a host group (`advance_in_groups`, `pause_in_groups`, `resume_in_groups` of group_rollouts.rs)
# and of the adapter of crates/hostkeeper-coordinator/src/grpc/operator.rs. Every call takes the operator's token only. The order of a
# call: the service, the reason, then, under the fleet's lock, the rest. `Advance` enters the next stage of a plan that waits for an
# operator, and every stage after it the plan may then enter by itself; it is written storage first. `Resume` lifts the pause, storage
# first. `Pause` is written memory first: it stands though its audit line cannot be appended. Each call answers its audit entry and the
# plan as it stands after the change.
#
# A call that names a `host_group` where the coordinator holds none is `not_in_host_group`. Where it holds groups, `Pause` with no group
# pauses the plan of every group that lists the package (a plan paused already is skipped; `already_paused` when none is left), and
# `Advance` and `Resume` act on the one group that lists it (`ambiguous_host_group` when more do).
#
# Differences from the Rust: a refusal is raised as `OperatorRefused` carrying the number of `RolloutsRefusal`; the plan of an answer
# is `plan_in` of report_plan.mojo, over the fleet the call took out of its cell for the length of the lock.
# =============================================================================

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.rollouts import (
    AdvanceRequest,
    AdvanceResponse,
    PauseRequest,
    PauseResponse,
    ResumeRequest,
    ResumeResponse,
    RolloutPlan,
    RolloutsRefusal,
)
from hostkeeper_wire import Version

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.host_groups import GroupName, HostGroup
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.rollouts import Pause as StorePause, Rollout as StoreRollout
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.group_scope import Leaving
from hostkeeper_decide.rollouts import Rollout
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.stage_types import Wait
from hostkeeper_decide.stages import View, reach

from hostkeeper_coordinator_fleet.bridge import desired_of, marks_of, rollout_of
from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, valid_reason
from hostkeeper_coordinator_fleet.desired_groups import of_def
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.halt import stops
from hostkeeper_coordinator_fleet.rollouts_advance import entered, kept
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_decide import services_of
from hostkeeper_coordinator_groups.group_reach import (
    Missed,
    Unique,
    package_def,
    reach as reach_groups,
    reach_one,
    rollouts_refusal,
)
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, audit_about, operator_for, ops_refusal

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer
from hostkeeper_coordinator_api.report_plan import plan_in
from hostkeeper_coordinator_api.operator_support import (
    answered,
    judge_caller,
    read_message,
    refused,
    seams_of,
    unimplemented,
)
from hostkeeper_coordinator_api.refusals import SVC_ROLLOUTS

comptime _R = RolloutsRefusal


struct _Target(Copyable, Movable):
    """A plan a call acts on: the definition of its service, and the host group it is kept in (with the group as listed), none
    for a plan of the rollout file."""

    var def_: ServiceDef
    var group: Optional[GroupName]
    var listed: Optional[HostGroup]

    def __init__(out self, var def_: ServiceDef, var group: Optional[GroupName], var listed: Optional[HostGroup]):
        self.def_ = def_^
        self.group = group^
        self.listed = listed^


def _written(why: OpsError) -> OperatorRefused:
    """The refusal of a change that was not written."""
    return ops_refusal(why, _R.ROLLOUTS_REFUSAL_STORE_FAILED, _R.ROLLOUTS_REFUSAL_AUDIT_UNAVAILABLE)


def _is_bad(bad: List[Version], version: Version) -> Bool:
    """Whether `version` is among the versions marked bad."""
    for i in range(len(bad)):
        if bad[i] == version:
            return True
    return False


def _plan_of[B: Backend](c: Coordinator[B], fleet: Fleet, target: _Target) -> Optional[RolloutPlan]:
    """The plan of `target` as it stands now, for an answer; none when its service has no desired version."""
    var held = of_def(c.core.desired, target.def_)
    if not held:
        return Optional[RolloutPlan]()
    var ops = c.core.ops.state()
    var services = c.core.services.copy()
    if target.group and target.listed:
        services = services_of(
            target.group.value().copy(), target.listed.value().copy(), c.core.services, ops, List[Leaving]()
        )
    var wants = c.core.desired_for(services)
    return plan_in(
        target.def_, services, Optional[Desired](desired_of(held.value())), wants, ops, fleet, c.core.now()
    )


def _one[B: Backend](c: Coordinator[B], def_: ServiceDef, named: String) raises OperatorRefused -> _Target:
    """The plan a call that acts on one acts on: the one of the rollout file, or, in a coordinator that holds a host group, the
    one of the group named or of the only group that lists the package."""
    if not c.core.in_group_mode():
        return _Target(def_.copy(), Optional[GroupName](), Optional[HostGroup]())
    var failure = Optional[OperatorRefused]()
    var found = Optional[_Target]()
    try:
        var one = reach_one(c.core.desired.held_copy().host_groups.groups, c.core.ops.state(), c.core.services, def_.name, named)
        found = Optional[_Target](_Target(one.def_.copy(), Optional[GroupName](one.name.copy()), Optional[HostGroup](one.listed.copy())))
    except unique:
        failure = Optional[OperatorRefused](OperatorRefused(rollouts_refusal(unique)))
    if failure:
        raise failure.take()
    return found.take()


def _checked[
    B: Backend
](c: Coordinator[B], service: String, reason: String, host_group: String) raises OperatorRefused -> _Checked:
    """The definition of `service` and the reason as trimmed, as every call reads them first."""
    if len(host_group.as_bytes()) > 0 and not c.core.in_group_mode():
        raise OperatorRefused(_R.ROLLOUTS_REFUSAL_NOT_IN_HOST_GROUP)
    var def_ = package_def(c, service)
    if not def_:
        raise OperatorRefused(_R.ROLLOUTS_REFUSAL_UNKNOWN_SERVICE)
    var why = valid_reason(reason)
    if not why:
        raise OperatorRefused(_R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
    return _Checked(def_.take(), why.take())


struct _Checked(Copyable, Movable):
    """What every call reads first of its request."""

    var def_: ServiceDef
    var why: String

    def __init__(out self, var def_: ServiceDef, var why: String):
        self.def_ = def_^
        self.why = why^


def _advance_locked[
    B: Backend
](
    c: Coordinator[B], mut state: FleetState, by: Operator, def_: ServiceDef, why: String, named: String
) raises OperatorRefused -> AdvanceResponse:
    var target = _one(c, def_, named)
    var service = def_.name.copy()
    var held = of_def(c.core.desired, target.def_)
    if not held:
        raise OperatorRefused(_R.ROLLOUTS_REFUSAL_NO_DESIRED)
    var want = desired_of(held.value())
    var now = c.core.now()
    var snapshot = c.core.ops.state()
    var marks = snapshot.marks_in(target.group, service)
    var kept_now = snapshot.rollout_in(target.group, service)
    var kept_view = Optional[Rollout]()
    if kept_now:
        kept_view = Optional[Rollout](rollout_of(kept_now.value()))
    var view = View.effective(target.def_, want, kept_view, state.fleet, now)
    var stopped = stops(marks, want.version) or _is_bad(marks.bad, want.version)
    var waiting = view.wait(target.def_, want, state.fleet, now)
    var manual = Bool(waiting) and waiting.value() == Wait.MANUAL_ADVANCE
    if stopped or state.fleet.is_quiet(now) or not manual:
        raise OperatorRefused(_R.ROLLOUTS_REFUSAL_NOT_WAITING)
    var reached = reach(target.def_, want, view^, True, state.fleet, now)
    if not reached:
        raise OperatorRefused(_R.ROLLOUTS_REFUSAL_NOT_WAITING)
    var view_now = reached.take()
    var record = kept(view_now)
    var audit = audit_about(by, String("rollout_advance"), service, String(entered(service, view_now), ": ", why))
    if target.group:
        audit.host_group = Optional[String](target.group.value().as_str())
    var failure = Optional[OperatorRefused]()
    var done = Optional[AuditEntry]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        open.state.set_rollout_in(target.group, service, record^)
        done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except err:
        failure = Optional[OperatorRefused](_written(err))
    if failure:
        raise failure.take()
    state.fleet.set_marks(marks_of(c.core.ops.state()))
    return AdvanceResponse(Optional[ProtoEntry](entry_proto(done.value())), _plan_of(c, state.fleet, target))


def rollout_advance[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, by: Operator, request: AdvanceRequest) raises OperatorRefused -> AdvanceResponse:
    """`Rollouts.Advance` (the module's header). Refused as `not_in_host_group`, `unknown_service`, `invalid_request`,
    `ambiguous_host_group`, `no_desired`, `not_waiting`, `store_failed` and `audit_unavailable`."""
    var checked = _checked(c, request.service, request.reason, request.host_group)
    # The fleet's lock first: CI's set of a desired state holds it, so the version read is the one the plan stands for until the call
    # returns.
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    var failure = Optional[OperatorRefused]()
    var answer = Optional[AdvanceResponse]()
    try:
        answer = Optional[AdvanceResponse](
            _advance_locked(c, state, by, checked.def_, checked.why, request.host_group)
        )
    except err:
        failure = Optional[OperatorRefused](err^)
    c.core.put_state(state^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return answer.take()


def _pause_targets[
    B: Backend
](c: Coordinator[B], def_: ServiceDef, named: String) raises OperatorRefused -> List[_Target]:
    """The plans a `Pause` acts on: the one of the rollout file, or the plan of every group that lists the package (the one group
    named, when one is)."""
    var out = List[_Target]()
    if not c.core.in_group_mode():
        out.append(_Target(def_.copy(), Optional[GroupName](), Optional[HostGroup]()))
        return out^
    var failure = Optional[OperatorRefused]()
    try:
        var found = reach_groups(
            c.core.desired.held_copy().host_groups.groups, c.core.ops.state(), c.core.services, def_.name, named
        )
        for i in range(len(found)):
            out.append(
                _Target(found[i].def_.copy(), Optional[GroupName](found[i].name.copy()), Optional[HostGroup](found[i].listed.copy()))
            )
    except missed:
        failure = Optional[OperatorRefused](OperatorRefused(rollouts_refusal(Unique.of_missed(missed))))
    if failure:
        raise failure.take()
    return out^


def _pause_locked[
    B: Backend
](
    c: Coordinator[B], mut state: FleetState, by: Operator, def_: ServiceDef, why: String, named: String
) raises OperatorRefused -> PauseResponse:
    var targets = _pause_targets(c, def_, named)
    var service = def_.name.copy()
    var failure = Optional[OperatorRefused]()
    var entries = List[AuditEntry]()
    var landed = List[AuditEntry]()
    try:
        var open = c.core.ops.open_change(Write.AFTER_MEMORY)
        for i in range(len(targets)):
            var group = targets[i].group.copy()
            var rollout = StoreRollout()
            var held = open.state.rollout_in(group, service)
            if held:
                rollout = held.take()
            if rollout.paused:
                continue
            rollout.paused = Optional[StorePause](StorePause(by.name(), why.copy()))
            open.state.set_rollout_in(group, service, rollout^)
            var audit = audit_about(by, String("rollout_pause"), service, why.copy())
            if group:
                audit.host_group = Optional[String](group.value().as_str())
            entries.append(audit^)
        if len(entries) == 0:
            c.core.ops.abandon(open^)
            failure = Optional[OperatorRefused](OperatorRefused(_R.ROLLOUTS_REFUSAL_ALREADY_PAUSED))
        else:
            landed = c.core.ops.land_many(open^, entries^)
    except err:
        failure = Optional[OperatorRefused](_written(err))
    if failure:
        raise failure.take()
    state.fleet.set_marks(marks_of(c.core.ops.state()))
    var first = landed[0].copy()
    var plan = Optional[RolloutPlan]()
    for i in range(len(targets)):
        var same = Bool(first.host_group) == Bool(targets[i].group)
        if same and targets[i].group:
            same = first.host_group.value() == targets[i].group.value().as_str()
        if same:
            plan = _plan_of(c, state.fleet, targets[i])
            break
    return PauseResponse(Optional[ProtoEntry](entry_proto(first)), plan^)


def rollout_pause[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, by: Operator, request: PauseRequest) raises OperatorRefused -> PauseResponse:
    """`Rollouts.Pause` (the module's header), written memory first. Refused as `not_in_host_group`, `unknown_service`,
    `invalid_request`, `already_paused`, `store_failed`."""
    var checked = _checked(c, request.service, request.reason, request.host_group)
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    var failure = Optional[OperatorRefused]()
    var answer = Optional[PauseResponse]()
    try:
        answer = Optional[PauseResponse](
            _pause_locked(c, state, by, checked.def_, checked.why, request.host_group)
        )
    except err:
        failure = Optional[OperatorRefused](err^)
    c.core.put_state(state^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return answer.take()


def _resume_locked[
    B: Backend
](
    c: Coordinator[B], mut state: FleetState, by: Operator, def_: ServiceDef, why: String, named: String
) raises OperatorRefused -> ResumeResponse:
    var target = _one(c, def_, named)
    var service = def_.name.copy()
    var audit = audit_about(by, String("rollout_resume"), service, why.copy())
    if target.group:
        audit.host_group = Optional[String](target.group.value().as_str())
    var failure = Optional[OperatorRefused]()
    var done = Optional[AuditEntry]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var held = open.state.rollout_in(target.group, service)
        if not held or not held.value().paused:
            c.core.ops.abandon(open^)
            failure = Optional[OperatorRefused](OperatorRefused(_R.ROLLOUTS_REFUSAL_NOT_PAUSED))
        else:
            var rollout = held.take()
            rollout.paused = Optional[StorePause]()
            if rollout.is_empty() and not target.group:
                _ = open.state.rollouts.remove(service)
            else:
                open.state.set_rollout_in(target.group, service, rollout^)
            done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except err:
        failure = Optional[OperatorRefused](_written(err))
    if failure:
        raise failure.take()
    state.fleet.set_marks(marks_of(c.core.ops.state()))
    return ResumeResponse(Optional[ProtoEntry](entry_proto(done.value())), _plan_of(c, state.fleet, target))


def rollout_resume[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, by: Operator, request: ResumeRequest) raises OperatorRefused -> ResumeResponse:
    """`Rollouts.Resume` (the module's header). Refused as `not_in_host_group`, `unknown_service`, `invalid_request`,
    `ambiguous_host_group`, `not_paused`, `store_failed` and `audit_unavailable`."""
    var checked = _checked(c, request.service, request.reason, request.host_group)
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    var failure = Optional[OperatorRefused]()
    var answer = Optional[ResumeResponse]()
    try:
        answer = Optional[ResumeResponse](
            _resume_locked(c, state, by, checked.def_, checked.why, request.host_group)
        )
    except err:
        failure = Optional[OperatorRefused](err^)
    c.core.put_state(state^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return answer.take()


def rollouts_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """The `Rollouts` service: the method `method`, called by `caller`, with the request bytes `message`."""
    if method != "Advance" and method != "Pause" and method != "Resume":
        return unimplemented()
    var denied = judge_caller(SVC_ROLLOUTS, caller)
    if denied:
        return denied.take()
    var seams = seams_of(api)
    var failure = Optional[OperatorRefused]()
    if method == "Advance":
        var request = read_message[AdvanceRequest](message)
        if not request:
            return refused(SVC_ROLLOUTS, _R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
        try:
            return answered(rollout_advance(api.coordinator, seams, operator_for(caller), request.take()))
        except err:
            failure = Optional[OperatorRefused](err^)
    elif method == "Pause":
        var request = read_message[PauseRequest](message)
        if not request:
            return refused(SVC_ROLLOUTS, _R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
        try:
            return answered(rollout_pause(api.coordinator, seams, operator_for(caller), request.take()))
        except err:
            failure = Optional[OperatorRefused](err^)
    else:
        var request = read_message[ResumeRequest](message)
        if not request:
            return refused(SVC_ROLLOUTS, _R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
        try:
            return answered(rollout_resume(api.coordinator, seams, operator_for(caller), request.take()))
        except err:
            failure = Optional[OperatorRefused](err^)
    return refused(SVC_ROLLOUTS, failure.value().number)
