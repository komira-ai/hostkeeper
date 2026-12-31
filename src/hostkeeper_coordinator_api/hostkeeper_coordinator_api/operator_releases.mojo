# =============================================================================
# operator_releases.mojo -- the methods of `Releases` that are not the status and not the set: Converge, Force, MarkBad, UnmarkBad,
# Halt, ClearHalt, WaitConverged and GetRelease.
# =============================================================================
#
# The port of `ReleasesService` of crates/hostkeeper-coordinator/src/grpc/operator.rs (`converge`, `get_release`, `wait_converged`,
# `force`, `unmark_bad`, `clear_halt`, `mark_bad`, `halt`) and of the status mappings it uses (`releases_action_refusal`,
# `wait_refusal`, `converge_refusal`). Each method takes the caller the router admitted, reads the message, calls the coordinator's
# function (hostkeeper_coordinator_groups, hostkeeper_coordinator_fleet) and answers its response message or the status of the
# refusal value its cause names: the code and exactly the token, no details.
#
# Who may call: `Converge`, `GetRelease` and `WaitConverged` take CI's token or the operator's (they read and change nothing);
# every other method takes the operator's alone, `forbidden` for CI and `unauthorized` for no one, judged before the message is read.
#
# `WaitConverged` is not held (design decision 13 of the step): the Rust call holds the connection until the wait ends, here one call
# is one answer. `wait_converged_call` asks a `Parker` between reads; the table passes `AtOnce`, whose park is the deadline, so the call
# answers at its first read when the wait is over already and otherwise at once with the answer the deadline gives (one more read,
# `DEADLINE`). No `Held` slot outlives a call, and the cap on held waits is the fleet's own (`hold_wait`). A test gives a scripted
# parker. H14's blocking parker and lane hold the wait again.
#
# Differences from the Rust: the Rust `Converge` reads the legacy service from the coordinator (`Core.legacy`); a clear of a halt
# is `operate_as` of hostkeeper_coordinator_groups with the same JSON the Rust adapter builds, as `POST /v1/operator` does; the
# `not_yet` of a wait that did not end converged is `not_yet.not_yet` (the status read once at the answer).
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import (
    ClearHaltRequest,
    ClearHaltResponse,
    ConvergeRequest,
    ConvergeResponse,
    ForceRequest,
    GetReleaseRequest,
    GetReleaseResponse,
    HaltRequest,
    MarkBadRequest,
    ReleasesRefusal,
    UnmarkBadRequest,
    WaitConvergedRequest,
    WaitConvergedResponse,
    WaitOutcome,
)
from hostkeeper_proto.operator import Convergence as ProtoConvergence
from hostkeeper_proto.operator import WriteRecord as ProtoWriteRecord
from hostkeeper_proto.release import TargetList
from hostkeeper_proto.waits import NotYet

from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.releases import Release as Kept

from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto
from hostkeeper_coordinator_fleet.converge_types import Convergence, State
from hostkeeper_coordinator_fleet.releases import targets_of
from hostkeeper_coordinator_fleet.wait import Parked, Parker, hold_wait, wait_converged
from hostkeeper_coordinator_fleet.waits import MAX_WAIT_SECS, Held, WaitRefused
from hostkeeper_coordinator_groups.convergence_proto import convergence_proto
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_converge import (
    ConvergenceError,
    ReleaseError,
    convergence_in,
    release_verified_in,
    write_record_in,
)
from hostkeeper_coordinator_groups.operate import NOT_A_SERVICE, NOT_HALTED, OperateError, operate_as
from hostkeeper_coordinator_groups.operator_calls import halt
from hostkeeper_coordinator_groups.operator_force import force
from hostkeeper_coordinator_groups.operator_holds import mark_bad, ops_refusal, unmark_bad

from hostkeeper_coordinator_api.answers import json_quote
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer
from hostkeeper_coordinator_api.not_yet import not_yet
from hostkeeper_coordinator_api.operator_set_desired import record_proto
from hostkeeper_coordinator_api.operator_support import (
    answered,
    judge_caller,
    read_message,
    refused,
    seams_of,
    unimplemented,
)
from hostkeeper_coordinator_api.refusals import SVC_RELEASES

comptime _R = ReleasesRefusal


struct AtOnce(Copyable, Movable, Parker):
    """The parker of a call that is not held: every park ends at the caller's deadline, so a wait that is not over at its first
    read is answered at once with what the deadline's read says."""

    def __init__(out self):
        pass

    def park(mut self, found: State) -> Parked:
        return Parked(Parked.DEADLINE)


def _refuse(number: Int) -> GrpcAnswer:
    """The answer of a call refused with the value `number` of `ReleasesRefusal`."""
    return refused(SVC_RELEASES, number)


def _ci_or_operator(caller: Caller) -> Optional[GrpcAnswer]:
    """The refusal of a caller that is neither CI nor an operator (`unauthorized`); none for either."""
    if caller.kind == Caller.CI:
        return Optional[GrpcAnswer]()
    return judge_caller(SVC_RELEASES, caller)


def _group_held[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C], host_group: String) -> Bool:
    """Whether a request that names `host_group` may be answered: it names none, or the coordinator holds host groups
    (`no_group_held` of the Rust adapter, whose refusal is `not_in_host_group`)."""
    return host_group == "" or api.coordinator.core.in_group_mode()


def _service_of[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C], named: String) -> Optional[String]:
    """The service a request names, or the legacy service for none; none when there is neither."""
    if named != "":
        return Optional[String](named.copy())
    return api.coordinator.core.legacy.copy()


def _record_in[B: Backend](c: Coordinator[B], host_group: String, service: String) -> Optional[ProtoWriteRecord]:
    """How the writes of `service` are recorded as a call naming `host_group` shows them, in the message's form."""
    var found = write_record_in(c, host_group, service)
    if not found:
        return Optional[ProtoWriteRecord]()
    try:
        return Optional[ProtoWriteRecord](record_proto(found.value()))
    except:
        return Optional[ProtoWriteRecord]()


def _convergence_number(why: ConvergenceError) -> Int:
    """The value of `ReleasesRefusal` for a convergence that was not read (`converge_refusal`)."""
    if why.kind == ConvergenceError.UNKNOWN_SERVICE:
        return _R.RELEASES_REFUSAL_UNKNOWN_SERVICE
    return _R.RELEASES_REFUSAL_NOT_IN_HOST_GROUP


def _wait_number(why: WaitRefused) -> Int:
    """The value of `ReleasesRefusal` for a wait that was not held (`wait_refusal`)."""
    if why.kind == WaitRefused.UNKNOWN_SERVICE:
        return _R.RELEASES_REFUSAL_UNKNOWN_SERVICE
    if why.kind == WaitRefused.TOO_MANY:
        return _R.RELEASES_REFUSAL_TOO_MANY_WAITS
    return _R.RELEASES_REFUSAL_NOT_IN_HOST_GROUP


def _release_number(why: ReleaseError) -> Int:
    """The value of `ReleasesRefusal` for a release that was not read."""
    if why.kind == ReleaseError.UNKNOWN_SERVICE:
        return _R.RELEASES_REFUSAL_UNKNOWN_SERVICE
    if why.kind == ReleaseError.UNKNOWN:
        return _R.RELEASES_REFUSAL_RELEASE_UNKNOWN
    return _R.RELEASES_REFUSAL_NOT_IN_HOST_GROUP


def _action_number(why: OperateError) -> Int:
    """The value of `ReleasesRefusal` for an operator action that was not done (`releases_action_refusal`): `Releases` has no
    capacity refusal, a full ops file is an invalid request there; a failed write is `audit_unavailable` or `store_failed`."""
    if why.kind == OperateError.INVALID:
        if why.text == String(NOT_A_SERVICE):
            return _R.RELEASES_REFUSAL_UNKNOWN_SERVICE
        if why.text == String(NOT_HALTED):
            return _R.RELEASES_REFUSAL_NOT_HALTED
        return _R.RELEASES_REFUSAL_INVALID_REQUEST
    if why.kind == OperateError.CAPPED:
        return _R.RELEASES_REFUSAL_INVALID_REQUEST
    var stored = why.store.value().copy()
    error["an operator's change could not be written: nothing changed", "hostkeeper_coordinator_api.operator_releases"](
        Field("why", ArgStr(String(stored)))
    )
    return ops_refusal(stored, _R.RELEASES_REFUSAL_STORE_FAILED, _R.RELEASES_REFUSAL_AUDIT_UNAVAILABLE).number


def _converge[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Releases.Converge`: where the hosts of a service stand, with the write record of its desired state."""
    var gate = _ci_or_operator(caller)
    if gate:
        return gate.take()
    var request = read_message[ConvergeRequest](message)
    if not request:
        return _refuse(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var asked = request.take()
    if not _group_held(api, asked.host_group):
        return _refuse(_R.RELEASES_REFUSAL_NOT_IN_HOST_GROUP)
    var service = _service_of(api, asked.service)
    if not service:
        return _refuse(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var seams = seams_of(api)
    var found: Convergence
    try:
        found = convergence_in(api.coordinator, seams, asked.host_group, service.value())
    except why:
        return _refuse(_convergence_number(why))
    var shown = convergence_proto(found)
    shown.record = _record_in(api.coordinator, asked.host_group, service.value())
    return answered(ConvergeResponse(Optional[ProtoConvergence](shown^)))


def _get_release[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Releases.GetRelease`: the targets a version of a service was set with, and the digest of the index it was set with."""
    var gate = _ci_or_operator(caller)
    if gate:
        return gate.take()
    var request = read_message[GetReleaseRequest](message)
    if not request:
        return _refuse(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var asked = request.take()
    if not _group_held(api, asked.host_group):
        return _refuse(_R.RELEASES_REFUSAL_NOT_IN_HOST_GROUP)
    var service = _service_of(api, asked.service)
    if not service:
        return _refuse(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var release: Kept
    try:
        release = release_verified_in(api.coordinator, asked.host_group, service.value(), asked.version)
    except why:
        return _refuse(_release_number(why))
    var targets = Dict[String, TargetList]()
    var lists = targets_of(release)
    for i in range(len(lists)):
        targets[lists[i].platform] = lists[i].list.copy()
    var digest = Optional[String]()
    if release.index_digest:
        digest = Optional[String](release.index_digest.value().as_str())
    return answered(GetReleaseResponse(targets^, digest^))


def wait_converged_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, P: Parker
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _], mut parker: P) -> GrpcAnswer:
    """`Releases.WaitConverged` of the encoded request `message`: the wait ends as `outcome_of` says, or at the deadline or the
    stop `parker` reports (one more read, `DEADLINE` unless that read ends the wait). The answer carries the convergence of the
    last read, and, unless the wait converged, what it still waits on (`not_yet`). The caller (CI's token or an operator) was
    checked once, when the call was admitted. Refused as `unauthorized`, `invalid_request` (no version, or no service and no legacy
    one), `invalid_wait` (`wait_secs` 0 or past 1800), `unknown_service`, `not_in_host_group` and `too_many_waits`."""
    var gate = _ci_or_operator(caller)
    if gate:
        return gate.take()
    var request = read_message[WaitConvergedRequest](message)
    if not request:
        return _refuse(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var asked = request.take()
    if not _group_held(api, asked.host_group):
        return _refuse(_R.RELEASES_REFUSAL_NOT_IN_HOST_GROUP)
    if asked.wait_secs == 0 or Int(asked.wait_secs) > MAX_WAIT_SECS:
        return _refuse(_R.RELEASES_REFUSAL_INVALID_WAIT)
    var service = _service_of(api, asked.service)
    if not service or asked.version == "":
        return _refuse(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var held: Held
    try:
        held = hold_wait(api.coordinator.core, service.value(), asked.host_group)
    except why:
        return _refuse(_wait_number(why))
    var seams = seams_of(api)
    var waited = wait_converged(api.coordinator.core, seams, held, asked.version, parker)
    var shown = convergence_proto(waited.convergence)
    shown.record = _record_in(api.coordinator, asked.host_group, service.value())
    var still = Optional[NotYet]()
    if waited.outcome.value != WaitOutcome.WAIT_OUTCOME_CONVERGED:
        still = Optional[NotYet](not_yet(api, service.value(), asked.host_group, asked.version))
    return answered(
        WaitConvergedResponse(WaitOutcome(waited.outcome.value), Optional[ProtoConvergence](shown^), still^)
    )


def _force[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Releases.Force`: fixes a service on the hosts the request names."""
    var gate = judge_caller(SVC_RELEASES, caller)
    if gate:
        return gate.take()
    var request = read_message[ForceRequest](message)
    if not request:
        return _refuse(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var seams = seams_of(api)
    try:
        return answered(force(api.coordinator, seams, caller, request.take()))
    except why:
        return _refuse(why.number)


def _mark_bad[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Releases.MarkBad`: marks a version of a service bad by hand."""
    var gate = judge_caller(SVC_RELEASES, caller)
    if gate:
        return gate.take()
    var request = read_message[MarkBadRequest](message)
    if not request:
        return _refuse(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var seams = seams_of(api)
    try:
        return answered(mark_bad(api.coordinator, seams, caller, request.take()))
    except why:
        return _refuse(why.number)


def _unmark_bad[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Releases.UnmarkBad`: lifts the mark of a version of a service."""
    var gate = judge_caller(SVC_RELEASES, caller)
    if gate:
        return gate.take()
    var request = read_message[UnmarkBadRequest](message)
    if not request:
        return _refuse(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var seams = seams_of(api)
    try:
        return answered(unmark_bad(api.coordinator, seams, caller, request.take()))
    except why:
        return _refuse(why.number)


def _halt[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Releases.Halt`: halts a service by hand."""
    var gate = judge_caller(SVC_RELEASES, caller)
    if gate:
        return gate.take()
    var request = read_message[HaltRequest](message)
    if not request:
        return _refuse(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var seams = seams_of(api)
    try:
        return answered(halt(api.coordinator, seams, caller, request.take()))
    except why:
        return _refuse(why.number)


def _clear_halt[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Releases.ClearHalt`: the JSON route's `clear_halt` action, as the operator, answering the audit entry it made."""
    var by: Operator
    try:
        by = caller.operator()
    except denied:
        return _refuse(denied.kind)
    var request = read_message[ClearHaltRequest](message)
    if not request:
        return _refuse(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var asked = request.take()
    var body = String(
        '{"action":"clear_halt","reason":', json_quote(asked.reason), ',"service":', json_quote(asked.service), "}"
    )
    var seams = seams_of(api)
    try:
        var entry = operate_as(api.coordinator, seams, by, body)
        return answered(ClearHaltResponse(Optional[ProtoEntry](entry_proto(entry))))
    except why:
        return _refuse(_action_number(why))


def releases_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Releases.<method>` of the encoded request `message` as `caller`, for the methods this module owns: Converge, Force,
    MarkBad, UnmarkBad, Halt, ClearHalt, WaitConverged (not held: answered at its first read or at once with its deadline's answer)
    and GetRelease. A method `Releases` does not have, or has elsewhere (`SetDesired`, `Status`), is `UNIMPLEMENTED` with no
    message. The answer is the encoded response message, or the status of the refusal value."""
    if method == "Converge":
        return _converge(api, caller, message)
    if method == "Force":
        return _force(api, caller, message)
    if method == "MarkBad":
        return _mark_bad(api, caller, message)
    if method == "UnmarkBad":
        return _unmark_bad(api, caller, message)
    if method == "Halt":
        return _halt(api, caller, message)
    if method == "ClearHalt":
        return _clear_halt(api, caller, message)
    if method == "WaitConverged":
        var parker = AtOnce()
        return wait_converged_call(api, caller, message, parker)
    if method == "GetRelease":
        return _get_release(api, caller, message)
    return unimplemented()
