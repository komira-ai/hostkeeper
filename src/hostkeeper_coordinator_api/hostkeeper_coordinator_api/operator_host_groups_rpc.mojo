# =============================================================================
# operator_host_groups_rpc.mojo -- `HostGroups` of `hostkeeper.operator.v1` as the operator API answers it: List, Get, Put, Remove and
# Move.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/grpc/operator_host_groups.rs. The adapter has no rule of its own: each method calls its
# handler in hostkeeper_coordinator_groups (`host_groups_list`, `host_groups_get`, `host_groups_put`, `host_groups_remove` and
# `host_groups_move`) with the caller the router admitted, and a refusal is the status of its value in `HostGroupsRefusal`. The
# handlers that read or change the fleet under its lock (Get, Put, Remove, Move) are given the seams of this call (operator_support).
#
# Differences from the Rust: the adapter takes the `Caller` that `operator_admit` made of the credential, judges it before it reads the
# bytes, and answers `invalid_request` for bytes that are no message; a method `HostGroups` lacks is UNIMPLEMENTED with no message.
# The 64 KiB limit of `Put` is the router's (`limits.MAX_HOST_GROUPS_PUT_BYTES`).
# =============================================================================

from hostkeeper_proto.hostgroups import (
    GetHostGroupRequest,
    HostGroupsRefusal,
    ListHostGroupsRequest,
    MoveHostRequest,
    PutHostGroupRequest,
    RemoveHostGroupRequest,
)

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.host_group_put import host_groups_put
from hostkeeper_coordinator_groups.host_move import host_groups_move
from hostkeeper_coordinator_groups.operator_host_groups import (
    host_groups_get,
    host_groups_list,
    host_groups_remove,
)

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
from hostkeeper_coordinator_api.refusals import SVC_HOST_GROUPS


def host_groups_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`HostGroups.<method>` of the encoded request `message` as `caller`: the encoded response of the handler, or the status of its
    refusal. A method `HostGroups` lacks is UNIMPLEMENTED with no message; the caller is judged before the bytes are read, and bytes
    that are no message are `invalid_request`."""
    if method != "List" and method != "Get" and method != "Put" and method != "Remove" and method != "Move":
        return unimplemented()
    var denied = judge_caller(SVC_HOST_GROUPS, caller)
    if denied:
        return denied.take()
    if method == "List":
        var request = read_message[ListHostGroupsRequest](message)
        if not request:
            return refused(SVC_HOST_GROUPS, HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
        try:
            return answered(host_groups_list(api.coordinator, api.enrolled, caller, request.take()))
        except why:
            return refused(SVC_HOST_GROUPS, why.number)
    if method == "Get":
        var request = read_message[GetHostGroupRequest](message)
        if not request:
            return refused(SVC_HOST_GROUPS, HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
        var seams = seams_of(api)
        try:
            return answered(host_groups_get(api.coordinator, seams, api.enrolled, caller, request.take()))
        except why:
            return refused(SVC_HOST_GROUPS, why.number)
    if method == "Put":
        var request = read_message[PutHostGroupRequest](message)
        if not request:
            return refused(SVC_HOST_GROUPS, HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
        var seams = seams_of(api)
        try:
            return answered(host_groups_put(api.coordinator, seams, api.enrolled, caller, request.take()))
        except why:
            return refused(SVC_HOST_GROUPS, why.number)
    if method == "Remove":
        var request = read_message[RemoveHostGroupRequest](message)
        if not request:
            return refused(SVC_HOST_GROUPS, HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
        var seams = seams_of(api)
        try:
            return answered(host_groups_remove(api.coordinator, seams, api.enrolled, caller, request.take()))
        except why:
            return refused(SVC_HOST_GROUPS, why.number)
    var request = read_message[MoveHostRequest](message)
    if not request:
        return refused(SVC_HOST_GROUPS, HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    var seams = seams_of(api)
    try:
        return answered(host_groups_move(api.coordinator, seams, api.enrolled, caller, request.take()))
    except why:
        return refused(SVC_HOST_GROUPS, why.number)
