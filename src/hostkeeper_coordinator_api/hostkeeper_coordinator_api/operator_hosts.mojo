# =============================================================================
# operator_hosts.mojo -- the `Hosts` service of the operator API: one adapter over the handlers of the coordinator.
# =============================================================================
#
# Ports the `Hosts` half of crates/hostkeeper-coordinator/src/grpc/operator.rs (`HostsService`). `hosts_call` takes the method's name, the
# caller the router admitted and the encoded request, and answers the encoded response or the status of the refusal. List and Get are
# hosts_show.mojo; Exclude, Abort and Retire are the handlers of `hostkeeper_coordinator_groups`; Include and SetLabels are the operator
# action `operate_as` does, with the JSON body the Rust adapter builds; ClearRecord and Retry run under the fleet's lock over the fleet's
# state, as the Rust does.
#
# The order is the package's (operator_support.mojo): a method `Hosts` lacks is UNIMPLEMENTED, then the caller, then the bytes, then
# the handler. A refusal is the value of `HostsRefusal`, mapped by `refusals.refusal_status(SVC_HOSTS, value)`.
#
# Differences from the Rust: `Hosts.ClearRecord` resolves the service among the services of the rollout file only (the fleet's
# `clear_record` takes the services of the file, not the packages a host group lists).
# =============================================================================

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.hosts_orders import ClearRecordRequest, ClearRecordResponse, RetryRequest, RetryResponse
from hostkeeper_proto.operator import AbortRequest, ExcludeRequest, HostsRefusal, IncludeRequest
from hostkeeper_proto.operator import IncludeResponse, RetireRequest, SetLabelsRequest, SetLabelsResponse
from hostkeeper_proto.agent import UpdateResult as ProtoUpdateResult

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto
from hostkeeper_coordinator_fleet.clear_record_call import ClearRefused, clear_record
from hostkeeper_coordinator_fleet.retry import HostsRefused, retry as retry_record

from hostkeeper_coordinator_groups.group_reach import package_def
from hostkeeper_coordinator_groups.hosts import retire_host
from hostkeeper_coordinator_groups.operate import NOT_A_SERVICE, OperateError, operate_as
from hostkeeper_coordinator_groups.operator_calls import abort, exclude
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, ops_refusal

from hostkeeper_coordinator_api.answers import json_quote
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer
from hostkeeper_coordinator_api.hosts_show import get_host, list_hosts
from hostkeeper_coordinator_api.operator_support import answered, judge_caller, read_message, refused, seams_of, unimplemented
from hostkeeper_coordinator_api.refusals import SVC_HOSTS
from hostkeeper_coordinator_api.report_host import update_result

comptime _H = HostsRefusal


def _has(method: String) -> Bool:
    """Whether `Hosts` has a method called `method`."""
    return (
        method == "List"
        or method == "Get"
        or method == "Exclude"
        or method == "Include"
        or method == "SetLabels"
        or method == "Abort"
        or method == "Retire"
        or method == "ClearRecord"
        or method == "Retry"
    )


def _invalid() -> GrpcAnswer:
    return refused(SVC_HOSTS, _H.HOSTS_REFUSAL_INVALID_REQUEST)


def _action_number(why: OperateError) -> Int:
    """The value of `HostsRefusal` for an operator action that was not done (`hosts_refusal`): `unknown_service` for a service nobody manages,
    `capacity` for a full ops file, `audit_unavailable` or `store_failed` for a failed write, `invalid_request` for the rest."""
    if why.kind == OperateError.INVALID:
        if why.text == String(NOT_A_SERVICE):
            return _H.HOSTS_REFUSAL_UNKNOWN_SERVICE
        return _H.HOSTS_REFUSAL_INVALID_REQUEST
    if why.kind == OperateError.CAPPED:
        return _H.HOSTS_REFUSAL_CAPACITY
    return ops_refusal(why.store.value().copy(), _H.HOSTS_REFUSAL_STORE_FAILED, _H.HOSTS_REFUSAL_AUDIT_UNAVAILABLE).number


def _include[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Hosts.Include`: puts an excluded host back into a service."""
    var request = read_message[IncludeRequest](message)
    if not request:
        return _invalid()
    var asked = request.take()
    var body = String('{"action":"include","service":', json_quote(asked.service), ',"node_id":', json_quote(asked.node_id), "}")
    return _operate(api, caller, body, True)


def _set_labels[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Hosts.SetLabels`: replaces the labels of a host."""
    var request = read_message[SetLabelsRequest](message)
    if not request:
        return _invalid()
    var asked = request.take()
    var keys = List[String]()
    for key in asked.labels.keys():
        keys.append(key.copy())
    for i in range(1, len(keys)):
        var j = i
        while j > 0 and keys[j] < keys[j - 1]:
            var moved = keys[j].copy()
            keys[j] = keys[j - 1].copy()
            keys[j - 1] = moved^
            j -= 1
    var labels = String("{")
    for i in range(len(keys)):
        if i > 0:
            labels += ","
        labels += String(json_quote(keys[i]), ":", json_quote(asked.labels.get(keys[i], String())))
    labels += "}"
    var body = String('{"action":"set_labels","node_id":', json_quote(asked.node_id), ',"labels":', labels, "}")
    return _operate(api, caller, body, False)


def _operate[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, body: String, include: Bool) -> GrpcAnswer:
    """The operator action in `body`, as `caller`, answered as `IncludeResponse` (`include`) or `SetLabelsResponse`."""
    var by: Operator
    try:
        by = caller.operator()
    except denied:
        return refused(SVC_HOSTS, denied.kind)
    var seams = seams_of(api)
    try:
        var entry = operate_as(api.coordinator, seams, by, body)
        if include:
            return answered(IncludeResponse(Optional[ProtoEntry](entry_proto(entry))))
        return answered(SetLabelsResponse(Optional[ProtoEntry](entry_proto(entry))))
    except why:
        return refused(SVC_HOSTS, _action_number(why))


def _clear_record[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Hosts.ClearRecord`: queues a `clear_record` of the service for the host's next heartbeat and answers the order's id."""
    var request = read_message[ClearRecordRequest](message)
    if not request:
        return _invalid()
    var asked = request.take()
    var seams = seams_of(api)
    ref core = api.coordinator.core
    core.lock_fleet(seams)
    var state = core.take_state()
    var order = String()
    var failure = Optional[Int]()
    try:
        order = clear_record(caller, core.ops, core.services, state, asked.node_id, asked.service)
    except why:
        failure = Optional[Int](why.refusal.value)
    core.put_state(state^)
    core.unlock_fleet()
    if failure:
        return refused(SVC_HOSTS, failure.value())
    return answered(ClearRecordResponse(order^))


def _retry[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Hosts.Retry`: sets aside the host's failed report of the service, so that the host is ordered again, and answers the report."""
    var request = read_message[RetryRequest](message)
    if not request:
        return _invalid()
    var asked = request.take()
    var package = Optional[String]()
    var def_ = package_def(api.coordinator, asked.service)
    if def_:
        package = Optional[String](def_.value().name.copy())
    var seams = seams_of(api)
    ref core = api.coordinator.core
    core.lock_fleet(seams)
    var state = core.take_state()
    var answer = Optional[GrpcAnswer]()
    var failure = Optional[Int]()
    try:
        var done = retry_record(core.ops, state, caller, asked.node_id, package)
        var entry = Optional[ProtoEntry]()
        if done.entry:
            entry = Optional[ProtoEntry](entry_proto(done.entry.value()))
        answer = Optional[GrpcAnswer](
            answered(RetryResponse(Optional[ProtoUpdateResult](update_result(done.set_aside)), entry^))
        )
    except why:
        failure = Optional[Int](why.value)
    core.put_state(state^)
    core.unlock_fleet()
    if failure:
        return refused(SVC_HOSTS, failure.value())
    return answer.take()


def hosts_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Hosts.<method>` of the encoded request `message` as `caller`: the encoded response of the handler, or the status of its refusal. A
    method `Hosts` lacks is UNIMPLEMENTED with no message; the caller is judged before the bytes are read, and bytes that are no message
    are `invalid_request`."""
    if not _has(method):
        return unimplemented()
    var denied = judge_caller(SVC_HOSTS, caller)
    if denied:
        return denied.take()
    if method == "List":
        return list_hosts(api, message)
    if method == "Get":
        return get_host(api, message)
    if method == "Include":
        return _include(api, caller, message)
    if method == "SetLabels":
        return _set_labels(api, caller, message)
    if method == "ClearRecord":
        return _clear_record(api, caller, message)
    if method == "Retry":
        return _retry(api, caller, message)
    var seams = seams_of(api)
    if method == "Exclude":
        var request = read_message[ExcludeRequest](message)
        if not request:
            return _invalid()
        try:
            return answered(exclude(api.coordinator, seams, api.enrolled, caller, request.take()))
        except why:
            return refused(SVC_HOSTS, why.number)
    if method == "Abort":
        var request = read_message[AbortRequest](message)
        if not request:
            return _invalid()
        try:
            return answered(abort(api.coordinator, seams, caller, request.take()))
        except why:
            return refused(SVC_HOSTS, why.number)
    var request = read_message[RetireRequest](message)
    if not request:
        return _invalid()
    try:
        return answered(retire_host(api.coordinator, seams, api.enrolled, caller, request.take()))
    except why:
        return refused(SVC_HOSTS, why.number)
