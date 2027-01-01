# =============================================================================
# rollouts_calls.mojo -- `Rollouts.Advance`, `Rollouts.Pause` and `Rollouts.Resume` of the plans of the rollout file's services.
# =============================================================================
#
# The port of `rollout_advance`, `rollout_pause`, `rollout_resume` and `plan_now` of `impl Coordinator` in
# crates/hostkeeper-coordinator/src/rollouts.rs, for a coordinator that holds no host group (a coordinator that holds one takes
# these calls to the groups package's `group_rollouts`, which is also where the dispatch is made). `Advance` enters the next
# stage of a plan that waits for an operator, and every stage after it the plan may then enter by itself; `Pause` pauses the plan
# of a service whatever its desired version, written memory first, so that it stands even when its audit line cannot be appended;
# `Resume` lifts the pause, and keeps no empty position. Each is one audit entry under the operator's token name
# (`rollout_advance`, `rollout_pause`, `rollout_resume`), and answers the entry and the plan as it stands then.
#
# They refuse, before anything changes: a caller that is no operator (`unauthorized`, `forbidden`); a request that names a host
# group (`not_in_host_group`); a service the rollout file does not define (`unknown_service`); a reason that is none
# (`invalid_request`). `Advance` also: a service with no desired version (`no_desired`), and a plan that does not wait for an
# Advance, or is paused, halted, held by a bad version or quiet (`not_waiting`). `Pause`: a plan paused already
# (`already_paused`); `Resume`: a plan that is not paused (`not_paused`). A change that is not written is `store_failed`, one
# whose audit line is not is `audit_unavailable` (an `Advance` and a `Resume` change nothing then; a `Pause` stands).
#
# The fleet's lock is taken first and held to the end, as for CI's set of a desired state, so the version read is the one the
# plan stands for until the call returns.
#
# Differences from the Rust: free functions over the `Core` taking the `Seams` the fleet's lock reads; a refusal is raised as a
# `RolloutsRefused` carrying the proto's enum; the closures of `try_change` and `decide_change` are the open and land pair of
# the ops store (an open change is abandoned by a refusal); `with_live_rollouts` and `with_quiet` are builders of `Core`.
# =============================================================================

from log import ArgStr, Field, error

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

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.rollouts import Pause as StorePause, Rollout as StoreRollout

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.rollouts import Rollout
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.stage_types import Wait
from hostkeeper_decide.stages import View, reach

from hostkeeper_coordinator_fleet.bridge import desired_of, marks_of, rollout_of
from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, refusal_of, valid_reason
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.halt import stops
from hostkeeper_coordinator_fleet.rollouts_advance import entered, kept
from hostkeeper_coordinator_fleet.rollouts_plan import plan_in
from hostkeeper_coordinator_fleet.seams import Seams


struct RolloutsRefused(Copyable, Movable, Writable):
    """Why a call of `Rollouts` refused: the refusal enum of the proto."""

    var refusal: RolloutsRefusal

    def __init__(out self, number: Int):
        self.refusal = RolloutsRefusal(number)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("rollouts refusal ", self.refusal.value)


def rollouts_refusal_of(why: OpsError) -> Int:
    """The number of the refusal for a change that could not be written: `audit_unavailable` when its audit line could not be
    appended, `store_failed` for any other failure (`From<OpsError> for RolloutsRefusal`)."""
    error["an operator's change could not be written: nothing changed", "hostkeeper_coordinator_fleet.rollouts_calls"](
        Field("why", ArgStr(String(why)))
    )
    if why.kind == OpsError.AUDIT_UNAVAILABLE:
        return RolloutsRefusal.ROLLOUTS_REFUSAL_AUDIT_UNAVAILABLE
    return RolloutsRefusal.ROLLOUTS_REFUSAL_STORE_FAILED


def operator_of(caller: Caller) raises RolloutsRefused -> Operator:
    """The operator `caller` is: `unauthorized` for none and `forbidden` for a CI token."""
    try:
        return caller.operator()
    except denied:
        raise RolloutsRefused(refusal_of[RolloutsRefusal](denied).value)


def entry_by[A: AuditBy](by: A, action: String, service: String, var reason: String) -> AuditEntry:
    """The audit entry of `action` by `by` about `service`, with `reason` (`reconcile::entry`)."""
    var out = AuditEntry.of(by, action)
    out.service = Optional[String](service.copy())
    out.reason = Optional[String](reason^)
    return out^


def plan_now[B: Backend](c: Core[B], def_: ServiceDef, fleet: Fleet) -> Optional[RolloutPlan]:
    """The plan of `def_` as it stands now, for an answer; none when the service has no desired version."""
    var held = c.desired.get(def_.name)
    var want = Optional[Desired]()
    if held:
        want = Optional[Desired](desired_of(held.value()))
    return plan_in(def_, c.services, want, c.desired_for(c.services), c.ops.state(), fleet, c.now())


def _checked[B: Backend](c: Core[B], request_service: String, reason: String) raises RolloutsRefused -> Tuple[ServiceDef, String]:
    """The service the rollout file defines under `request_service`, and the reason trimmed: the checks every call makes
    before it takes the fleet's lock."""
    var def_ = c.services.get(request_service)
    if not def_:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_UNKNOWN_SERVICE)
    var why = valid_reason(reason)
    if not why:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_INVALID_REQUEST)
    return (def_.take(), why.take())


def _advance_locked[B: Backend](
    c: Core[B], by: Operator, def_: ServiceDef, why: String, mut state: FleetState
) raises RolloutsRefused -> AdvanceResponse:
    var held = c.desired.get(def_.name)
    if not held:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_NO_DESIRED)
    var want = desired_of(held.value())
    var now = c.now()
    var marks = c.ops.marks(def_.name)
    var kept_now = c.ops.state().rollout_in(Optional[GroupName](), def_.name)
    var kept_view = Optional[Rollout]()
    if kept_now:
        kept_view = Optional[Rollout](rollout_of(kept_now.value()))
    var view = View.effective(def_, want, kept_view, state.fleet, now)
    var stopped = stops(marks, want.version)
    for i in range(len(marks.bad)):
        if marks.bad[i] == want.version:
            stopped = True
    var next = view.wait(def_, want, state.fleet, now)
    var waiting = Bool(next) and next.value() == Wait.MANUAL_ADVANCE
    if stopped or state.fleet.is_quiet(now) or not waiting:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_WAITING)
    var reached = reach(def_, want, view^, True, state.fleet, now)
    if not reached:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_WAITING)
    var entering = reached.take()
    var record = kept(entering)
    var audit = entry_by(by, String("rollout_advance"), def_.name, String(entered(def_.name, entering), ": ", why))
    var done: AuditEntry
    try:
        var open = c.ops.open_change(Write.BEFORE_MEMORY)
        open.state.set_rollout_in(Optional[GroupName](), def_.name, record^)
        done = c.ops.land(open^, audit^)
    except failed:
        raise RolloutsRefused(rollouts_refusal_of(failed))
    state.fleet.set_marks(marks_of(c.ops.state()))
    return AdvanceResponse(Optional[ProtoEntry](entry_proto(done)), plan_now(c, def_, state.fleet))


def rollout_advance[
    B: Backend, S: Seams
](c: Core[B], mut seams: S, caller: Caller, request: AdvanceRequest) raises RolloutsRefused -> AdvanceResponse:
    """`Rollouts.Advance` of a service of the rollout file: enters the next stage of a plan that waits for an operator, and
    every stage after it the plan may then enter by itself. Refused: `unauthorized`, `forbidden`, `not_in_host_group`,
    `unknown_service`, `invalid_request` (the reason), `no_desired`, `not_waiting` (the plan is paused, halted, quiet, or does
    not wait for an Advance), `store_failed`, `audit_unavailable`. A refused call changes nothing."""
    var by = operator_of(caller)
    if len(request.host_group.as_bytes()) > 0:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_IN_HOST_GROUP)
    var checked = _checked(c, request.service, request.reason)
    c.lock_fleet(seams)
    var state = c.take_state()
    var failure = Optional[RolloutsRefused]()
    var answer = Optional[AdvanceResponse]()
    try:
        answer = Optional[AdvanceResponse](_advance_locked(c, by, checked[0], checked[1], state))
    except e:
        failure = Optional[RolloutsRefused](e^)
    c.put_state(state^)
    c.unlock_fleet()
    if failure:
        raise failure.take()
    return answer.take()


def _pause_locked[B: Backend](
    c: Core[B], by: Operator, def_: ServiceDef, why: String, mut state: FleetState
) raises RolloutsRefused -> PauseResponse:
    var audit = entry_by(by, String("rollout_pause"), def_.name, why)
    var already = False
    var done = Optional[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = c.ops.open_change(Write.AFTER_MEMORY)
        var rollout = open.state.rollout_in(Optional[GroupName](), def_.name).or_else(StoreRollout())
        if rollout.paused:
            already = True
            c.ops.abandon(open^)
        else:
            rollout.paused = Optional[StorePause](StorePause(by.name(), why))
            open.state.set_rollout_in(Optional[GroupName](), def_.name, rollout^)
            done = Optional[AuditEntry](c.ops.land(open^, audit^))
    except e:
        failure = Optional[OpsError](e^)
    if already:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_ALREADY_PAUSED)
    if failure:
        raise RolloutsRefused(rollouts_refusal_of(failure.take()))
    state.fleet.set_marks(marks_of(c.ops.state()))
    return PauseResponse(Optional[ProtoEntry](entry_proto(done.take())), plan_now(c, def_, state.fleet))


def rollout_pause[
    B: Backend, S: Seams
](c: Core[B], mut seams: S, caller: Caller, request: PauseRequest) raises RolloutsRefused -> PauseResponse:
    """`Rollouts.Pause` of a service of the rollout file: pauses its plan, whatever its desired version: no host that has not
    started is ordered until `Rollouts.Resume`. Written memory first: it stands even when its audit line cannot be appended.
    Refused: `unauthorized`, `forbidden`, `not_in_host_group`, `unknown_service`, `invalid_request` (the reason),
    `already_paused`, `store_failed`."""
    var by = operator_of(caller)
    if len(request.host_group.as_bytes()) > 0:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_IN_HOST_GROUP)
    var checked = _checked(c, request.service, request.reason)
    c.lock_fleet(seams)
    var state = c.take_state()
    var failure = Optional[RolloutsRefused]()
    var answer = Optional[PauseResponse]()
    try:
        answer = Optional[PauseResponse](_pause_locked(c, by, checked[0], checked[1], state))
    except e:
        failure = Optional[RolloutsRefused](e^)
    c.put_state(state^)
    c.unlock_fleet()
    if failure:
        raise failure.take()
    return answer.take()


def _resume_locked[B: Backend](
    c: Core[B], by: Operator, def_: ServiceDef, why: String, mut state: FleetState
) raises RolloutsRefused -> ResumeResponse:
    var audit = entry_by(by, String("rollout_resume"), def_.name, why)
    var not_paused = False
    var done = Optional[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = c.ops.open_change(Write.BEFORE_MEMORY)
        var rollout = open.state.rollouts.get(def_.name)
        if not rollout or not rollout.value().paused:
            not_paused = True
            c.ops.abandon(open^)
        else:
            var left = rollout.take()
            left.paused = Optional[StorePause]()
            if left.is_empty():
                _ = open.state.rollouts.remove(def_.name)
            else:
                _ = open.state.rollouts.insert(def_.name, left^)
            done = Optional[AuditEntry](c.ops.land(open^, audit^))
    except e:
        failure = Optional[OpsError](e^)
    if not_paused:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_PAUSED)
    if failure:
        raise RolloutsRefused(rollouts_refusal_of(failure.take()))
    state.fleet.set_marks(marks_of(c.ops.state()))
    return ResumeResponse(Optional[ProtoEntry](entry_proto(done.take())), plan_now(c, def_, state.fleet))


def rollout_resume[
    B: Backend, S: Seams
](c: Core[B], mut seams: S, caller: Caller, request: ResumeRequest) raises RolloutsRefused -> ResumeResponse:
    """`Rollouts.Resume` of a service of the rollout file: lifts the pause of its plan, which goes on from where it stands,
    and keeps no empty position. Refused: `unauthorized`, `forbidden`, `not_in_host_group`, `unknown_service`,
    `invalid_request` (the reason), `not_paused`, `store_failed`, `audit_unavailable`."""
    var by = operator_of(caller)
    if len(request.host_group.as_bytes()) > 0:
        raise RolloutsRefused(RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_IN_HOST_GROUP)
    var checked = _checked(c, request.service, request.reason)
    c.lock_fleet(seams)
    var state = c.take_state()
    var failure = Optional[RolloutsRefused]()
    var answer = Optional[ResumeResponse]()
    try:
        answer = Optional[ResumeResponse](_resume_locked(c, by, checked[0], checked[1], state))
    except e:
        failure = Optional[RolloutsRefused](e^)
    c.put_state(state^)
    c.unlock_fleet()
    if failure:
        raise failure.take()
    return answer.take()
