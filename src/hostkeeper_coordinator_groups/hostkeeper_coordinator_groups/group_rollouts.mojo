# =============================================================================
# group_rollouts.mojo -- `Rollouts.Advance`, `Pause` and `Resume`, for a coordinator that holds host groups or none.
# =============================================================================
#
# The port of `advance_in_groups`, `pause_in_groups`, `resume_in_groups` and `group_plan` of
# crates/hostkeeper-coordinator/src/group_rollouts.rs (docs/design/hostgroups.md, section 4), and of the dispatch of
# `rollout_advance`, `rollout_pause` and `rollout_resume` of rollouts.rs: a coordinator that holds a host group acts on the plan
# of a (group, package), kept in the group's marks; one that holds none takes the call to the fleet package's `rollouts_calls`.
#
# A call names its group in `host_group`. `Pause` with none pauses the plan of every group that lists the package, in one change,
# and skips a group already paused (the incident's stop is not refused for one plan that stood already; `already_paused` is the
# answer when none was left to pause). `Advance` and `Resume` with none act on the only group that lists the package
# (`ambiguous_host_group` when more do). A group that does not exist, or does not list the package, or a package no group lists,
# is `not_in_host_group`; a name that is no group name is `invalid_request`. Each plan paused, resumed or advanced is one audit
# entry naming its group. The answer holds the first entry, and the plan of its group after the change.
#
# Differences from the Rust: free functions over the `Coordinator` taking the `Seams` the fleet's lock reads; a refusal is raised as
# the fleet package's `RolloutsRefused`; the closures of `try_change` and `decide_changes` are the open and land pair of the ops
# store (`land_many` for the entries of a pause), an open change being abandoned by a refusal.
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

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.rollouts import Pause as StorePause, Rollout as StoreRollout

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.group_scope import Leaving
from hostkeeper_decide.rollouts import Rollout
from hostkeeper_decide.stage_types import Wait
from hostkeeper_decide.stages import View
from hostkeeper_decide.stages import reach as plan_reach

from hostkeeper_coordinator_fleet.bridge import desired_of, marks_of, rollout_of
from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, valid_reason
from hostkeeper_coordinator_fleet.desired_groups import group_desired
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.halt import stops
from hostkeeper_coordinator_fleet.rollouts_advance import entered, kept
from hostkeeper_coordinator_fleet.rollouts_calls import (
    RolloutsRefused,
    entry_by,
    operator_of,
    rollout_advance as advance_of_file,
    rollout_pause as pause_of_file,
    rollout_resume as resume_of_file,
    rollouts_refusal_of,
)
from hostkeeper_coordinator_fleet.rollouts_plan import plan_in
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_decide import services_of
from hostkeeper_coordinator_groups.group_reach import (
    Missed,
    Reached,
    Unique,
    package_def,
    reach,
    reach_one,
    rollouts_refusal,
)


def group_plan[B: Backend](c: Coordinator[B], one: Reached, fleet: Fleet) -> Optional[RolloutPlan]:
    """The plan of the package of `one` in its group as it stands now, for an answer; none when the group has no desired version
    of it."""
    var ops = c.core.ops.state()
    var services = services_of(one.name, one.listed, c.core.services, ops, List[Leaving]())
    var held = group_desired(c.core.desired, one.name, one.def_.name)
    var want = Optional[Desired]()
    if held:
        want = Optional[Desired](desired_of(held.value()))
    return plan_in(one.def_, services, want, c.core.desired_for(services), ops, fleet, c.core.now())


def _package(c: Coordinator, service: String, reason: String) raises RolloutsRefused -> Tuple[String, String]:
    """The name of the package `service` names, and the reason trimmed: the checks every call makes before it takes the fleet's
    lock."""
    var def_ = package_def(c, service)
    if not def_:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_UNKNOWN_SERVICE)
    var why = valid_reason(reason)
    if not why:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_INVALID_REQUEST)
    return (def_.take().name.copy(), why.take())


def _one[B: Backend](c: Coordinator[B], service: String, host_group: String) raises RolloutsRefused -> Reached:
    """The one group a call about `service` that names `host_group` (empty: none) acts on."""
    var groups = c.core.desired.held_copy().host_groups.groups.copy()
    try:
        return reach_one(groups, c.core.ops.state(), c.core.services, service, host_group)
    except unique:
        raise RolloutsRefused(rollouts_refusal(unique))


def _advance_locked[B: Backend](
    c: Coordinator[B], by: Operator, service: String, why: String, host_group: String, mut state: FleetState
) raises RolloutsRefused -> AdvanceResponse:
    var one = _one(c, service, host_group)
    var held = group_desired(c.core.desired, one.name, service)
    if not held:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_NO_DESIRED)
    var want = desired_of(held.value())
    var now = c.core.now()
    var group = Optional[GroupName](one.name.copy())
    var ops = c.core.ops.state()
    var marks = ops.marks_in(group, service)
    var kept_now = ops.rollout_in(group, service)
    var kept_view = Optional[Rollout]()
    if kept_now:
        kept_view = Optional[Rollout](rollout_of(kept_now.value()))
    var view = View.effective(one.def_, want, kept_view, state.fleet, now)
    var stopped = stops(marks, want.version)
    for i in range(len(marks.bad)):
        if marks.bad[i] == want.version:
            stopped = True
    var next = view.wait(one.def_, want, state.fleet, now)
    var waiting = Bool(next) and next.value() == Wait.MANUAL_ADVANCE
    if stopped or state.fleet.is_quiet(now) or not waiting:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_WAITING)
    var reached = plan_reach(one.def_, want, view^, True, state.fleet, now)
    if not reached:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_WAITING)
    var entering = reached.take()
    var record = kept(entering)
    var audit = entry_by(by, String("rollout_advance"), service, String(entered(service, entering), ": ", why))
    audit.host_group = Optional[String](one.name.as_str())
    var done: AuditEntry
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        open.state.set_rollout_in(group, service, record^)
        done = c.core.ops.land(open^, audit^)
    except failed:
        raise RolloutsRefused(rollouts_refusal_of(failed))
    state.fleet.set_marks(marks_of(c.core.ops.state()))
    return AdvanceResponse(Optional[ProtoEntry](entry_proto(done)), group_plan(c, one, state.fleet))


def advance_in_groups[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, by: Operator, request: AdvanceRequest) raises RolloutsRefused -> AdvanceResponse:
    """`Rollouts.Advance` for a coordinator that holds a host group: enters the stage the group's plan waits at. Refused as the
    call of a service of the rollout file is, and `ambiguous_host_group`, `not_in_host_group`."""
    var checked = _package(c, request.service, request.reason)
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    var failure = Optional[RolloutsRefused]()
    var answer = Optional[AdvanceResponse]()
    try:
        answer = Optional[AdvanceResponse](_advance_locked(c, by, checked[0], checked[1], request.host_group, state))
    except e:
        failure = Optional[RolloutsRefused](e^)
    c.core.put_state(state^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return answer.take()


def _pause_locked[B: Backend](
    c: Coordinator[B], by: Operator, service: String, why: String, host_group: String, mut state: FleetState
) raises RolloutsRefused -> PauseResponse:
    var reached: List[Reached]
    try:
        reached = reach(
            c.core.desired.held_copy().host_groups.groups.copy(), c.core.ops.state(), c.core.services, service, host_group
        )
    except missed:
        raise RolloutsRefused(rollouts_refusal(Unique.of_missed(missed)))
    var entries = List[AuditEntry]()
    var none_left = False
    var done = List[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = c.core.ops.open_change(Write.AFTER_MEMORY)
        for i in range(len(reached)):
            var group = Optional[GroupName](reached[i].name.copy())
            var rollout = open.state.rollout_in(group, service).or_else(StoreRollout())
            if rollout.paused:
                continue
            rollout.paused = Optional[StorePause](StorePause(by.name(), why))
            open.state.set_rollout_in(group, service, rollout^)
            var audit = entry_by(by, String("rollout_pause"), service, why)
            audit.host_group = Optional[String](reached[i].name.as_str())
            entries.append(audit^)
        if len(entries) == 0:
            none_left = True
            c.core.ops.abandon(open^)
        else:
            done = c.core.ops.land_many(open^, entries^)
    except e:
        failure = Optional[OpsError](e^)
    if none_left:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_ALREADY_PAUSED)
    if failure:
        raise RolloutsRefused(rollouts_refusal_of(failure.take()))
    state.fleet.set_marks(marks_of(c.core.ops.state()))
    var plan = Optional[RolloutPlan]()
    for i in range(len(reached)):
        if done[0].host_group and done[0].host_group.value() == reached[i].name.as_str():
            plan = group_plan(c, reached[i], state.fleet)
            break
    return PauseResponse(Optional[ProtoEntry](entry_proto(done[0])), plan^)


def pause_in_groups[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, by: Operator, request: PauseRequest) raises RolloutsRefused -> PauseResponse:
    """`Rollouts.Pause` for a coordinator that holds a host group: pauses the plan of the package in the group it names, or in
    every group that lists it when it names none. Refused as the call of a service of the rollout file is, and
    `not_in_host_group`."""
    var checked = _package(c, request.service, request.reason)
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    var failure = Optional[RolloutsRefused]()
    var answer = Optional[PauseResponse]()
    try:
        answer = Optional[PauseResponse](_pause_locked(c, by, checked[0], checked[1], request.host_group, state))
    except e:
        failure = Optional[RolloutsRefused](e^)
    c.core.put_state(state^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return answer.take()


def _resume_locked[B: Backend](
    c: Coordinator[B], by: Operator, service: String, why: String, host_group: String, mut state: FleetState
) raises RolloutsRefused -> ResumeResponse:
    var one = _one(c, service, host_group)
    var group = Optional[GroupName](one.name.copy())
    var audit = entry_by(by, String("rollout_resume"), service, why)
    audit.host_group = Optional[String](one.name.as_str())
    var not_paused = False
    var done = Optional[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var rollout = open.state.rollout_in(group, service)
        if not rollout or not rollout.value().paused:
            not_paused = True
            c.core.ops.abandon(open^)
        else:
            var left = rollout.take()
            left.paused = Optional[StorePause]()
            open.state.set_rollout_in(group, service, left^)
            done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except e:
        failure = Optional[OpsError](e^)
    if not_paused:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_PAUSED)
    if failure:
        raise RolloutsRefused(rollouts_refusal_of(failure.take()))
    state.fleet.set_marks(marks_of(c.core.ops.state()))
    return ResumeResponse(Optional[ProtoEntry](entry_proto(done.take())), group_plan(c, one, state.fleet))


def resume_in_groups[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, by: Operator, request: ResumeRequest) raises RolloutsRefused -> ResumeResponse:
    """`Rollouts.Resume` for a coordinator that holds a host group: lifts the pause of the plan of the package in the one group
    it names, or in the only group that lists it. Refused as the call of a service of the rollout file is, and
    `ambiguous_host_group`, `not_in_host_group`."""
    var checked = _package(c, request.service, request.reason)
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    var failure = Optional[RolloutsRefused]()
    var answer = Optional[ResumeResponse]()
    try:
        answer = Optional[ResumeResponse](_resume_locked(c, by, checked[0], checked[1], request.host_group, state))
    except e:
        failure = Optional[RolloutsRefused](e^)
    c.core.put_state(state^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return answer.take()


# ---- the calls: a coordinator that holds a host group acts on its plans, one that holds none on the rollout file's ----------------


def rollout_advance[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, caller: Caller, request: AdvanceRequest) raises RolloutsRefused -> AdvanceResponse:
    """`Rollouts.Advance`: enters the next stage of a plan that waits for an operator, and every stage after it the plan may then
    enter by itself."""
    var by = operator_of(caller)
    if c.core.in_group_mode():
        return advance_in_groups(c, seams, by, request)
    return advance_of_file(c.core, seams, caller, request)


def rollout_pause[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, caller: Caller, request: PauseRequest) raises RolloutsRefused -> PauseResponse:
    """`Rollouts.Pause`: pauses the plan of a service, whatever its desired version: no host that has not started is ordered
    until `Rollouts.Resume`. Written memory first: it stands even when its audit line cannot be appended."""
    var by = operator_of(caller)
    if c.core.in_group_mode():
        return pause_in_groups(c, seams, by, request)
    return pause_of_file(c.core, seams, caller, request)


def rollout_resume[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, caller: Caller, request: ResumeRequest) raises RolloutsRefused -> ResumeResponse:
    """`Rollouts.Resume`: lifts the pause of a service's plan, which goes on from where it stands."""
    var by = operator_of(caller)
    if c.core.in_group_mode():
        return resume_in_groups(c, seams, by, request)
    return resume_of_file(c.core, seams, caller, request)
