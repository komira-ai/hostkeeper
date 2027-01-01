# =============================================================================
# operator_holds.mojo -- the operator's marks of a release and holds of a service: `MarkBad`, `UnmarkBad`, `Hold` and `Unhold`.
# =============================================================================
#
# Ports `Coordinator::mark_bad`, `unmark_bad`, `hold` and `unhold` of crates/hostkeeper-coordinator/src/operator.rs (with `scope_of`
# and `entry`): the calls of `Releases` and `Services` that write a mark of a version or a hold to the operations state, with their
# audit entry, under the fleet's lock, so no heartbeat decides between the mark and its write. A refusal changes nothing.
#
# Differences from the Rust: the calls are free functions over the `Coordinator`, taking the seams the fleet's lock reads; a refusal
# is raised as `OperatorRefused` carrying the number of the proto refusal of the call's service; the call writes through an open
# change that a refusal abandons (the Rust's `try_change` closure); `MAX_HOLDS` is the store's cap (holds.rs), here.
# =============================================================================

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import (
    WholeFleet,
    HoldMark as ProtoHold,
    HoldRequest,
    HoldResponse,
    HoldScope as ProtoScope,
    MarkBadRequest,
    MarkBadResponse,
    ReleasesRefusal,
    ServicesRefusal,
    UnholdRequest,
    UnholdResponse,
    UnmarkBadRequest,
    UnmarkBadResponse,
)
from hostkeeper_wire import HostId, Version
from hostkeeper_wire.names import RoleName

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.halts import FailureAck
from hostkeeper_coordinator_store.holds import HoldMark, HoldScope
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_decide.services import ServiceDef
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_fleet.bridge import marks_of
from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, refusal_of, valid_reason
from hostkeeper_coordinator_fleet.release_beat import is_release_failure_beat
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_reach import names_no_group, package_def

comptime MAX_HOLDS: Int = 4096
"""The most holds the operations state keeps."""

comptime _R = ReleasesRefusal
comptime _S = ServicesRefusal


struct OperatorRefused(Copyable, Movable, Writable):
    """A call refused: `number` is the value of the refusal enum of the call's service."""

    var number: Int

    def __init__(out self, number: Int):
        self.number = number

    def write_to(self, mut writer: Some[Writer]):
        writer.write("refused ", self.number)


def ops_refusal(why: OpsError, store_failed: Int, audit_unavailable: Int) -> OperatorRefused:
    """The refusal for a change that was not written: `audit_unavailable` when its audit line could not be appended,
    `store_failed` for any other failure."""
    if why.kind == OpsError.AUDIT_UNAVAILABLE:
        return OperatorRefused(audit_unavailable)
    return OperatorRefused(store_failed)


def operator_for(caller: Caller) raises OperatorRefused -> Operator:
    """The operator `caller` is: `forbidden` for a CI token, `unauthorized` for none (every service's refusal enum numbers them 2
    and 1, so the answer is the same number for each)."""
    try:
        return caller.operator()
    except denied:
        raise OperatorRefused(refusal_of[ServicesRefusal](denied).value)


def scope_of(scope: Optional[ProtoScope]) -> Optional[HoldScope]:
    """The scope a request names; none when it names none or one that is not a host id or a role name."""
    if not scope:
        return Optional[HoldScope]()
    ref held = scope.value()
    if held._oneof0_case == 1:
        try:
            return Optional[HoldScope](HoldScope.host(HostId.parse(held.host.value()).as_str()))
        except _:
            return Optional[HoldScope]()
    if held._oneof0_case == 2:
        try:
            return Optional[HoldScope](HoldScope.role(RoleName.parse(held.role.value()).as_str()))
        except _:
            return Optional[HoldScope]()
    if held._oneof0_case == 3:
        return Optional[HoldScope](HoldScope.fleet())
    return Optional[HoldScope]()


def scope_proto(scope: HoldScope) -> ProtoScope:
    """The scope as the proto says it."""
    if scope.kind == HoldScope.HOST:
        return ProtoScope(1, Optional[String](scope.target.copy()), Optional[String](), Optional[WholeFleet]())
    if scope.kind == HoldScope.ROLE:
        return ProtoScope(2, Optional[String](), Optional[String](scope.target.copy()), Optional[WholeFleet]())
    return ProtoScope(3, Optional[String](), Optional[String](), Optional[WholeFleet](WholeFleet()))


def hold_proto(mark: HoldMark) -> ProtoHold:
    """The hold as the proto says it."""
    return ProtoHold(
        Optional[ProtoScope](scope_proto(mark.scope)), mark.service.copy(), mark.reason.copy(), mark.by.copy(), mark.at_unix
    )


def audit_about[A: AuditBy](by: A, action: String, service: String, var reason: String) -> AuditEntry:
    """An audit entry by `by` for `action` about `service`, with `reason`."""
    var entry = AuditEntry.of(by, action)
    entry.service = Optional[String](service.copy())
    entry.reason = Optional[String](reason^)
    return entry^


def _lifted[B: Backend](c: Coordinator[B]):
    """Gives the fleet the marks the operations state holds now, and takes the fleet's lock off."""
    var state = c.core.take_state()
    state.fleet.set_marks(marks_of(c.core.ops.state()))
    c.core.put_state(state^)
    c.core.unlock_fleet()


def _hold_change[B: Backend](
    c: Coordinator[B], var audit: AuditEntry, mark: HoldMark
) raises OperatorRefused -> AuditEntry:
    """Writes the hold `mark`, over a hold of its service and scope if there is one, with `audit`; none is written when the state
    is at the cap and the hold replaces nothing."""
    var capped = False
    var done = Optional[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var before = len(open.state.holds)
        var kept = List[HoldMark]()
        for i in range(len(open.state.holds)):
            if not (open.state.holds[i].service == mark.service and open.state.holds[i].scope == mark.scope):
                kept.append(open.state.holds[i].copy())
        if len(kept) == before and before >= MAX_HOLDS:
            capped = True
            c.core.ops.abandon(open^)
        else:
            kept.append(mark.copy())
            open.state.holds = kept^
            done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except e:
        failure = Optional[OpsError](e^)
    if capped:
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    if failure:
        raise ops_refusal(failure.take(), _S.SERVICES_REFUSAL_STORE_FAILED, _S.SERVICES_REFUSAL_AUDIT_UNAVAILABLE)
    return done.take()


def _hold_locked[B: Backend](
    c: Coordinator[B], by: Operator, def_name: String, scope: HoldScope, why: String
) raises OperatorRefused -> HoldResponse:
    if names_no_group(c, scope):
        raise OperatorRefused(_S.SERVICES_REFUSAL_UNKNOWN_HOST_GROUP)
    var mark = HoldMark(def_name.copy(), scope.copy(), why.copy(), by.by_name(), c.core.ops.unix_now())
    var audit = audit_about(by, "hold", def_name, scope.describe() + ": " + why)
    if scope.kind == HoldScope.HOST:
        audit.node_id = Optional[String](scope.target.copy())
    var done = _hold_change(c, audit^, mark)
    return HoldResponse(Optional[ProtoHold](hold_proto(mark)), Optional[ProtoEntry](entry_proto(done)))


def hold[B: Backend, S: Seams](
    c: Coordinator[B], mut seams: S, caller: Caller, request: HoldRequest
) raises OperatorRefused -> HoldResponse:
    """`Services.Hold`: the operator holds the service `request.service` on a scope (a host, a role or the fleet), and the
    fleet reads the hold from its next decision on. A hold of the same service and scope replaces its reason."""
    var by = operator_for(caller)
    var def_ = package_def(c, request.service)
    if not def_:
        raise OperatorRefused(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    var scope = scope_of(request.scope)
    if not scope:
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    var why = valid_reason(request.reason)
    if not why:
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    c.core.lock_fleet(seams)
    var failure = Optional[OperatorRefused]()
    var answer = Optional[HoldResponse]()
    try:
        answer = Optional[HoldResponse](_hold_locked(c, by, def_.value().name, scope.value(), why.value()))
    except e:
        failure = Optional[OperatorRefused](e^)
    if failure:
        c.core.unlock_fleet()
        raise failure.take()
    _lifted(c)
    return answer.take()


def _unhold_locked[B: Backend](
    c: Coordinator[B], by: Operator, def_name: String, scope: HoldScope, why: String
) raises OperatorRefused -> UnholdResponse:
    var audit = audit_about(by, "unhold", def_name, scope.describe() + ": " + why)
    if scope.kind == HoldScope.HOST:
        audit.node_id = Optional[String](scope.target.copy())
    var missing = False
    var done = Optional[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var kept = List[HoldMark]()
        for i in range(len(open.state.holds)):
            if not (open.state.holds[i].service == def_name and open.state.holds[i].scope == scope):
                kept.append(open.state.holds[i].copy())
        if len(kept) == len(open.state.holds):
            missing = True
            c.core.ops.abandon(open^)
        else:
            open.state.holds = kept^
            done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except e:
        failure = Optional[OpsError](e^)
    if missing:
        raise OperatorRefused(_S.SERVICES_REFUSAL_NOT_HELD)
    if failure:
        raise ops_refusal(failure.take(), _S.SERVICES_REFUSAL_STORE_FAILED, _S.SERVICES_REFUSAL_AUDIT_UNAVAILABLE)
    return UnholdResponse(Optional[ProtoEntry](entry_proto(done.take())))


def unhold[B: Backend, S: Seams](
    c: Coordinator[B], mut seams: S, caller: Caller, request: UnholdRequest
) raises OperatorRefused -> UnholdResponse:
    """`Services.Unhold`: the operator lifts the hold of the service on the scope; refused as `not_held` when none is held."""
    var by = operator_for(caller)
    var def_ = package_def(c, request.service)
    if not def_:
        raise OperatorRefused(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    var scope = scope_of(request.scope)
    if not scope:
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    var why = valid_reason(request.reason)
    if not why:
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    c.core.lock_fleet(seams)
    var failure = Optional[OperatorRefused]()
    var answer = Optional[UnholdResponse]()
    try:
        answer = Optional[UnholdResponse](_unhold_locked(c, by, def_.value().name, scope.value(), why.value()))
    except e:
        failure = Optional[OperatorRefused](e^)
    if failure:
        c.core.unlock_fleet()
        raise failure.take()
    _lifted(c)
    return answer.take()


def _marked(def_: ServiceDef, text: String) -> Optional[Version]:
    """The version `text` spells, when the service's version scheme parses it."""
    try:
        var version = Version.parse(text)
        if def_.version_scheme.parses(version):
            return Optional[Version](version^)
    except _:
        pass
    return Optional[Version]()


def _mark_change[B: Backend](
    c: Coordinator[B], var audit: AuditEntry, service: String, version: Version, marking: Bool, var acks: List[FailureAck]
) raises OperatorRefused -> AuditEntry:
    """Writes `version` into (when `marking`) or out of the versions marked bad of `service`, with `audit`; an unmark also
    acknowledges the failure reports `acks`. Refused as `already_bad` / `not_marked_bad` when the mark is as asked."""
    var refused = False
    var done = Optional[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var marks = open.state.services.get(service).or_else(ServiceOps())
        var present = False
        for i in range(len(marks.bad)):
            if marks.bad[i] == version:
                present = True
        if present == marking:
            refused = True
            c.core.ops.abandon(open^)
        else:
            if marking:
                marks.bad.append(version.copy())
            else:
                var bad = List[Version]()
                for i in range(len(marks.bad)):
                    if marks.bad[i] != version:
                        bad.append(marks.bad[i].copy())
                marks.bad = bad^
                var forced = List[Version]()
                for i in range(len(marks.bad_by_force)):
                    if marks.bad_by_force[i] != version:
                        forced.append(marks.bad_by_force[i].copy())
                marks.bad_by_force = forced^
                for i in range(len(acks)):
                    var kept = List[FailureAck]()
                    for j in range(len(marks.failure_acked)):
                        if marks.failure_acked[j].node_id != acks[i].node_id:
                            kept.append(marks.failure_acked[j].copy())
                    kept.append(acks[i].copy())
                    marks.failure_acked = kept^
            _ = open.state.services.insert(service, marks^)
            done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except e:
        failure = Optional[OpsError](e^)
    if refused:
        if marking:
            raise OperatorRefused(_R.RELEASES_REFUSAL_ALREADY_BAD)
        raise OperatorRefused(_R.RELEASES_REFUSAL_NOT_MARKED_BAD)
    if failure:
        raise ops_refusal(failure.take(), _R.RELEASES_REFUSAL_STORE_FAILED, _R.RELEASES_REFUSAL_AUDIT_UNAVAILABLE)
    return done.take()


def _marked_call[B: Backend, S: Seams](
    c: Coordinator[B],
    mut seams: S,
    caller: Caller,
    service: String,
    version_text: String,
    reason: String,
    marking: Bool,
) raises OperatorRefused -> AuditEntry:
    """The shared part of `MarkBad` and `UnmarkBad`: the checks, then the change under the fleet's lock."""
    var by = operator_for(caller)
    var def_ = package_def(c, service)
    if not def_:
        raise OperatorRefused(_R.RELEASES_REFUSAL_UNKNOWN_SERVICE)
    var version = _marked(def_.value(), version_text)
    if not version:
        raise OperatorRefused(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var why = valid_reason(reason)
    if not why:
        raise OperatorRefused(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    c.core.lock_fleet(seams)
    var acks = List[FailureAck]()
    if not marking:
        # The reports acknowledged are the ones the fleet holds at the lift.
        var state = c.core.take_state()
        var held = state.fleet.hosts_of(def_.value().name)
        c.core.put_state(state^)
        for i in range(len(held)):
            if is_release_failure_beat(held[i].host.beat, version.value()):
                var report = held[i].host.beat.last_update.copy()
                if report:
                    acks.append(FailureAck(held[i].id.as_str(), report.take()))
    var action = String("mark_bad") if marking else String("unmark_bad")
    var audit = audit_about(by, action, def_.value().name, version.value().as_str() + ": " + why.value())
    var failure = Optional[OperatorRefused]()
    var done = Optional[AuditEntry]()
    try:
        done = Optional[AuditEntry](_mark_change(c, audit^, def_.value().name, version.value(), marking, acks^))
    except e:
        failure = Optional[OperatorRefused](e^)
    if failure:
        c.core.unlock_fleet()
        raise failure.take()
    c.core.unlock_fleet()
    return done.take()


def mark_bad[B: Backend, S: Seams](
    c: Coordinator[B], mut seams: S, caller: Caller, request: MarkBadRequest
) raises OperatorRefused -> MarkBadResponse:
    """`Releases.MarkBad`: the operator marks a version of a service bad; the fleet decides no host onto it and rolls back from
    it. Refused as `already_bad` when it is marked."""
    var done = _marked_call(c, seams, caller, request.service, request.version, request.reason, True)
    return MarkBadResponse(Optional[ProtoEntry](entry_proto(done)))


def unmark_bad[B: Backend, S: Seams](
    c: Coordinator[B], mut seams: S, caller: Caller, request: UnmarkBadRequest
) raises OperatorRefused -> UnmarkBadResponse:
    """`Releases.UnmarkBad`: the operator lifts the mark, and the failure reports the fleet holds of the version are
    acknowledged, so they raise no halt again. Refused as `not_marked_bad` when it is not marked."""
    var done = _marked_call(c, seams, caller, request.service, request.version, request.reason, False)
    return UnmarkBadResponse(Optional[ProtoEntry](entry_proto(done)))
