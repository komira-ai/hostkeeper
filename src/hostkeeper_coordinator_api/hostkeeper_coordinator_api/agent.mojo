# =============================================================================
# agent.mojo -- the agent service `hostkeeper.agent.v1.Coordinator`: Heartbeat, Enroll, Poll and Renew.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/grpc/agent.rs. gRPC over h2 is not served on a socket here: `agent_call` is the
# pure function the router (and the tests) call with the method path, the peer and the message bytes, and answers the status and the
# reply's bytes.
#
# `Heartbeat` is admitted by its caller first (the certificate and the deny rows), so a refused caller's message is never read; the
# message is then limited to `MAX_HEARTBEAT_BYTES` (OUT_OF_RANGE over it), decoded, turned into the JSON the coordinator reads
# (`beat_json`), and answered through `beat`, the path the JSON route takes. What the heartbeat says that the JSON has no place for (the
# installers, repositories, facts generation, operator keys, host prerequisites and the services' health) is heard from the typed
# request when its host is not retiring, and what the answer carries beside the reply (the order, the offered features, the halt
# generations, the verdict acks, the repository set, the facts, the operator keys and the prerequisites) is added to the response.
#
# `Enroll`, `Poll` and `Renew` are the enrollment's own calls: a message over `MAX_ENROLLMENT_BYTES` is OUT_OF_RANGE, a coordinator with no
# enrollment answers UNAVAILABLE with no message, and the enrollment's refusal is the status with no body. The peer's certificate goes to the enrollment, which reads it for `Renew`.
#
# The SSH facts (step H13) are heard from a host that is not retiring: its SSH report (`hear_ssh_report`), and where it was heard from with the
# host keys it reports, for the tunnels (`hear_ssh`); the BMC (`hear_bmc`) after the heartbeat is taken; and the answer carries the SSH
# access (`ssh_access_for`) when there is one to send.
#
# Differences from the Rust:
#   * The heartbeat facts of step H12 (the remote login probe, full disk access, the serial console and host health) are not heard and not
#     answered: those fields of the response stay empty.
#   * The trusted root a heartbeat says is built here from the request's two fields (`_root_said`), where the Rust has `TrustedRootSaid::of`.
#   * A message that does not decode is INTERNAL, as tonic answers it.
# =============================================================================

from proto_codec import encode_proto

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis
from hostkeeper_proto.agent import (
    HeartbeatRequest,
    HeartbeatResponse,
    HostFacts,
    Order as ProtoOrder,
    SshAccess,
    TrustedRootReason,
)
from hostkeeper_wire.identity import Identity
from hostkeeper_coordinator_ssh.ssh_access import hear_ssh
from hostkeeper_coordinator_ssh.ssh_heartbeat import hear_ssh_report, ssh_access_for
from hostkeeper_wire.wire import MAX_HEARTBEAT_BYTES

from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.rpc import Method
from hostkeeper_coordinator_fleet.facts_state import hear_facts
from hostkeeper_coordinator_fleet.heartbeat import Answered
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.verdict_acks import to_proto as acks_proto
from hostkeeper_coordinator_groups.facts import host_facts
from hostkeeper_coordinator_groups.prerequisites import hear_prerequisites, prerequisites_for
from hostkeeper_coordinator_groups.repository_push import hear_repositories, repository_set
from hostkeeper_coordinator_groups.service_health_hear import hear_services

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.bmc_report import hear_bmc
from hostkeeper_coordinator_api.beat_map import INVALID_HEARTBEAT, beat_json
from hostkeeper_coordinator_api.enrolled_seams import EnrolledSeams
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import (
    GRPC_INTERNAL,
    GRPC_INVALID_ARGUMENT,
    GRPC_OUT_OF_RANGE,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAVAILABLE,
    GRPC_UNIMPLEMENTED,
    GrpcAnswer,
    GrpcStatus,
)
from hostkeeper_coordinator_api.heartbeat_route import BeatCaller, BeatRefused, beat, beat_caller
from hostkeeper_coordinator_api.operator_support import answered, read_message, seams_of
from hostkeeper_coordinator_api.operator_keys import hear_operator_keys, operator_keys_for
from hostkeeper_coordinator_api.types import Peer

comptime AGENT_SERVICE: StaticString = "/hostkeeper.agent.v1.Coordinator/"
comptime HEARTBEAT_PATH: StaticString = "/hostkeeper.agent.v1.Coordinator/Heartbeat"
comptime ENROLL_PATH: StaticString = "/hostkeeper.agent.v1.Coordinator/Enroll"
comptime POLL_PATH: StaticString = "/hostkeeper.agent.v1.Coordinator/Poll"
comptime RENEW_PATH: StaticString = "/hostkeeper.agent.v1.Coordinator/Renew"

comptime MAX_ENROLLMENT_BYTES: Int = 8192
"""The most an `Enroll`, `Poll` or `Renew` message holds."""


def beat_status(why: BeatRefused) -> GrpcStatus:
    """The gRPC status of a refused heartbeat."""
    if why.kind == BeatRefused.FORBIDDEN:
        return GrpcStatus(GRPC_PERMISSION_DENIED, String("forbidden"))
    if why.kind == BeatRefused.DENIED:
        return GrpcStatus(GRPC_PERMISSION_DENIED, String("denied"))
    return GrpcStatus(GRPC_INVALID_ARGUMENT, String(INVALID_HEARTBEAT))


def _too_large(length: Int, limit: Int) -> GrpcStatus:
    """The status of a message over the limit, worded as the transport words it."""
    return GrpcStatus(
        GRPC_OUT_OF_RANGE,
        String("Error, decoded message length too large: found ", length, " bytes, the limit is: ", limit, " bytes"),
    )


def _root_said(request: HeartbeatRequest) -> TrustedRootSaid:
    """What `request` says of the host's trusted root; a reason this coordinator does not know is unknown."""
    var number = request.trusted_root_reason.number()
    if number < TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED or number > TrustedRootReason.TRUSTED_ROOT_REASON_UNPARSEABLE:
        return TrustedRootSaid(
            request.trusted_root_age_secs.copy(), TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED)
        )
    return TrustedRootSaid(request.trusted_root_age_secs.copy(), request.trusted_root_reason.copy())


def _hear_facts[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], mut seams: EnrolledSeams[E], who: Identity, request: HeartbeatRequest):
    """Notes the facts generation the heartbeat reported, under the fleet's lock."""
    api.coordinator.core.lock_fleet(seams)
    var state = api.coordinator.core.take_state()
    hear_facts(state.facts, who.host_id, request, api.coordinator.core.features)
    api.coordinator.core.put_state(state^)
    api.coordinator.core.unlock_fleet()


def _heartbeat[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], peer: Peer, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Heartbeat`: admission, the size limit, the decode, what the request says, the decision, and the response."""
    var caller: BeatCaller
    try:
        caller = beat_caller(api, peer)
    except why:
        return GrpcAnswer.refused(beat_status(why))
    if len(message) > MAX_HEARTBEAT_BYTES:
        return GrpcAnswer.refused(_too_large(len(message), MAX_HEARTBEAT_BYTES))
    var decoded = read_message[HeartbeatRequest](message)
    if not decoded:
        return GrpcAnswer.refused(GrpcStatus(GRPC_INTERNAL, String("failed to decode Protobuf message")))
    var request = decoded.take()
    var who = caller.identity.copy()
    var retiring = caller.retiring
    var bytes = beat_json(request, api.coordinator.core.legacy)
    var root = _root_said(request)
    var seams = EnrolledSeams[E](seams_of(api))
    if not retiring:
        if api.coordinator.core.hear_installers(who.host_id, request):
            var dropped = List[String]()
            dropped.append(String("installers"))
            _ = api.coordinator.core.note_extras_dropped(who, String("the installers break a rule"), dropped)
        hear_repositories(api.coordinator, who, request)
        _hear_facts(api, seams, who, request)
        hear_operator_keys(api.coordinator, api.keys, who, request)
        hear_prerequisites(api.coordinator, api.prerequisites, who, request)
        hear_ssh_report(api.ssh_reports, api.coordinator, who, request)
        var keys = List[String]()
        if request.ssh:
            keys = request.ssh.value().host_key_fingerprints.copy()
        hear_ssh(api.tunnels, who.host_id.as_str(), peer.address.copy(), keys^)
    var facts = Optional[HostFacts]()
    if not retiring:
        facts = host_facts(api.coordinator, seams, api.enrolled, who, request)
    var done: Answered
    try:
        done = beat(api, caller^, bytes, Optional[TrustedRootSaid](root^))
    except why:
        return GrpcAnswer.refused(beat_status(why))
    if not retiring:
        hear_bmc(api, who, request)
        hear_services(api.coordinator, who, request.services)
    var order = Optional[ProtoOrder]()
    if done.order:
        order = Optional[ProtoOrder](done.order.value().to_proto())
    var features = List[String]()
    if done.answer.features:
        features = done.answer.features.value().copy()
    var halts = Dict[String, UInt64]()
    for i in range(len(done.answer.halts)):
        halts[done.answer.halts.name_at(i)] = done.answer.halts.generation_at(i)
    var ssh_access = Optional[SshAccess]()
    if not retiring:
        ssh_access = ssh_access_for(api.coordinator, api.ssh_reports, api.ssh, api.enrolled, who, request)
    # `ssh-v1` is offered unnamed while the coordinator signs (the Rust's `self.ssh.is_some()`): the core's flag follows `api.ssh`.
    api.coordinator.core.holds_ssh_ca = Bool(api.ssh)
    var response = HeartbeatResponse(
        order^,
        api.coordinator.core.offering(request.features, features),
        halts^,
        acks_proto(done.answer.acks),
        repository_set(api.coordinator, seams, who.host_id),
        facts^,
        operator_keys_for(api.coordinator, seams, api.keys, api.enrolled, who, request),
        prerequisites_for(api.coordinator, seams, api.prerequisites, api.enrolled, who, request),
        ssh_access^,
        List[String](),
    )
    return answered(response)


def _enrollment_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: Method, peer: Peer, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Enroll`, `Poll` or `Renew`: the size limit, then the enrollment's own answer."""
    if len(message) > MAX_ENROLLMENT_BYTES:
        return GrpcAnswer.refused(_too_large(len(message), MAX_ENROLLMENT_BYTES))
    if not api.enrolled.has_enrollment():
        return GrpcAnswer.refused(GrpcStatus(GRPC_UNAVAILABLE, String()))
    try:
        return GrpcAnswer.of(api.enrolled.call(method, message, peer.der.copy()))
    except why:
        return GrpcAnswer.refused(GrpcStatus(UInt8(why.code()), why.message()))


def agent_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], path: String, peer: Peer, message: Span[UInt8, _]) -> GrpcAnswer:
    """The answer of the agent service to the call `path` with `message`, made by `peer`. A path that is none of its four methods is
    UNIMPLEMENTED with no message."""
    if path == String(HEARTBEAT_PATH):
        return _heartbeat(api, peer, message)
    if path == String(ENROLL_PATH):
        return _enrollment_call(api, Method(Method.ENROLL), peer, message)
    if path == String(POLL_PATH):
        return _enrollment_call(api, Method(Method.POLL), peer, message)
    if path == String(RENEW_PATH):
        return _enrollment_call(api, Method(Method.RENEW), peer, message)
    return GrpcAnswer.refused(GrpcStatus(GRPC_UNIMPLEMENTED, String()))
