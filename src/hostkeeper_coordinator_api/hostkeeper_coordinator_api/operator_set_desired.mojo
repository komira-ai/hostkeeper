# =============================================================================
# operator_set_desired.mojo -- `Releases.SetDesired` as the operator API answers it: the adapter for the operator's token
# (`set_desired_call`) and for CI's verified token (`set_desired_ci_call`).
# =============================================================================
#
# The port of `desired_body`, `record_proto`, `desired_proto`, `set_refusal` and `ReleasesApi::set_desired` of
# crates/hostkeeper-coordinator/src/grpc/operator.rs, over `set_desired_in` of hostkeeper_coordinator_groups.service_ci (the call the JSON
# route `POST /v1/desired` makes). The request becomes the JSON body that route reads, and what the body cannot carry (the
# precondition `if_generation` and the write id, as a `WriteAsk`; the release `targets`; the `host_group`); the answer is the state as
# stored, the service's write record, and the roles whose limits were dropped.
#
# The credential decides the setter: CI's token (`set_desired_ci_call`: `Setter.ci()`, the allow-list of its entry decides what it may
# set) or the operator's (`set_desired_call`: `Setter.of_operator`, any service the coordinator manages). A caller that is neither,
# a CI token the router admitted as no operator included, is `unauthorized`.
#
# The order is the Rust's: the caller, then `not_in_host_group` for a request that names a host group while the coordinator holds none,
# then the body (`invalid_request` for no desired state, a write id that is not 1 to 128 visible ASCII characters, or two package digests
# that differ), then the set, whose refusals `set_refusal` maps.
#
# Differences from the Rust: `Admitted::Ci(verified)` is the argument of `set_desired_ci_call` (a `Caller.ci()` carries no `Verified`); the
# body is built with komira's JSON writer; bytes that are no message are `invalid_request`.
# =============================================================================

from json import JsonValue
from log import ArgStr, Field, error

from hostkeeper_oidc import Clock, KeySource, SpentJtis, Verified
from hostkeeper_proto.operator import (
    DesiredState,
    ReleasesRefusal,
    Replaced as ProtoReplaced,
    SetDesiredRequest,
    SetDesiredResponse,
    WriteRecord as ProtoWriteRecord,
)
from hostkeeper_proto.release import TargetList
from proto_codec import decode_proto

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired import Desired
from hostkeeper_coordinator_store.errors import DesiredError, OpsError
from hostkeeper_coordinator_store.role_limits import RoleLimits
from hostkeeper_coordinator_store.write_record import WriteAsk, WriteId, WriteRecord

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.service_ci import set_desired_in
from hostkeeper_coordinator_groups.service_errors import SetError
from hostkeeper_coordinator_groups.service_set import SetOutcome, Setter

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GRPC_INTERNAL, GrpcAnswer, GrpcStatus
from hostkeeper_coordinator_api.operator_support import answered, read_message, refused, seams_of, unimplemented
from hostkeeper_coordinator_api.refusals import SVC_RELEASES

comptime _R = ReleasesRefusal


struct _Asked(Movable):
    """What a `SetDesiredRequest` asks of the set: the JSON body the route reads, and what the body does not carry."""

    var body: String
    var ask: WriteAsk

    def __init__(out self, var body: String, var ask: WriteAsk):
        self.body = body^
        self.ask = ask^


def _limits(limits: Dict[String, UInt32]) raises -> JsonValue:
    """The limits of a request as the JSON object the route reads."""
    var out = JsonValue.empty_object()
    for item in limits.items():
        out.set_member(item.key.copy(), JsonValue.from_u64(UInt64(item.value)))
    return out^


def _desired_body(request: SetDesiredRequest) -> Optional[_Asked]:
    """The JSON body `POST /v1/desired` reads for `request`, and what the request asks of the store beside it: its `if_generation` and
    its write id (a `WriteAsk`). None (`invalid_request`) when it names no desired state, a write id that is not 1 to 128 visible ASCII
    characters, or two package digests that differ. An empty `service` names none, which the route reads as the legacy service. A
    release index and its digest are passed as the keys `release_index` and `release_index_digest`, which the route checks."""
    var write_id = Optional[WriteId]()
    if request.write_id:
        try:
            write_id = Optional[WriteId](WriteId.parse(request.write_id.value()))
        except:
            return Optional[_Asked]()
    var ask = WriteAsk(request.if_generation.copy(), write_id^)
    if not request.desired:
        return Optional[_Asked]()
    ref desired = request.desired.value()
    var digest = desired.package_digest.copy()
    if digest and request.package_digest and digest.value() != request.package_digest.value():
        return Optional[_Asked]()
    if not digest:
        digest = request.package_digest.copy()
    try:
        var body = JsonValue.empty_object()
        body.set_member("version", JsonValue.from_string(desired.version.copy()))
        body.set_member("max_updating", _limits(desired.max_updating))
        body.set_member("min_up", _limits(desired.min_up))
        if request.service != "":
            body.set_member("service", JsonValue.from_string(request.service.copy()))
        if digest:
            body.set_member("release_digest", JsonValue.from_string(digest.value().copy()))
        if request.release_index:
            body.set_member("release_index", JsonValue.from_string(request.release_index.value().copy()))
        if request.release_index_digest:
            body.set_member("release_index_digest", JsonValue.from_string(request.release_index_digest.value().copy()))
        return Optional[_Asked](_Asked(body.serialize(), ask^))
    except:
        return Optional[_Asked]()


def _min_up_proto(limits: RoleLimits) -> Dict[String, UInt32]:
    """The minimums as the format writes them: `storage` and `frontend` named, 0 when not set."""
    var written = limits.min_up_written()
    var out = Dict[String, UInt32]()
    var roles = written.roles()
    for i in range(len(roles)):
        out[roles[i].copy()] = written.min_up_of(roles[i])
    return out^


def _max_updating_proto(limits: RoleLimits) -> Dict[String, UInt32]:
    """The limits of the roles the state names."""
    var out = Dict[String, UInt32]()
    var roles = limits.roles()
    for i in range(len(roles)):
        out[roles[i].copy()] = limits.max_updating_of(roles[i])
    return out^


def desired_proto(desired: Desired) raises -> DesiredState:
    """`desired` as `hostkeeper.operator.v1` says it, with the limits as the JSON route writes them."""
    var out = decode_proto[DesiredState](List[UInt8]())
    out.version = desired.version.as_str()
    out.max_updating = _max_updating_proto(desired.max_updating)
    out.min_up = _min_up_proto(desired.min_up)
    if desired.release_digest:
        out.package_digest = Optional[String](desired.release_digest.value().as_str())
    if desired.release_index:
        out.release_index_digest = Optional[String](desired.release_index.value().digest.as_str())
    return out^


def record_proto(record: WriteRecord) raises -> ProtoWriteRecord:
    """`record` as `hostkeeper.operator.v1` says it, the replaced minimums as the desired state's are written (`storage` and
    `frontend` named)."""
    var out = decode_proto[ProtoWriteRecord](List[UInt8]())
    out.generation = record.generation
    if record.replaced:
        var replaced = decode_proto[ProtoReplaced](List[UInt8]())
        replaced.version = record.replaced.value().version.as_str()
        replaced.min_up = _min_up_proto(record.replaced.value().min_up)
        out.replaced = Optional[ProtoReplaced](replaced^)
    if record.write_id:
        out.write_id = Optional[String](record.write_id.value().as_str())
    return out^


def _desired_number(why: DesiredError) -> Int:
    """The refusal of `Releases` for a desired state the set refused."""
    if why.kind == DesiredError.UNKNOWN_SERVICE:
        return _R.RELEASES_REFUSAL_UNKNOWN_SERVICE
    if why.kind == DesiredError.INDEX_INVALID:
        return _R.RELEASES_REFUSAL_INDEX_INVALID
    if why.kind == DesiredError.INDEX_DIGEST_MISMATCH:
        return _R.RELEASES_REFUSAL_INDEX_DIGEST_MISMATCH
    if why.kind == DesiredError.GENERATION_CONFLICT:
        return _R.RELEASES_REFUSAL_GENERATION_CONFLICT
    return _R.RELEASES_REFUSAL_INVALID_REQUEST


def set_refusal(why: SetError) -> Int:
    """The value of `ReleasesRefusal` for a desired state the set refused (`set_refusal` of the Rust adapter)."""
    if why.kind == SetError.UNAUTHORIZED:
        return _R.RELEASES_REFUSAL_UNAUTHORIZED
    if why.kind == SetError.UNAVAILABLE:
        return _R.RELEASES_REFUSAL_KEYS_UNAVAILABLE
    if why.kind == SetError.FORBIDDEN:
        return _R.RELEASES_REFUSAL_FORBIDDEN
    if why.kind == SetError.INVALID:
        return _desired_number(why.desired.value())
    if why.kind == SetError.UNPARSEABLE_VERSION or why.kind == SetError.DIGEST_CONFLICT:
        return _R.RELEASES_REFUSAL_INVALID_REQUEST
    if why.kind == SetError.TARGET_INVALID:
        return _R.RELEASES_REFUSAL_TARGET_INVALID
    if why.kind == SetError.RELEASE_EXISTS:
        return _R.RELEASES_REFUSAL_RELEASE_EXISTS
    if why.kind == SetError.REPOSITORY_UNKNOWN:
        return _R.RELEASES_REFUSAL_REPOSITORY_UNKNOWN
    if why.kind == SetError.BELOW_MIN_VERSION:
        return _R.RELEASES_REFUSAL_BELOW_MIN_VERSION
    if why.kind == SetError.BAD_VERSION:
        return _R.RELEASES_REFUSAL_HELD_BAD
    if why.kind == SetError.NOT_IN_HOST_GROUP:
        return _R.RELEASES_REFUSAL_NOT_IN_HOST_GROUP
    if why.kind == SetError.AMBIGUOUS_HOST_GROUP:
        return _R.RELEASES_REFUSAL_AMBIGUOUS_HOST_GROUP
    if why.kind == SetError.LIMITS_IN_HOST_GROUP:
        return _R.RELEASES_REFUSAL_LIMITS_IN_HOST_GROUP
    if why.kind == SetError.OPS:
        var ops = why.ops.value().copy()
        if ops.kind == OpsError.DESIRED_CHANGED:
            return _R.RELEASES_REFUSAL_STATE_CHANGED
        error["an operator's change could not be written: nothing changed", "hostkeeper_coordinator_api.operator_set_desired"](
            Field("why", ArgStr(String(ops)))
        )
        if ops.kind == OpsError.AUDIT_UNAVAILABLE:
            return _R.RELEASES_REFUSAL_AUDIT_UNAVAILABLE
        return _R.RELEASES_REFUSAL_STORE_FAILED
    error["the desired state could not be stored", "hostkeeper_coordinator_api.operator_set_desired"](
        Field("why", ArgStr(String(why)))
    )
    return _R.RELEASES_REFUSAL_STORE_FAILED


def _set[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], var setter: Setter, message: Span[UInt8, _]) -> GrpcAnswer:
    """The set of the request in `message` by `setter`, once its caller is judged."""
    var read = read_message[SetDesiredRequest](message)
    if not read:
        return refused(SVC_RELEASES, _R.RELEASES_REFUSAL_INVALID_REQUEST)
    var request = read.take()
    if request.host_group != "" and not api.coordinator.core.in_group_mode():
        return refused(SVC_RELEASES, _R.RELEASES_REFUSAL_NOT_IN_HOST_GROUP)
    var asked = _desired_body(request)
    if not asked:
        return refused(SVC_RELEASES, _R.RELEASES_REFUSAL_INVALID_REQUEST)
    var targets = Optional[Dict[String, TargetList]]()
    if len(request.targets) > 0:
        targets = Optional[Dict[String, TargetList]](request.targets.copy())
    var seams = seams_of(api)
    var taken = asked.take()
    var outcome = Optional[SetOutcome]()
    var failure = Optional[SetError]()
    try:
        outcome = Optional[SetOutcome](
            set_desired_in(api.coordinator, seams, setter, taken.body, taken.ask, targets, request.host_group)
        )
    except why:
        failure = Optional[SetError](why^)
    if failure:
        return refused(SVC_RELEASES, set_refusal(failure.value()))
    var done = outcome.take()
    try:
        var response = decode_proto[SetDesiredResponse](List[UInt8]())
        response.desired = Optional[DesiredState](desired_proto(done.set.desired))
        if done.record:
            response.record = Optional[ProtoWriteRecord](record_proto(done.record.value()))
        response.dropped_roles = done.set.dropped_roles.copy()
        return answered(response)
    except:
        return GrpcAnswer.refused(GrpcStatus(GRPC_INTERNAL, String()))


def set_desired_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Releases.SetDesired` of the encoded request `message` as the operator `caller`: the encoded `SetDesiredResponse`, or the status
    of the refusal. A method this adapter lacks is UNIMPLEMENTED with no message; a caller that is not an operator (CI's token the
    router admitted as no operator included) is `unauthorized`, whatever the bytes."""
    if method != "SetDesired":
        return unimplemented()
    try:
        var operator = caller.operator()
        return _set(api, Setter.of_operator(operator^), message)
    except:
        return refused(SVC_RELEASES, _R.RELEASES_REFUSAL_UNAUTHORIZED)


def set_desired_ci_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], var verified: Verified, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Releases.SetDesired` of the encoded request `message` as CI, by the token the router verified: as `set_desired_call`, with
    CI's allow-list deciding what may be set and the audit naming CI."""
    return _set(api, Setter.ci(verified^), message)
