# =============================================================================
# operator_layout_rpc.mojo -- `Layout` of `hostkeeper.operator.v1` as the operator API answers it: the twelve calls.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/grpc/operator_layout.rs. The adapter "has no rule of its own: each method calls its
# handler in operator_layout with the caller the router admitted, and a refusal is the status `refusal::layout` makes of it". The
# handlers are the `layout_*` functions of hostkeeper_coordinator_groups.operator_layout (the lab's layout, audited writes); this
# module reads the request from its protobuf bytes, calls the handler of the method, and answers the encoded response or the status
# of the refusal's value in `LayoutRefusal`.
#
# Differences from the Rust: the adapter takes the `Caller` that `operator_admit` made of the credential, judges it before it reads
# the bytes, and answers `invalid_request` for bytes that are no message (operator_support); a method `Layout` lacks is UNIMPLEMENTED
# with no message.
# =============================================================================

from hostkeeper_proto.layout import (
    AddLayoutRowRequest,
    GetLayoutRequest,
    LayoutRefusal,
    PlaceLayoutRequest,
    PutLayoutDeviceRequest,
    PutLayoutNameRequest,
    PutLayoutRackRequest,
    PutLayoutSledRequest,
    RemoveLayoutDeviceRequest,
    RemoveLayoutRackRequest,
    RemoveLayoutRowRequest,
    RemoveLayoutSledRequest,
    UnplaceLayoutRequest,
)

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.operator_layout import (
    layout_add_row,
    layout_get,
    layout_place,
    layout_put_device,
    layout_put_name,
    layout_put_rack,
    layout_put_sled,
    layout_remove_device,
    layout_remove_rack,
    layout_remove_row,
    layout_remove_sled,
    layout_unplace,
)

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer
from hostkeeper_coordinator_api.operator_support import answered, judge_caller, read_message, refused, unimplemented
from hostkeeper_coordinator_api.refusals import SVC_LAYOUT

def _has(method: String) -> Bool:
    """Whether `Layout` has a method called `method`."""
    return (
        method == "Get"
        or method == "PutName"
        or method == "AddRow"
        or method == "RemoveRow"
        or method == "PutRack"
        or method == "RemoveRack"
        or method == "Place"
        or method == "Unplace"
        or method == "PutDevice"
        or method == "RemoveDevice"
        or method == "PutSled"
        or method == "RemoveSled"
    )


def layout_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Layout.<method>` of the encoded request `message` as `caller`: the encoded response of the handler, or the status of its
    refusal. A method `Layout` lacks is UNIMPLEMENTED with no message; the caller is judged before the bytes are read, and bytes that
    are no message are `invalid_request`. A call changes the layout and audits it only as its handler does."""
    if not _has(method):
        return unimplemented()
    var denied = judge_caller(SVC_LAYOUT, caller)
    if denied:
        return denied.take()

    if method == "Get":
        var request = read_message[GetLayoutRequest](message)
        if not request:
            return refused(SVC_LAYOUT, LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)
        try:
            return answered(layout_get(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_LAYOUT, why.refusal.value)
    if method == "PutName":
        var request = read_message[PutLayoutNameRequest](message)
        if not request:
            return refused(SVC_LAYOUT, LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)
        try:
            return answered(layout_put_name(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_LAYOUT, why.refusal.value)
    if method == "AddRow":
        var request = read_message[AddLayoutRowRequest](message)
        if not request:
            return refused(SVC_LAYOUT, LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)
        try:
            return answered(layout_add_row(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_LAYOUT, why.refusal.value)
    if method == "RemoveRow":
        var request = read_message[RemoveLayoutRowRequest](message)
        if not request:
            return refused(SVC_LAYOUT, LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)
        try:
            return answered(layout_remove_row(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_LAYOUT, why.refusal.value)
    if method == "PutRack":
        var request = read_message[PutLayoutRackRequest](message)
        if not request:
            return refused(SVC_LAYOUT, LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)
        try:
            return answered(layout_put_rack(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_LAYOUT, why.refusal.value)
    if method == "RemoveRack":
        var request = read_message[RemoveLayoutRackRequest](message)
        if not request:
            return refused(SVC_LAYOUT, LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)
        try:
            return answered(layout_remove_rack(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_LAYOUT, why.refusal.value)
    if method == "Place":
        var request = read_message[PlaceLayoutRequest](message)
        if not request:
            return refused(SVC_LAYOUT, LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)
        try:
            return answered(layout_place(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_LAYOUT, why.refusal.value)
    if method == "Unplace":
        var request = read_message[UnplaceLayoutRequest](message)
        if not request:
            return refused(SVC_LAYOUT, LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)
        try:
            return answered(layout_unplace(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_LAYOUT, why.refusal.value)
    if method == "PutDevice":
        var request = read_message[PutLayoutDeviceRequest](message)
        if not request:
            return refused(SVC_LAYOUT, LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)
        try:
            return answered(layout_put_device(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_LAYOUT, why.refusal.value)
    if method == "RemoveDevice":
        var request = read_message[RemoveLayoutDeviceRequest](message)
        if not request:
            return refused(SVC_LAYOUT, LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)
        try:
            return answered(layout_remove_device(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_LAYOUT, why.refusal.value)
    if method == "PutSled":
        var request = read_message[PutLayoutSledRequest](message)
        if not request:
            return refused(SVC_LAYOUT, LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)
        try:
            return answered(layout_put_sled(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_LAYOUT, why.refusal.value)
    if method == "RemoveSled":
        var request = read_message[RemoveLayoutSledRequest](message)
        if not request:
            return refused(SVC_LAYOUT, LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)
        try:
            return answered(layout_remove_sled(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_LAYOUT, why.refusal.value)
    return unimplemented()
