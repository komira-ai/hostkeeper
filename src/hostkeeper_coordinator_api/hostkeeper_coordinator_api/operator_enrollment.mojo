# =============================================================================
# operator_enrollment.mojo -- the `Enrollment` service: the pending requests (`List`, `Approve`, `Reject`) and the host inventory
# (`AddRecord`, `ListRecords`, `RemoveRecord`, `UpdateRecord`, `OpenRecord`).
# =============================================================================
#
# The port of `enrollment_list`, `enrollment_approve`, `enrollment_reject` and `assign_approved` of
# crates/hostkeeper-coordinator/src/operator_enrollment.rs, and of the adapter of crates/hostkeeper-coordinator/src/grpc/operator_enrollment.rs.
# Every call takes the operator's token only; a refusal is one value of `EnrollmentRefusal` and changes nothing. The inventory calls are
# hostkeeper_coordinator_groups' (`inventory_calls`, `inventory_update`, `inventory_open`); the pending requests are the enrollment's,
# asked through `Enrolling` (`list_pending`, `approve_pending`, `reject_pending`), which a coordinator without an enrollment
# answers as the Rust does: no request listed, and every approval or rejection `unknown_request`.
#
# An approval is made under the fleet's lock, which `HostGroups.Remove` checks under; it then writes the host's inventory record from its
# claims when none matches it (`record_approved`), moves a place the layout gave the host to that record (`place_with_record`, outside
# the lock: the layout's lock is taken before it) and, for an approval by role, assigns the services it names to the host
# (`assign_host`), which a refusal leaves standing (logged). An approval by group names none.
#
# Differences from the Rust: an approval that names a place (`rack`, `placement_sled`, `placement_u`, `placement_height_u`,
# `placement_slot`) is refused `placement_invalid`, since the enrollment's approval here makes no placement in the same step
# (`approve_placed` is not ported); the enrollment's `approve` is not given the closure that tells a known service. A coordinator
# keeps no baselines here (`NoBaselines`), so installed memory is not kept by `AddRecord` or `UpdateRecord`.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_proto.enrollment import (
    AddRecordRequest,
    ApproveRequest,
    ApproveResponse,
    EnrollmentRefusal,
    ListPendingRequest,
    ListPendingResponse,
    ListRecordsRequest,
    OpenRecordRequest,
    RejectRequest,
    RejectResponse,
    RemoveRecordRequest,
    UpdateRecordRequest,
)
from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_wire.names import HostId, RoleName

from hostkeeper_coordinator_enrollment.approve import ApproveInput
from hostkeeper_coordinator_enrollment.approve_parts import Refused
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.host_groups import GroupName, HostGroups
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.assign import assign_host
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.inventory_calls import add_record, list_records, remove_record
from hostkeeper_coordinator_groups.inventory_enrolled import place_with_record, record_approved
from hostkeeper_coordinator_groups.inventory_open import open_record
from hostkeeper_coordinator_groups.inventory_update import update_record
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, operator_for
from hostkeeper_coordinator_groups.seams import NoBaselines

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer
from hostkeeper_coordinator_api.operator_support import (
    answered,
    judge_caller,
    read_message,
    refused,
    seams_of,
    unimplemented,
)
from hostkeeper_coordinator_api.refusals import SVC_ENROLLMENT

comptime _E = EnrollmentRefusal


def _holds_group[B: Backend](c: Coordinator[B], name: String) -> Bool:
    """Whether the coordinator holds the host group `name`."""
    try:
        var parsed = GroupName.parse(name)
        return Bool(c.core.desired.held_copy().host_groups.groups.get(parsed.as_str()))
    except:
        return False


def _unplaced(request: ApproveRequest) -> Bool:
    """Whether `request` names no place."""
    return (
        len(request.rack.as_bytes()) == 0
        and len(request.placement_sled.as_bytes()) == 0
        and request.placement_u == 0
        and request.placement_height_u == 0
        and not request.placement_slot
    )


def _assigned[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, by: Operator, host_id: String, role: String, services: List[String]):
    """Assigns `services` to the host just approved; a refusal is logged and leaves the approval standing."""
    var host = Optional[HostId]()
    var named = Optional[RoleName]()
    var detail = String()
    try:
        host = Optional[HostId](HostId.parse(host_id))
    except why:
        detail = String(why)
    if not detail:
        try:
            named = Optional[RoleName](RoleName.parse(role))
        except why:
            detail = String(why)
    if not detail:
        try:
            _ = assign_host(c, seams, by, host.take(), named^, services)
        except why:
            detail = String(why)
    if detail:
        error["the services of an approval were not assigned: assign them with Services.Assign", "hostkeeper_coordinator_api.operator_enrollment"](
            Field("host_id", ArgStr(host_id)), Field("why", ArgStr(detail))
        )


def enrollment_list[
    B: Backend, E: Enrolling
](c: Coordinator[B], mut enrolled: E, caller: Caller, request: ListPendingRequest) raises OperatorRefused -> ListPendingResponse:
    """`Enrollment.List`: the requests waiting for an operator, each shown against the host inventory at the time of the call.
    Refused as `invalid_request` (a page token) and `store_failed`."""
    _ = operator_for(caller)
    var failure = Optional[OperatorRefused]()
    var listed = Optional[ListPendingResponse]()
    try:
        listed = Optional[ListPendingResponse](
            enrolled.list_pending(request, c.core.ops.state().inventory.copy(), c.core.ops.unix_now(), c.core.in_group_mode())
        )
    except why:
        failure = Optional[OperatorRefused](OperatorRefused(why.refusal.value))
    if failure:
        raise failure.take()
    return listed.take()


def enrollment_approve[
    B: Backend, E: Enrolling, S: Seams
](c: Coordinator[B], mut enrolled: E, mut seams: S, caller: Caller, request: ApproveRequest) raises OperatorRefused -> ApproveResponse:
    """`Enrollment.Approve` (the module's header). Refused as the enrollment's `approve` refuses it, `placement_invalid`, and, without
    an enrollment, `unknown_host_group` for a group the coordinator does not hold, else `unknown_request`."""
    var by = operator_for(caller)
    if not enrolled.has_enrollment():
        if len(request.host_group.as_bytes()) == 0 or _holds_group(c, request.host_group):
            raise OperatorRefused(_E.ENROLLMENT_REFUSAL_UNKNOWN_REQUEST)
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_UNKNOWN_HOST_GROUP)
    if not _unplaced(request):
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_PLACEMENT_INVALID)
    var input = ApproveInput(
        request.request_id.copy(),
        request.key_sha256.copy(),
        request.host_id.copy(),
        request.role.copy(),
        request.services.copy(),
        request.replace,
        request.reason.copy(),
        request.host_group.copy(),
        by.name(),
    )
    var held = Optional[HostGroups]()
    if c.core.in_group_mode():
        held = Optional[HostGroups](c.core.desired.held_copy().host_groups.copy())
    var failure = Optional[OperatorRefused]()
    var host_id = String()
    var entry = Optional[ProtoEntry]()
    c.core.lock_fleet(seams)
    try:
        var approved = enrolled.approve_pending(input, held^, by.name())
        host_id = approved.host_id.as_str()
        if approved.entry:
            entry = Optional[ProtoEntry](entry_proto(approved.entry.value()))
        _ = record_approved(c, enrolled, host_id)
    except why:
        failure = Optional[OperatorRefused](OperatorRefused(why.refusal.value))
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    # Out of the fleet's lock: the layout's is taken before it. A host the approval left without a record keeps its place.
    place_with_record(c, host_id)
    # An approval by group names none.
    if len(request.services) > 0:
        _assigned(c, seams, by, host_id, request.role, request.services)
    return ApproveResponse(host_id^, True, entry^)


def enrollment_reject[
    B: Backend, E: Enrolling
](c: Coordinator[B], mut enrolled: E, caller: Caller, request: RejectRequest) raises OperatorRefused -> RejectResponse:
    """`Enrollment.Reject`: rejects a pending request; the answer carries the entry of the first rejection, none for a repeat.
    Refused as the enrollment's `reject` refuses it, and, without an enrollment, `unknown_request`."""
    var by = operator_for(caller)
    var failure = Optional[OperatorRefused]()
    var done = Optional[RejectResponse]()
    try:
        done = Optional[RejectResponse](enrolled.reject_pending(request, by.name()))
    except why:
        failure = Optional[OperatorRefused](OperatorRefused(why.refusal.value))
    if failure:
        raise failure.take()
    return done.take()


def enrollment_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Enrollment.<method>` of the encoded request `message` as `caller`: the encoded response of the handler, or the status of its
    refusal. A method `Enrollment` lacks is UNIMPLEMENTED with no message; the caller is judged before the bytes are read, and bytes
    that are no message are `invalid_request`."""
    if (
        method != "List"
        and method != "Approve"
        and method != "Reject"
        and method != "AddRecord"
        and method != "ListRecords"
        and method != "RemoveRecord"
        and method != "UpdateRecord"
        and method != "OpenRecord"
    ):
        return unimplemented()
    var denied = judge_caller(SVC_ENROLLMENT, caller)
    if denied:
        return denied.take()
    var invalid = _E.ENROLLMENT_REFUSAL_INVALID_REQUEST
    var seams = seams_of(api)
    var baselines = NoBaselines()
    if method == "List":
        var request = read_message[ListPendingRequest](message)
        if not request:
            return refused(SVC_ENROLLMENT, invalid)
        try:
            return answered(enrollment_list(api.coordinator, api.enrolled, caller, request.take()))
        except why:
            return refused(SVC_ENROLLMENT, why.number)
    if method == "Approve":
        var request = read_message[ApproveRequest](message)
        if not request:
            return refused(SVC_ENROLLMENT, invalid)
        try:
            return answered(enrollment_approve(api.coordinator, api.enrolled, seams, caller, request.take()))
        except why:
            return refused(SVC_ENROLLMENT, why.number)
    if method == "Reject":
        var request = read_message[RejectRequest](message)
        if not request:
            return refused(SVC_ENROLLMENT, invalid)
        try:
            return answered(enrollment_reject(api.coordinator, api.enrolled, caller, request.take()))
        except why:
            return refused(SVC_ENROLLMENT, why.number)
    if method == "AddRecord":
        var request = read_message[AddRecordRequest](message)
        if not request:
            return refused(SVC_ENROLLMENT, invalid)
        try:
            return answered(add_record(api.coordinator, seams, api.enrolled, baselines, caller, request.take()))
        except why:
            return refused(SVC_ENROLLMENT, why.number)
    if method == "ListRecords":
        var request = read_message[ListRecordsRequest](message)
        if not request:
            return refused(SVC_ENROLLMENT, invalid)
        try:
            return answered(list_records(api.coordinator, api.enrolled, baselines, caller, request.take()))
        except why:
            return refused(SVC_ENROLLMENT, why.number)
    if method == "RemoveRecord":
        var request = read_message[RemoveRecordRequest](message)
        if not request:
            return refused(SVC_ENROLLMENT, invalid)
        try:
            return answered(remove_record(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_ENROLLMENT, why.number)
    if method == "UpdateRecord":
        var request = read_message[UpdateRecordRequest](message)
        if not request:
            return refused(SVC_ENROLLMENT, invalid)
        try:
            return answered(update_record(api.coordinator, seams, api.enrolled, baselines, caller, request.take()))
        except why:
            return refused(SVC_ENROLLMENT, why.number)
    var request = read_message[OpenRecordRequest](message)
    if not request:
        return refused(SVC_ENROLLMENT, invalid)
    try:
        return answered(open_record(api.coordinator, seams, api.enrolled, baselines, caller, request.take()))
    except why:
        return refused(SVC_ENROLLMENT, why.number)
