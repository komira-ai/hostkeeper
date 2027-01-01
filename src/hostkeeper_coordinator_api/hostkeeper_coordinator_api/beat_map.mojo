# =============================================================================
# beat_map.mojo -- a `HeartbeatRequest` of `hostkeeper.agent.v1` as the JSON heartbeat of `hostkeeper_wire`, the bytes
# `POST /v1/heartbeat` reads.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/grpc/beat_map.rs. The coordinator reads a heartbeat in one place (the JSON
# reader of `hostkeeper_wire`), so the gRPC `Heartbeat` is turned into the JSON it reads and no rule is written twice: what the
# JSON reader drops (a bad optional fact, a bad `services` list) or refuses, it drops or refuses here. A fact the request
# leaves unspecified is left out of the JSON, which is how the JSON says it too; a required one left unspecified (the
# platform, a health, an outcome) is a missing key, which the reader refuses or drops with its list.
#
# The JSON's top level is the entry of `services` named by the coordinator's legacy service, when the coordinator has one and
# the heartbeat does not announce `order-v1`: that entry's facts are the top level and the others are `services`. In every
# other case the top level is the agent itself (its version, health `healthy`, no update) and every entry is in `services`,
# which is written even when it is empty. A fact that has no field in the JSON (the start of an update, a pin, the installer,
# the drift, the health body, the restarts) is left out. An update's detail is kept as its `detail` key, which the reader cuts to
# `MAX_DETAIL_BYTES`, ending in `…` when it is cut; its log tail is kept as `log_tail` when it holds a line; the deferrals of a
# running `verify` are `step.deferrals`. The host's clock and certificate (`sent_unix`, `cert_not_after_unix`,
# `last_renew_error`) are top-level keys, each only when the request sets it, and so is the maintenance report, as
# `maintenance`: standard padded base64 of its encoding.
#
# Differences from the Rust:
#   * `beat_json` is the Rust `json`; `beat_map` is the typed `Heartbeat` the reader makes of those bytes (the gRPC adapter
#     reads the bytes itself, through the same `beat` of the JSON route, so that what the reader dropped is counted once).
#   * The keys are written in the order they are built, not the sorted order serde_json's map gives: the reader does not read
#     the order.
#   * The text of a JSON string is the one of komira's `json` (RFC 8259 escapes), as serde_json writes it.
# =============================================================================

from encoding import base64_encode
from json import JsonValue
from proto_codec import encode_proto

from hostkeeper_proto.agent import (
    CommitState,
    FailureClass,
    FailurePhase,
    Health,
    HeartbeatRequest,
    Outcome,
    Platform,
    ServiceBeat,
    UpdateResult,
)
from hostkeeper_wire import Heartbeat, ORDER_FEATURE, read_heartbeat

from hostkeeper_coordinator_api.grpc_status import GRPC_INVALID_ARGUMENT, GrpcStatus

comptime INVALID_HEARTBEAT: StaticString = "invalid_heartbeat"
"""The token of `CoordinatorRefusal` a heartbeat the coordinator cannot read is refused with."""


def platform_word(platform: Platform) -> Optional[String]:
    """The platform's name on the JSON route; none for an unspecified platform and for a number the proto does not know."""
    var number = platform.number()
    if number == Platform.PLATFORM_LINUX_X86_64:
        return Optional[String](String("linux-x86_64"))
    if number == Platform.PLATFORM_LINUX_ARM64:
        return Optional[String](String("linux-arm64"))
    if number == Platform.PLATFORM_DARWIN_ARM64:
        return Optional[String](String("darwin-arm64"))
    return Optional[String]()


def health_word(health: Health) -> Optional[String]:
    """The health's name on the JSON route. `silent` is the coordinator's word for a host it has not heard from, never one a
    daemon reports, so a heartbeat that carries it names no health, as an unspecified one does."""
    var number = health.number()
    if number == Health.HEALTH_HEALTHY:
        return Optional[String](String("healthy"))
    if number == Health.HEALTH_UNHEALTHY:
        return Optional[String](String("unhealthy"))
    if number == Health.HEALTH_ABSENT:
        return Optional[String](String("absent"))
    return Optional[String]()


def outcome_word(outcome: Outcome) -> Optional[String]:
    """The outcome's name on the JSON route."""
    var number = outcome.number()
    if number == Outcome.OUTCOME_SUCCEEDED:
        return Optional[String](String("succeeded"))
    if number == Outcome.OUTCOME_FAILED:
        return Optional[String](String("failed"))
    return Optional[String]()


def phase_word(phase: FailurePhase) -> Optional[String]:
    """The failure phase's name on the JSON route."""
    var number = phase.number()
    if number == FailurePhase.FAILURE_PHASE_BEFORE_COMMIT:
        return Optional[String](String("before_commit"))
    if number == FailurePhase.FAILURE_PHASE_GATE_RELEASE:
        return Optional[String](String("gate_release"))
    if number == FailurePhase.FAILURE_PHASE_GATE_ENVIRONMENT:
        return Optional[String](String("gate_environment"))
    if number == FailurePhase.FAILURE_PHASE_AFTER_COMMIT:
        return Optional[String](String("after_commit"))
    if number == FailurePhase.FAILURE_PHASE_HALT:
        return Optional[String](String("halt"))
    return Optional[String]()


def class_word(class_: FailureClass) -> Optional[String]:
    """The failure class's name on the JSON route."""
    var number = class_.number()
    if number == FailureClass.FAILURE_CLASS_RELEASE:
        return Optional[String](String("release"))
    if number == FailureClass.FAILURE_CLASS_ENVIRONMENT:
        return Optional[String](String("environment"))
    return Optional[String]()


def commit_word(commit: CommitState) -> Optional[String]:
    """The commit state's name on the JSON route."""
    var number = commit.number()
    if number == CommitState.COMMIT_STATE_UNCOMMITTED:
        return Optional[String](String("uncommitted"))
    if number == CommitState.COMMIT_STATE_COMMITTED:
        return Optional[String](String("committed"))
    return Optional[String]()


def _text_or_null(text: Optional[String]) -> JsonValue:
    """A string member that is `null` when absent, as serde writes an `Option<String>`."""
    if text:
        return JsonValue.from_string(text.value().copy())
    return JsonValue.null()


def _number_or_null(number: Optional[UInt64]) -> JsonValue:
    """A number member that is `null` when absent, as serde writes an `Option<u64>`."""
    if number:
        return JsonValue.from_u64(number.value())
    return JsonValue.null()


def _update_result(update: UpdateResult) raises -> JsonValue:
    """The last update as the JSON `last_update`."""
    var object = JsonValue.empty_object()
    object.set_member(String("target"), JsonValue.from_string(update.target.copy()))
    var outcome = outcome_word(update.outcome)
    if outcome:
        object.set_member(String("outcome"), JsonValue.from_string(outcome.take()))
    var phase = phase_word(update.phase)
    if phase:
        object.set_member(String("phase"), JsonValue.from_string(phase.take()))
    var class_ = class_word(update.class_)
    if class_:
        object.set_member(String("class"), JsonValue.from_string(class_.take()))
    if update.reason.byte_length() > 0:
        object.set_member(String("reason"), JsonValue.from_string(update.reason.copy()))
    if update.order_id:
        object.set_member(String("order_id"), JsonValue.from_string(update.order_id.value().copy()))
    if update.order_try:
        object.set_member(String("order_try"), JsonValue.from_u64(update.order_try.value()))
    if update.detail:
        object.set_member(String("detail"), JsonValue.from_string(update.detail.value().copy()))
    if len(update.log_tail) > 0:
        var lines = JsonValue.empty_array()
        for i in range(len(update.log_tail)):
            lines.push(JsonValue.from_string(update.log_tail[i].copy()))
        object.set_member(String("log_tail"), lines^)
    return object^


def _facts(entry: ServiceBeat, mut object: JsonValue) raises:
    """Writes what `entry` says of its service into `object`, as the JSON keys of the top level and of a `services` entry
    share them (the name is not among them)."""
    object.set_member(String("version"), JsonValue.from_string(entry.version.copy()))
    var health = health_word(entry.health)
    if health:
        object.set_member(String("health"), JsonValue.from_string(health.take()))
    if entry.last_update:
        object.set_member(String("last_update"), _update_result(entry.last_update.value()))
    if entry.updating:
        object.set_member(String("updating"), JsonValue.from_string(entry.updating.value().copy()))
    if entry.step:
        ref step = entry.step.value()
        var read = JsonValue.empty_object()
        read.set_member(String("name"), JsonValue.from_string(step.name.copy()))
        read.set_member(String("attempt"), JsonValue.from_u64(UInt64(step.attempt)))
        if step.deferrals:
            ref deferrals = step.deferrals.value()
            var held = JsonValue.empty_object()
            held.set_member(String("count"), JsonValue.from_u64(UInt64(deferrals.count)))
            held.set_member(String("reason"), _text_or_null(deferrals.reason))
            held.set_member(String("detail"), _text_or_null(deferrals.detail))
            held.set_member(String("since_unix"), _number_or_null(deferrals.since_unix))
            read.set_member(String("deferrals"), held^)
        object.set_member(String("step"), read^)
    var commit = commit_word(entry.commit)
    if commit:
        object.set_member(String("commit"), JsonValue.from_string(commit.take()))
    if len(entry.step_secs) > 0:
        var secs = JsonValue.empty_object()
        for item in entry.step_secs.items():
            secs.set_member(item.key.copy(), JsonValue.from_u64(item.value))
        object.set_member(String("step_secs"), secs^)
    if entry.promotion_pending:
        object.set_member(String("promotion_pending"), JsonValue.from_bool(True))
    if entry.record_try:
        object.set_member(String("record_try"), JsonValue.from_u64(entry.record_try.value()))
    if entry.deferred:
        ref deferred = entry.deferred.value()
        var report = JsonValue.empty_object()
        report.set_member(String("target"), JsonValue.from_string(deferred.target.copy()))
        report.set_member(String("reason"), JsonValue.from_string(deferred.reason.copy()))
        report.set_member(String("retry_after_secs"), JsonValue.from_u64(deferred.retry_after_secs))
        object.set_member(String("deferred"), report^)
    if entry.health_reason:
        object.set_member(String("health_reason"), JsonValue.from_string(entry.health_reason.value().copy()))
    if entry.local_halt:
        ref halt = entry.local_halt.value()
        var held = JsonValue.empty_object()
        held.set_member(String("reason"), _text_or_null(halt.reason))
        held.set_member(String("generation"), JsonValue.from_u64(halt.generation))
        held.set_member(String("age_secs"), _number_or_null(halt.age_secs))
        object.set_member(String("local_halt"), held^)


def _order_v1(request: HeartbeatRequest) -> Bool:
    """Whether the heartbeat announces `order-v1`."""
    for i in range(len(request.features)):
        if request.features[i] == String(ORDER_FEATURE):
            return True
    return False


def _top_of(request: HeartbeatRequest, legacy: Optional[String]) -> Int:
    """The index of the entry that is the JSON's top level: the one named by `legacy` when the heartbeat does not announce
    `order-v1`; -1 for none."""
    if not legacy or _order_v1(request):
        return -1
    for i in range(len(request.services)):
        if request.services[i].name == legacy.value():
            return i
    return -1


def _build(request: HeartbeatRequest, legacy: Optional[String]) raises -> String:
    """The JSON text of `beat_json`."""
    var top = _top_of(request, legacy)
    var object = JsonValue.empty_object()
    var platform = platform_word(request.platform)
    if platform:
        object.set_member(String("platform"), JsonValue.from_string(platform.take()))
    if top >= 0:
        _facts(request.services[top], object)
    else:
        object.set_member(String("health"), JsonValue.from_string(String("healthy")))
        if request.agent:
            object.set_member(String("version"), JsonValue.from_string(request.agent.value().version.copy()))
    var services = JsonValue.empty_array()
    for i in range(len(request.services)):
        if i == top:
            continue
        var one = JsonValue.empty_object()
        _facts(request.services[i], one)
        one.set_member(String("name"), JsonValue.from_string(request.services[i].name.copy()))
        services.push(one^)
    object.set_member(String("services"), services^)
    if len(request.features) > 0:
        var features = JsonValue.empty_array()
        for i in range(len(request.features)):
            features.push(JsonValue.from_string(request.features[i].copy()))
        object.set_member(String("agent_features"), features^)
    if request.agent and request.agent.value().name.byte_length() > 0 and request.agent.value().version.byte_length() > 0:
        var agent = JsonValue.empty_object()
        agent.set_member(String("name"), JsonValue.from_string(request.agent.value().name.copy()))
        agent.set_member(String("version"), JsonValue.from_string(request.agent.value().version.copy()))
        object.set_member(String("agent"), agent^)
    if request.sent_unix:
        object.set_member(String("sent_unix"), JsonValue.from_u64(request.sent_unix.value()))
    if request.cert_not_after_unix:
        object.set_member(String("cert_not_after_unix"), JsonValue.from_u64(request.cert_not_after_unix.value()))
    if request.last_renew_error:
        object.set_member(String("last_renew_error"), JsonValue.from_string(request.last_renew_error.value().copy()))
    if request.maintenance:
        var encoded = encode_proto(request.maintenance.value())
        object.set_member(String("maintenance"), JsonValue.from_string(base64_encode(Span(encoded))))
    return object.serialize()


def beat_json(request: HeartbeatRequest, legacy: Optional[String]) -> List[UInt8]:
    """The JSON heartbeat of `request` for a coordinator whose legacy service is `legacy`: the bytes `read_heartbeat` reads. A
    request that cannot be written (which no request is) gives no bytes, which the reader refuses."""
    try:
        var text = _build(request, legacy)
        return List[UInt8](text.as_bytes())
    except:
        return List[UInt8]()


def beat_map(request: HeartbeatRequest, legacy: Optional[String]) raises GrpcStatus -> Heartbeat:
    """The heartbeat the JSON reader makes of `request`. Raises INVALID_ARGUMENT `invalid_heartbeat` for a message the reader
    refuses (no platform, a version that is none), and for one that lists no usable service when there is no legacy service for
    its top level to stand for (the list the reader dropped, from an agent that announced `order-v1`)."""
    var bytes = beat_json(request, legacy)
    var read: Heartbeat
    try:
        read = read_heartbeat(bytes, legacy).beat.copy()
    except:
        raise GrpcStatus(GRPC_INVALID_ARGUMENT, String(INVALID_HEARTBEAT))
    var standing = legacy
    for i in range(len(read.agent_features)):
        if read.agent_features[i] == String(ORDER_FEATURE):
            standing = Optional[String]()
    if not standing and not read.services:
        raise GrpcStatus(GRPC_INVALID_ARGUMENT, String(INVALID_HEARTBEAT))
    return read^
