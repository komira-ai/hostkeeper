# =============================================================================
# operator_table.mojo -- the method table of the operator API and its dispatch.
# =============================================================================
#
# What `OperatorApi` is to crates/hostkeeper-coordinator/src/grpc/mod.rs (`serve_admitted` and the services it names): a method of
# `hostkeeper.operator.v1` is answered by the adapter of its service, which takes the caller the router admitted, calls the
# coordinator's function and maps a refusal to a status. `operator_call` dispatches by the index of the method in the gateway's table
# (the one table both wires read); `operator_grpc` is the whole gRPC arm of one operator call without a socket: the pending and
# unserved methods answer `UNIMPLEMENTED` first, then the credential step (`admit_via`, gRPC: the cookie is never read), then the
# message (one gRPC frame, at most the method's limit), then the same dispatch.
#
# The dispatch, by service and method name:
#   Hosts.*                                  hosts_call                 (operator_hosts)
#   Releases.Status                          releases_status_call       (report_status)
#   Releases.SetDesired                      set_desired_ci_call for CI's verified token, else set_desired_call (operator_set_desired)
#   Releases.{Converge, Force, MarkBad, UnmarkBad, Halt, ClearHalt, WaitConverged, GetRelease}   releases_call   (operator_releases)
#   Services.{ListTrustedPublishers, PutTrustedPublisher, RemoveTrustedPublisher}   trusted_call   (operator_trusted)
#   Services.*                               services_call              (operator_services)
#   Rollouts.* rollouts_call, Enrollment.* enrollment_call, Layout.* layout_call, Repositories.* repositories_call,
#   HostGroups.* host_groups_call, Audit.List audit_call, Users.* users_call, ApiTokens.* api_tokens_call,
#   Ssh.{SignUserCert, HostKeys, PinHostKeys, Revoke} ssh_call (operator_ssh), Console.* console_call (operator_console).
#
# Differences from the Rust: the Rust `PENDING` is empty; the pending table here (operator_pending.mojo) lists the methods of
# step H12, and the retired `Mdm` answers the same without a row. `WaitConverged` is not held (operator_releases.mojo: the
# table answers at the first read, or at once with the deadline's answer). After a call the router tells the waits that a request
# was answered (`Waits.changed`); that is route.mojo's.
# =============================================================================

from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.gateway_methods import is_method, method_at, method_count
from hostkeeper_coordinator_api.gateway_request import operator_limit
from hostkeeper_coordinator_api.grpc_reply import unframe
from hostkeeper_coordinator_api.grpc_status import (
    GRPC_INVALID_ARGUMENT,
    GRPC_OUT_OF_RANGE,
    GrpcAnswer,
    GrpcStatus,
)
from hostkeeper_coordinator_api.operator_admit import Admitted, admit_via
from hostkeeper_coordinator_api.operator_api_tokens import api_tokens_call
from hostkeeper_coordinator_api.operator_audit import audit_call
from hostkeeper_coordinator_api.operator_console import console_call
from hostkeeper_coordinator_api.operator_enrollment import enrollment_call
from hostkeeper_coordinator_api.operator_host_groups_rpc import host_groups_call
from hostkeeper_coordinator_api.operator_hosts import hosts_call
from hostkeeper_coordinator_api.operator_layout_rpc import layout_call
from hostkeeper_coordinator_api.operator_pending import is_pending as _is_pending
from hostkeeper_coordinator_api.operator_pending import pending_paths as _pending_paths
from hostkeeper_coordinator_api.operator_releases import releases_call
from hostkeeper_coordinator_api.operator_repositories_rpc import repositories_call
from hostkeeper_coordinator_api.operator_rollouts import rollouts_call
from hostkeeper_coordinator_api.operator_services import services_call
from hostkeeper_coordinator_api.operator_ssh import ssh_call
from hostkeeper_coordinator_api.operator_set_desired import set_desired_call, set_desired_ci_call
from hostkeeper_coordinator_api.operator_support import unimplemented
from hostkeeper_coordinator_api.operator_trusted import trusted_call
from hostkeeper_coordinator_api.operator_users import users_call
from hostkeeper_coordinator_api.report_status import releases_status_call
from hostkeeper_coordinator_api.types import ApiRequest

def is_pending(path: String) -> Bool:
    """Whether `path` is a method of the operator API that this coordinator does not serve yet (step H12): it answers
    `UNIMPLEMENTED` with an empty message before any credential is read."""
    return _is_pending(path)


def pending_paths() -> List[String]:
    """The path of every pending method: the one table that step shrinks."""
    return _pending_paths()


def _trusted(name: String) -> Bool:
    """Whether `name` is a method of `Services` that lists or changes the trusted publishers."""
    return name == "ListTrustedPublishers" or name == "PutTrustedPublisher" or name == "RemoveTrustedPublisher"


def operator_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], index: Int, admitted: Admitted, message: Span[UInt8, _]) -> GrpcAnswer:
    """The method at `index` of the gateway's table, answered for `admitted` with the encoded request `message`. A pending or
    retired method, and an index no method has, is `UNIMPLEMENTED` with no message. Each adapter judges the caller before it reads
    the message."""
    if index < 0 or index >= method_count():
        return unimplemented()
    var method = method_at(index)
    if method.service == "Mdm" or _is_pending(method.path):
        return unimplemented()
    var caller = admitted.caller.copy()
    var service = method.service.copy()
    var name = method.name.copy()
    if service == "Hosts":
        return hosts_call(api, name, caller, message)
    if service == "Releases":
        if name == "Status":
            return releases_status_call(api, name, caller, message)
        if name == "SetDesired":
            if admitted.verified:
                return set_desired_ci_call(api, admitted.verified.value().copy(), message)
            return set_desired_call(api, name, caller, message)
        return releases_call(api, name, caller, message)
    if service == "Services":
        if _trusted(name):
            return trusted_call(api, name, caller, message)
        return services_call(api, name, caller, message)
    if service == "Rollouts":
        return rollouts_call(api, name, caller, message)
    if service == "Enrollment":
        return enrollment_call(api, name, caller, message)
    if service == "Layout":
        return layout_call(api, name, caller, message)
    if service == "Repositories":
        return repositories_call(api, name, caller, message)
    if service == "HostGroups":
        return host_groups_call(api, name, caller, message)
    if service == "Audit":
        return audit_call(api, name, caller, message)
    if service == "Users":
        return users_call(api, name, caller, message)
    if service == "ApiTokens":
        return api_tokens_call(api, name, caller, message)
    if service == "Ssh":
        return ssh_call(api, name, caller, message)
    if service == "Console":
        return console_call(api, name, caller, message)
    return unimplemented()


def _too_large(found: Int, limit: Int) -> GrpcStatus:
    """OUT_OF_RANGE, in the words tonic uses for a message past the limit of its service."""
    return GrpcStatus(
        GRPC_OUT_OF_RANGE,
        String("decoded message length too large: found ", found, " bytes, the limit is: ", limit, " bytes"),
    )


def operator_grpc[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], path: String, request: ApiRequest) -> GrpcAnswer:
    """The gRPC arm of one call of the operator method `path` on the private listener: a pending, retired or unknown method is
    `UNIMPLEMENTED` with no message whatever the credentials; then the credential step as a gRPC call (the cookie is never read);
    then the one framed message in `request.body` (a body that is not one frame is `invalid_request`, a message past the method's
    limit is `OUT_OF_RANGE`); then `operator_call`."""
    if _is_pending(path):
        return unimplemented()
    var found = is_method(path)
    if not found:
        return unimplemented()
    var index = found.value()
    if method_at(index).service == "Mdm":
        return unimplemented()
    var admitted: Admitted
    try:
        admitted = admit_via(api, path, request, False)
    except status:
        return GrpcAnswer.refused(status.copy())
    var message: List[UInt8]
    try:
        message = unframe(Span(request.body))
    except _:
        return GrpcAnswer.refused(GrpcStatus(GRPC_INVALID_ARGUMENT, "invalid_request"))
    var limit = operator_limit(index)
    if len(message) > limit:
        return GrpcAnswer.refused(_too_large(len(message), limit))
    return operator_call(api, index, admitted, Span(message))
