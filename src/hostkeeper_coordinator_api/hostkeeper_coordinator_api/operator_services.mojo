# =============================================================================
# operator_services.mojo -- `Services` of `hostkeeper.operator.v1`: List, Assign, Unassign, SetMinVersion, SetRepository, Put, Remove,
# Hold and Unhold.
# =============================================================================
#
# The port of `ServicesService` of crates/hostkeeper-coordinator/src/grpc/operator.rs for the nine methods that are not about trusted
# publishers (those are `operator_trusted`'s). Each method takes the caller the router admitted (the operator alone: `forbidden` for
# CI, `unauthorized` for no one, judged before the message is read), reads the request, calls the coordinator's function
# (hostkeeper_coordinator_groups: assign, operator_holds, service_put, service_repository) and answers its response message or the
# status of the `ServicesRefusal` value its cause names: the code, and exactly the token as the message.
#
# Differences from the Rust: the adapter takes the `Caller` that `operator_admit` made of the credential where the Rust reads tonic's
# request extensions, and bytes that are no message are `invalid_request` (operator_support).
# =============================================================================

from hostkeeper_proto.operator import (
    AssignRequest,
    HoldRequest,
    ListServicesRequest,
    ServicesRefusal,
    SetMinVersionRequest,
    UnassignRequest,
    UnholdRequest,
)
from hostkeeper_proto.services_repository import PutServiceRequest, RemoveServiceRequest, SetRepositoryRequest

from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.assign import assign, list_services, set_min_version, unassign
from hostkeeper_coordinator_groups.operator_holds import hold, unhold
from hostkeeper_coordinator_groups.service_put import put_service, remove_service
from hostkeeper_coordinator_groups.service_repository import set_repository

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
from hostkeeper_coordinator_api.refusals import SVC_SERVICES


def _invalid() -> GrpcAnswer:
    """The answer of a request that is no message: `invalid_request`."""
    return refused(SVC_SERVICES, ServicesRefusal.SERVICES_REFUSAL_INVALID_REQUEST)


def _list[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Services.List`: every service the coordinator manages, and every hold."""
    var request = read_message[ListServicesRequest](message)
    if not request:
        return _invalid()
    var seams = seams_of(api)
    try:
        return answered(list_services(api.coordinator, seams, caller, request.take()))
    except why:
        return refused(SVC_SERVICES, why.number)


def _assign[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Services.Assign`: assigns a service to a host or a role."""
    var request = read_message[AssignRequest](message)
    if not request:
        return _invalid()
    var seams = seams_of(api)
    try:
        return answered(assign(api.coordinator, seams, caller, request.take()))
    except why:
        return refused(SVC_SERVICES, why.number)


def _unassign[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Services.Unassign`: takes a service off a host or a role."""
    var request = read_message[UnassignRequest](message)
    if not request:
        return _invalid()
    var seams = seams_of(api)
    try:
        return answered(unassign(api.coordinator, seams, caller, request.take()))
    except why:
        return refused(SVC_SERVICES, why.number)


def _set_min_version[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Services.SetMinVersion`: sets the minimum version of a service for a role or a host."""
    var request = read_message[SetMinVersionRequest](message)
    if not request:
        return _invalid()
    var seams = seams_of(api)
    try:
        return answered(set_min_version(api.coordinator, seams, caller, request.take()))
    except why:
        return refused(SVC_SERVICES, why.number)


def _set_repository[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Services.SetRepository`: moves a package to another repository of the registry."""
    var request = read_message[SetRepositoryRequest](message)
    if not request:
        return _invalid()
    try:
        return answered(set_repository(api.coordinator, caller, request.take()))
    except why:
        return refused(SVC_SERVICES, why.number)


def _put[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Services.Put`: registers a package with the repository it comes from."""
    var request = read_message[PutServiceRequest](message)
    if not request:
        return _invalid()
    try:
        return answered(put_service(api.coordinator, caller, request.take()))
    except why:
        return refused(SVC_SERVICES, why.number)


def _remove[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Services.Remove`: takes a package out of the registry."""
    var request = read_message[RemoveServiceRequest](message)
    if not request:
        return _invalid()
    try:
        return answered(remove_service(api.coordinator, caller, request.take()))
    except why:
        return refused(SVC_SERVICES, why.number)


def _hold[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Services.Hold`: holds a service on a host, a role or the fleet."""
    var request = read_message[HoldRequest](message)
    if not request:
        return _invalid()
    var seams = seams_of(api)
    try:
        return answered(hold(api.coordinator, seams, caller, request.take()))
    except why:
        return refused(SVC_SERVICES, why.number)


def _unhold[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Services.Unhold`: lifts a hold of a service."""
    var request = read_message[UnholdRequest](message)
    if not request:
        return _invalid()
    var seams = seams_of(api)
    try:
        return answered(unhold(api.coordinator, seams, caller, request.take()))
    except why:
        return refused(SVC_SERVICES, why.number)


def services_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Services.<method>` of the encoded request `message` as `caller`, for the nine methods of `Services` that are not the trusted
    publishers': List, Assign, Unassign, SetMinVersion, SetRepository, Put, Remove, Hold and Unhold. A method `Services` does not have
    here is `UNIMPLEMENTED` with no message; any other is refused `unauthorized` or `forbidden` when the caller is no operator, before
    the message is read. The answer is the encoded response message, or the status of the refusal value, with no message."""
    if (
        method != "List"
        and method != "Assign"
        and method != "Unassign"
        and method != "SetMinVersion"
        and method != "SetRepository"
        and method != "Put"
        and method != "Remove"
        and method != "Hold"
        and method != "Unhold"
    ):
        return unimplemented()
    var gate = judge_caller(SVC_SERVICES, caller)
    if gate:
        return gate.take()
    if method == "List":
        return _list(api, caller, message)
    if method == "Assign":
        return _assign(api, caller, message)
    if method == "Unassign":
        return _unassign(api, caller, message)
    if method == "SetMinVersion":
        return _set_min_version(api, caller, message)
    if method == "SetRepository":
        return _set_repository(api, caller, message)
    if method == "Put":
        return _put(api, caller, message)
    if method == "Remove":
        return _remove(api, caller, message)
    if method == "Hold":
        return _hold(api, caller, message)
    return _unhold(api, caller, message)
