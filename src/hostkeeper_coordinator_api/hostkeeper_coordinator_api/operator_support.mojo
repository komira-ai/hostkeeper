# =============================================================================
# operator_support.mojo -- what every operator adapter of this package does around its handler: judge the caller, read the
# request message, answer the response message or the status of a refusal.
# =============================================================================
#
# The Rust adapters of crates/hostkeeper-coordinator/src/grpc/operator*.rs "have no rule of their own": each takes the caller the router
# admitted, calls the coordinator's handler and maps a refusal to the status `refusal::<service>` makes of it. The three steps that
# are the same for every method are here, so the adapters of `operator_set_desired`, `operator_rollouts`, `operator_trusted`,
# `operator_enrollment`, `operator_layout_rpc`, `operator_repositories_rpc`, `operator_host_groups_rpc` and `operator_audit` hold only
# the dispatch by method name and the call.
#
# The order of an adapter is fixed: a method the service does not have is UNIMPLEMENTED with no message (the table of the gRPC
# router answers it before any credential), then the caller (`judge_caller`: `unauthorized` or `forbidden` of the service's refusal
# enum, whatever the bytes), then the request (`read_message`: bytes that are no message are the service's `invalid_request`), then
# the handler.
#
# Differences from the Rust: tonic decodes the request before an adapter runs and answers its own message for bytes that are no
# message; here the adapter reads them and answers the service's `invalid_request`, so every refusal of a service is one of its
# refusal enum. `seams_of` is the snapshot the handlers read the host groups, the operations state and the enrollment through
# (`GroupSeams`), made for each call as the heartbeat path makes it.
# =============================================================================

from proto_codec import Serializable, decode_proto, encode_proto

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_groups.group_seams import GroupSeams

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GRPC_INTERNAL, GRPC_UNIMPLEMENTED, GrpcAnswer, GrpcStatus
from hostkeeper_coordinator_api.refusals import refusal_status


def unimplemented() -> GrpcAnswer:
    """A method the service does not have: UNIMPLEMENTED with no message and no body."""
    return GrpcAnswer.refused(GrpcStatus(GRPC_UNIMPLEMENTED, String()))


def refused(service: Int, number: Int) -> GrpcAnswer:
    """The answer of a call refused with the value `number` of the refusal enum of `service` (an `SVC_*` of `refusals`): its code, the
    token as the message, and no body."""
    return GrpcAnswer.refused(refusal_status(service, number))


def judge_caller(service: Int, caller: Caller) -> Optional[GrpcAnswer]:
    """The refusal of a caller that is not an operator: `forbidden` for a CI token, `unauthorized` for none (value 2 and 1 of every
    refusal enum); none for an operator."""
    try:
        _ = caller.operator()
    except denied:
        return Optional[GrpcAnswer](refused(service, denied.kind))
    return Optional[GrpcAnswer]()


def read_message[M: Serializable](message: Span[UInt8, _]) -> Optional[M]:
    """`message` as the protobuf message `M`; none when the bytes are not one."""
    var copy = List[UInt8](capacity=len(message))
    for i in range(len(message)):
        copy.append(message[i])
    try:
        return Optional[M](decode_proto[M](copy^))
    except:
        return Optional[M]()


def answered[M: Serializable](response: M) -> GrpcAnswer:
    """The answer of a call that succeeded with `response`; INTERNAL with no message for one that cannot be encoded."""
    try:
        return GrpcAnswer.of(encode_proto(response))
    except:
        return GrpcAnswer.refused(GrpcStatus(GRPC_INTERNAL, String()))


def seams_of[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C]) -> GroupSeams[E]:
    """The seams a call is decided over: the host groups the desired store holds, the operations state, the services of the file and
    the enrollment, as they are now."""
    return GroupSeams[E](
        api.enrolled.copy(),
        api.coordinator.core.desired.held_copy(),
        api.coordinator.core.ops.state(),
        api.coordinator.core.services.copy(),
    )
