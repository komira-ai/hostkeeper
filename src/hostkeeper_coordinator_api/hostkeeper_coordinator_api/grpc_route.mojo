# =============================================================================
# grpc_route.mojo -- the gRPC arm: one call of an HTTP/2 request whose content type is gRPC, without a socket.
# =============================================================================
#
# The port of the dispatch of crates/hostkeeper-coordinator/src/grpc/{mod.rs,agent.rs,not_yet.rs} and of the services each listener serves
# (listeners.rs): the heartbeat surface serves the agent's service `hostkeeper.agent.v1.Coordinator`, the control surface the 17 services of
# `hostkeeper.operator.v1` that are not the retired `Mdm`. A path of any other service, of the other surface's service and of `Mdm` is
# UNIMPLEMENTED with no message and no body, whatever credentials the call holds: no credential is looked at.
#
# The agent's call takes the one message of the frame, and judges its size itself. An operator call is admitted before its body is judged:
# a body that is not one whole frame, or whose message is over the method's `operator_limit`, is refused by the caller's own admission
# first (so a caller with no credential is told `unauthorized` and a CI token is spent once), then OUT_OF_RANGE naming the limit.
#
# Differences from the Rust: there is no in-process server; the dispatch is by path.
# =============================================================================

"""What this file holds: `grpc_call`, the answer to a gRPC call, and the names of the services a surface serves."""

from http_core.transport.grpc_emit import GrpcResponse
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_api.agent import agent_call
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.gateway_methods import is_method
from hostkeeper_coordinator_api.gateway_request import operator_limit
from hostkeeper_coordinator_api.grpc_reply import grpc_response, unframe
from hostkeeper_coordinator_api.grpc_status import GRPC_OUT_OF_RANGE, GRPC_UNIMPLEMENTED, GrpcAnswer, GrpcStatus
from hostkeeper_coordinator_api.operator_admit import admit_via
from hostkeeper_coordinator_api.operator_table import operator_grpc
from hostkeeper_coordinator_api.types import ApiRequest, Surface

comptime AGENT_PREFIX: StaticString = "/hostkeeper.agent.v1.Coordinator/"
"""The path every method of the agent's service is under."""

comptime OPERATOR_PREFIX: StaticString = "/hostkeeper.operator.v1."
"""The path every service of the operator API is under."""

comptime _OPERATOR_SERVICES: StaticString = (
    "Hosts Releases Services Enrollment Audit Alerts Rollouts Repositories HostGroups Users ApiTokens Layout Ssh Console Xcode"
    " Maintenance Hardware"
)
"""The services of the operator API the control surface serves, by name, separated by spaces (`Mdm` is retired)."""


def _is_operator_path(path: String) -> Bool:
    """Whether `path` is a path of one of the served services of the operator API."""
    var prefix = String(OPERATOR_PREFIX)
    if not path.startswith(prefix):
        return False
    var rest = String(path[byte = prefix.byte_length() : path.byte_length()])
    var found = rest.find("/")
    if not found:
        return False
    var slash = found.value()
    var service = String(rest[byte=0:slash])
    var names = String(_OPERATOR_SERVICES)
    for name in names.split(" "):
        if String(name) == service:
            return True
    return False


def _not_served() -> GrpcResponse:
    return grpc_response(GrpcAnswer.refused(GrpcStatus(GRPC_UNIMPLEMENTED)))


def grpc_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) -> GrpcResponse:
    """The response to the gRPC call `request`, whose body is one frame, on the surface it arrived at."""
    var path = request.path
    if request.surface == Surface(Surface.HEARTBEAT) and path.startswith(String(AGENT_PREFIX)):
        var message: List[UInt8]
        try:
            message = unframe(Span(request.body))
        except status:
            return grpc_response(GrpcAnswer.refused(status^))
        return grpc_response(agent_call(api, path, request.peer, Span(message)))
    if request.surface == Surface(Surface.CONTROL) and _is_operator_path(path):
        var found = is_method(path)
        if found:
            var limit = operator_limit(found.value())
            var refused = Optional[GrpcStatus]()
            try:
                var message = unframe(Span(request.body))
                if len(message) > limit:
                    refused = Optional[GrpcStatus](
                        GrpcStatus(
                            GRPC_OUT_OF_RANGE,
                            String(
                                "decoded message length too large: found ", len(message), " bytes, the limit is: ", limit, " bytes"
                            ),
                        )
                    )
            except status:
                refused = Optional[GrpcStatus](status^)
            if refused:
                try:
                    _ = admit_via(api, path, request, False)
                except denied:
                    return grpc_response(GrpcAnswer.refused(denied^))
                return grpc_response(GrpcAnswer.refused(refused.take()))
        return grpc_response(operator_grpc(api, path, request))
    return _not_served()
