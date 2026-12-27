# =============================================================================
# wire.mojo -- the heartbeat an updater sends the coordinator.
# =============================================================================
#
# The port of the heartbeat types of crates/hostkeeper-wire/src/wire.rs
# (`docs/design/host-updates.md`).
#
# The heartbeat holds only what the host knows about itself: its platform, the
# version it runs, its health, the result of its last update, and the target of
# the update that is running now. Who the host is (its host id and its role) is
# not in it: the coordinator reads that from the host's certificate, so a
# heartbeat cannot speak for another host. A reader ignores a field it does not
# know, so an updater newer than the coordinator can add one.
#
# `Heartbeat.from_json` is the strict read (serde's derived reader of the Rust
# type): a field named twice is refused, and a bad value of a field that has no
# `lenient` reader is a refusal. The fields the Rust crate reads with
# `lenient` (a value this reader does not know reads as none, and costs
# nothing) are read here by the `lenient_*` helpers, which read the value as
# serde reads a `serde_json::Value`: a key named twice inside it keeps its last
# value. The loose read, which keeps a host whose optional facts are bad
# (`read_heartbeat`), is in `heartbeat_read.mojo`.
#
# Writing: `to_json` writes the members in the order of the Rust struct's
# fields, skipping what `skip_serializing_if` skips (an absent `last_update` and
# `updating` are written as `null`), so `write()` is the compact text serde
# writes.
#
# =============================================================================

from json import JsonValue, parse_json_value

from hostkeeper_wire._json_read import (
    WireError,
    deny_unknown,
    invalid_type,
    member,
    present,
    read_bool,
    read_string,
    required,
    struct_object,
    unknown_variant,
    variant_name,
)
from hostkeeper_wire.names import Platform
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire_report import (
    Class,
    CommitState,
    DeferredReport,
    LocalHalt,
    MAX_SERVICES,
    OrderId,
    Phase,
    StepRun,
    StepSecs,
    Token,
    is_service_name,
    lenient_token,
    lenient_u64,
    put_element,
    put_member,
    read_detail,
    read_features,
    read_log_tail,
)

comptime HEARTBEAT_PATH: StaticString = "/v1/heartbeat"
"""The path an updater posts its heartbeat to."""

comptime MAX_HEARTBEAT_BYTES: Int = 16 * 1024
"""The most bytes of a heartbeat the coordinator reads. A beat with every optional fact at its bounds, for the legacy
service and sixteen services, can exceed it; the agent trims optional facts first to keep a beat under it."""

comptime MAX_RENEW_ERROR: Int = 256
"""The most bytes of a heartbeat's `last_renew_error` that are sent and read."""

comptime HALTED_REFUSAL: StaticString = "halted"
"""The reason of the refusal a daemon gives every order of a service it holds a halt of (`ServiceBeat.local_halt`)
until a greater halt generation lifts it."""

comptime LEGACY_AGENT_NAME: StaticString = "kbf-updater"
"""The name an agent that sends no `agent` is counted under."""

comptime HEARTBEAT_FIELDS: StaticString = (
    "platform version health last_update? updating? services? agent_features? step? commit? step_secs?"
    " promotion_pending? deferred? agent? sent_unix? cert_not_after_unix? last_renew_error? record_try? local_halt?"
    " maintenance?"
)
"""The fields of a heartbeat in the Rust struct's order, `?` after each that has a default: an array's elements are
these, one each (`struct_object`)."""

comptime SERVICE_BEAT_FIELDS: StaticString = (
    "name version health last_update? updating? step? commit? step_secs? promotion_pending? deferred? record_try?"
    " local_halt? health_reason?"
)
"""The fields of a service entry, as `HEARTBEAT_FIELDS` are a heartbeat's."""

comptime _CONTINUATION_MASK: Int = 0xC0
comptime _CONTINUATION: Int = 0x80  # the byte of a UTF-8 continuation: `10xxxxxx`


def TRY_REFUSALS() -> List[String]:
    """The reasons of the refusals a daemon gives an order for its try alone: the same try as its step record's for
    another package (`try_conflict`), or a lower one (`stale_try`).
    """
    var reasons = List[String]()
    reasons.append("try_conflict")
    reasons.append("stale_try")
    return reasons^


def same_optional[T: Equatable & Copyable & Movable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether `a` and `b` are both empty or both hold equal values."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()


# =============================================================================
# Health and Outcome.
# =============================================================================


@fieldwise_init
struct Health(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Whether the host serves what it should: `HEALTHY`, `UNHEALTHY` or `ABSENT`, spelled in snake case on the wire."""

    var _index: Int

    comptime HEALTHY = Health(0)  # the host's node passes its health check
    comptime UNHEALTHY = Health(1)  # it does not, or the updater cannot tell
    # Declared on the host and never registered; an agent sends it only to a coordinator that advertised `heartbeat-v2`.
    comptime ABSENT = Health(2)

    @staticmethod
    def parse(text: String) -> Optional[Health]:
        """The health `as_str` spells `text` for; none for any other text."""
        if text == "healthy":
            return Optional[Health](Self.HEALTHY)
        if text == "unhealthy":
            return Optional[Health](Self.UNHEALTHY)
        if text == "absent":
            return Optional[Health](Self.ABSENT)
        return Optional[Health]()

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The health a JSON string names, or an object of that name alone whose value is `null` (`variant_name`);
        another name is an unknown variant."""
        var text = variant_name(value)
        var found = Self.parse(text)
        if not found:
            var names = List[String]()
            names.append("healthy")
            names.append("unhealthy")
            names.append("absent")
            raise unknown_variant(text, names)
        return found.value()

    def as_str(self) -> StaticString:
        """The word on the wire: `healthy`, `unhealthy` or `absent`."""
        if self._index == 0:
            return "healthy"
        if self._index == 1:
            return "unhealthy"
        return "absent"

    def to_json(self) -> JsonValue:
        """The health as a JSON string."""
        return JsonValue.from_string(String(self.as_str()))

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


@fieldwise_init
struct Outcome(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How an update ended on the host: `SUCCEEDED` or `FAILED`, spelled in snake case on the wire."""

    var _index: Int

    comptime SUCCEEDED = Outcome(0)  # the host runs the target and confirmed it healthy
    comptime FAILED = Outcome(1)  # the host is back on the version it ran before (or could not leave it)

    @staticmethod
    def parse(text: String) -> Optional[Outcome]:
        """The outcome `as_str` spells `text` for; none for any other text."""
        if text == "succeeded":
            return Optional[Outcome](Self.SUCCEEDED)
        if text == "failed":
            return Optional[Outcome](Self.FAILED)
        return Optional[Outcome]()

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The outcome a JSON string names, or an object of that name alone whose value is `null` (`variant_name`);
        another name is an unknown variant."""
        var text = variant_name(value)
        var found = Self.parse(text)
        if not found:
            var names = List[String]()
            names.append("succeeded")
            names.append("failed")
            raise unknown_variant(text, names)
        return found.value()

    def as_str(self) -> StaticString:
        """The word on the wire: `succeeded` or `failed`."""
        if self._index == 0:
            return "succeeded"
        return "failed"

    def to_json(self) -> JsonValue:
        """The outcome as a JSON string."""
        return JsonValue.from_string(String(self.as_str()))

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


# =============================================================================
# The lenient readers: a field whose bad value is none, never a refusal.
# =============================================================================
#
# serde's derive refuses a field named twice before it reads the field's value,
# whatever reader the field has, so `member(obj, key, strict)` is called for it
# first. `lenient` then reads the value as a `serde_json::Value`, and a value
# that is not one of `T` is none: nothing of it is refused, and a key named
# twice inside it keeps its last value (`strict = False` below).


def lenient_string(obj: JsonValue, key: String, strict: Bool) raises WireError -> Optional[String]:
    """The `Option<String>` field `key` of `obj`, read leniently: none when it is absent or no text."""
    var found = member(obj, key, strict)
    if not found:
        return Optional[String]()
    try:
        return Optional[String](read_string(found.value()))
    except:
        return Optional[String]()


def lenient_local_halt(obj: JsonValue, key: String, strict: Bool) raises WireError -> Optional[LocalHalt]:
    """The `Option<LocalHalt>` field `key` of `obj`, read leniently: none when it is absent or no `LocalHalt`."""
    var found = member(obj, key, strict)
    if not found:
        return Optional[LocalHalt]()
    try:
        return Optional[LocalHalt](LocalHalt.from_json(found.value(), False))
    except:
        return Optional[LocalHalt]()


def _lenient_phase(obj: JsonValue, strict: Bool) raises WireError -> Optional[Phase]:
    var found = member(obj, "phase", strict)
    if not found:
        return Optional[Phase]()
    try:
        return Optional[Phase](Phase.from_json(found.value()))
    except:
        return Optional[Phase]()


def _lenient_class(obj: JsonValue, strict: Bool) raises WireError -> Optional[Class]:
    var found = member(obj, "class", strict)
    if not found:
        return Optional[Class]()
    try:
        return Optional[Class](Class.from_json(found.value()))
    except:
        return Optional[Class]()


def _lenient_order_id(obj: JsonValue, strict: Bool) raises WireError -> Optional[OrderId]:
    var found = member(obj, "order_id", strict)
    if not found:
        return Optional[OrderId]()
    try:
        return Optional[OrderId](OrderId.from_json(found.value()))
    except:
        return Optional[OrderId]()


def read_platform(value: JsonValue) raises WireError -> Platform:
    """A platform as the wire spells it: a JSON string naming one of the three platforms."""
    var text = read_string(value)
    var platform = Platform.parse(text)
    if not platform:
        raise WireError("not a platform: linux-x86_64, linux-arm64 or darwin-arm64")
    return platform.value()


# =============================================================================
# UpdateResult.
# =============================================================================


struct UpdateResult(Copyable, Equatable, Movable):
    """The last update the host ran.

    Two results are equal when every field but `detail` and `log_tail` is: they are prose for people, and the halts,
    acknowledgements and set-aside reports that compare results keep their identity whether or not the copy they hold
    has them (one stored before the field existed has none).
    """

    var target: Version
    """The version it was told to run."""
    var outcome: Outcome
    """How it ended."""
    var phase: Optional[Phase]
    """Where a failure happened. A value this reader does not know reads as none."""
    var class_: Optional[Class]
    """Whom a failure is blamed on (the JSON key is `class`). A value this reader does not know reads as none."""
    var reason: Optional[Token]
    """The check or cause of a failure, as a token. A value that is no token reads as none."""
    var order_id: Optional[OrderId]
    """The order this verdict ends. Absent from an updater that predates it; a value that is no order id reads as
    none."""
    var order_try: Optional[UInt64]
    """Which try of the order this verdict ends, from 1. A value that is no whole number reads as none."""
    var detail: Optional[String]
    """What the hook or the updater said of the outcome, in prose, cut to `MAX_DETAIL_BYTES` ending in the cut mark
    when it is read longer. A value that is not a string reads as none."""
    var log_tail: List[String]
    """The end of the standard error of the step that decided the outcome: its last `MAX_LOG_TAIL_LINES` lines, each
    cut to `MAX_LOG_TAIL_LINE` bytes. Not a list of strings reads as empty."""

    def __init__(out self, var target: Version, outcome: Outcome):
        """A result with no phase, class, reason or order: what an updater without them reports."""
        self.target = target^
        self.outcome = outcome
        self.phase = Optional[Phase]()
        self.class_ = Optional[Class]()
        self.reason = Optional[Token]()
        self.order_id = Optional[OrderId]()
        self.order_try = Optional[UInt64]()
        self.detail = Optional[String]()
        self.log_tail = List[String]()

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The update result a JSON object (or its array form) says. `target` and `outcome` are required; `phase`, `class`, `reason`,
        `order_id`, `order_try`, `detail` and `log_tail` read as none (or empty) when they are absent or bad.
        """
        var fields = "target outcome phase? class? reason? order_id? order_try? detail? log_tail?"
        var value = struct_object(raw, "struct UpdateResult", fields, strict)
        var target = Version.from_json(required(value, "target", strict), strict)
        var outcome = Outcome.from_json(required(value, "outcome", strict))
        var result = Self(target^, outcome)
        result.phase = _lenient_phase(value, strict)
        result.class_ = _lenient_class(value, strict)
        result.reason = lenient_token(value, "reason", strict)
        result.order_id = _lenient_order_id(value, strict)
        result.order_try = lenient_u64(value, "order_try", strict)
        result.detail = read_detail(member(value, "detail", strict))
        result.log_tail = read_log_tail(member(value, "log_tail", strict))
        return result^

    def to_json(self) -> JsonValue:
        """The result as JSON: `target`, `outcome`, then each of the others that is there."""
        var obj = JsonValue.empty_object()
        put_member(obj, "target", self.target.to_json())
        put_member(obj, "outcome", self.outcome.to_json())
        if self.phase:
            put_member(obj, "phase", self.phase.value().to_json())
        if self.class_:
            put_member(obj, "class", self.class_.value().to_json())
        if self.reason:
            put_member(obj, "reason", self.reason.value().to_json())
        if self.order_id:
            put_member(obj, "order_id", self.order_id.value().to_json())
        if self.order_try:
            put_member(obj, "order_try", JsonValue.from_u64(self.order_try.value()))
        if self.detail:
            put_member(obj, "detail", JsonValue.from_string(self.detail.value().copy()))
        if len(self.log_tail) > 0:
            var lines = JsonValue.empty_array()
            for i in range(len(self.log_tail)):
                put_element(lines, JsonValue.from_string(self.log_tail[i].copy()))
            put_member(obj, "log_tail", lines^)
        return obj^

    def is_try_refusal(self) -> Bool:
        """Whether this is a refusal of `TRY_REFUSALS`: failed, with no phase and no class, for one of their reasons.
        The host ran nothing; the two sides disagree on the try, and the release is not at fault, so the coordinator
        orders again past the host's try and never counts it as the host failing the version.
        """
        if self.outcome != Outcome.FAILED or Bool(self.phase) or Bool(self.class_):
            return False
        if not self.reason:
            return False
        var reasons = TRY_REFUSALS()
        for i in range(len(reasons)):
            if self.reason.value().as_str() == reasons[i]:
                return True
        return False

    def is_halted_refusal(self) -> Bool:
        """Whether this is the refusal a daemon gives every order of a service it holds a halt of (`HALTED_REFUSAL`):
        failed, with no phase and no class. The host ran nothing; the halt it holds, not the version, refused it.
        """
        if self.outcome != Outcome.FAILED or Bool(self.phase) or Bool(self.class_):
            return False
        if not self.reason:
            return False
        return self.reason.value().as_str() == String(HALTED_REFUSAL)

    def __eq__(self, other: Self) -> Bool:
        # Every field but `detail` and `log_tail` (see the type's doc).
        return (
            self.target == other.target
            and self.outcome == other.outcome
            and same_optional(self.phase, other.phase)
            and same_optional(self.class_, other.class_)
            and same_optional(self.reason, other.reason)
            and same_optional(self.order_id, other.order_id)
            and same_optional(self.order_try, other.order_try)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# =============================================================================
# The renew error, the agent.
# =============================================================================


def clip_renew_error(text: String) -> String:
    """`text` cut to at most `MAX_RENEW_ERROR` bytes, at a character boundary."""
    var bytes = text.as_bytes()
    var end = len(bytes)
    if end > MAX_RENEW_ERROR:
        end = MAX_RENEW_ERROR
    # A cut inside a character moves back to the start of that character.
    while end < len(bytes) and (Int(bytes[end]) & _CONTINUATION_MASK) == _CONTINUATION:
        end -= 1
    return String(text[byte=0:end])


def read_renew_error(obj: JsonValue, strict: Bool) raises WireError -> Optional[String]:
    """The `last_renew_error` of the heartbeat object `obj` as it is read: a text cut by `clip_renew_error`, none when
    it is absent, empty or no text.
    """
    var text = lenient_string(obj, "last_renew_error", strict)
    if not text:
        return Optional[String]()
    var clipped = clip_renew_error(text.value())
    if clipped.byte_length() == 0:
        return Optional[String]()
    return Optional[String](clipped^)


struct AgentName(Copyable, Equatable, Movable, Writable):
    """The name of an agent: lowercase letters, digits and `-`, 1 to `MAX_SERVICE_NAME` bytes (the rule of
    `is_service_name`). `parse` and `from_json` are the checked ways to make one.
    """

    var _name: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a name that keeps the rule."""
        self._name = _checked.copy()

    @staticmethod
    def parse(text: String) -> Optional[AgentName]:
        """`text` as an agent name, if it is one."""
        if not is_service_name(text):
            return Optional[AgentName]()
        return Optional[AgentName](AgentName(_checked=text))

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The agent name a JSON string is; a string that breaks the rule is refused with the Rust text."""
        var text = read_string(value)
        var name = Self.parse(text)
        if not name:
            raise WireError("not an agent name: 1 to 64 bytes of a-z, 0-9 and -")
        return name.take()

    def to_json(self) -> JsonValue:
        """The name as a JSON string."""
        return JsonValue.from_string(self._name.copy())

    def as_str(self) -> String:
        """The text."""
        return self._name.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return self._name != other._name

    def __lt__(self, other: Self) -> Bool:
        return self._name < other._name

    def __le__(self, other: Self) -> Bool:
        return self._name <= other._name

    def __gt__(self, other: Self) -> Bool:
        return self._name > other._name

    def __ge__(self, other: Self) -> Bool:
        return self._name >= other._name

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._name)


struct Agent(Copyable, Equatable, Movable):
    """The agent that sent a heartbeat: its name and the version it runs. Both are required, and no other field is
    known."""

    var name: AgentName
    """The agent's name."""
    var version: Version
    """The version of the agent."""

    def __init__(out self, var name: AgentName, var version: Version):
        self.name = name^
        self.version = version^

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The agent a JSON object (or its array form) says; a member other than `name` and `version` is refused."""
        var value = struct_object(raw, "struct Agent", "name version", strict)
        var allowed = List[String]()
        allowed.append("name")
        allowed.append("version")
        deny_unknown(value, allowed)
        var name = AgentName.from_json(required(value, "name", strict))
        var version = Version.from_json(required(value, "version", strict), strict)
        return Self(name^, version^)

    def to_json(self) -> JsonValue:
        """The agent as JSON: `name`, then `version`."""
        var obj = JsonValue.empty_object()
        put_member(obj, "name", self.name.to_json())
        put_member(obj, "version", self.version.to_json())
        return obj^

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.version == other.version

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# =============================================================================
# ServiceBeat.
# =============================================================================


struct ServiceBeat(Copyable, Equatable, Movable):
    """What a host says of one service besides the legacy service: the same facts as the top level."""

    var name: String
    """The service's name."""
    var version: Version
    """The version of it the host runs now."""
    var health: Health
    """Its health now."""
    var last_update: Optional[UpdateResult]
    """The last update of it the host ran, if any."""
    var updating: Optional[Version]
    """The target of the update of it running now."""
    var step: Optional[StepRun]
    """The step the update running now is in, and the try."""
    var commit: Optional[CommitState]
    """Whether the update running now is past the hook's commit point."""
    var step_secs: StepSecs
    """How many seconds each step of the last update took, by step name; at most `MAX_STEP_SECS` steps."""
    var promotion_pending: Bool
    """Serving, but not yet fully its own: the coordinator holds the host's slot."""
    var deferred: Optional[DeferredReport]
    """An update the host declined for a reason about its moment, not the release."""
    var record_try: Optional[UInt64]
    """The try the service's step record holds: the try of the last order the host took for the service. A value that
    is no whole number reads as none."""
    var local_halt: Optional[LocalHalt]
    """A halt the host holds of the service of its own. A value that is no `LocalHalt` reads as none."""
    var health_reason: Optional[String]
    """Why the health is what it is: the observer's reason token. A value that is no text reads as none."""

    def __init__(out self, var name: String, var version: Version, health: Health):
        """A service entry with every other fact none, empty or false."""
        self.name = name^
        self.version = version^
        self.health = health
        self.last_update = Optional[UpdateResult]()
        self.updating = Optional[Version]()
        self.step = Optional[StepRun]()
        self.commit = Optional[CommitState]()
        self.step_secs = StepSecs()
        self.promotion_pending = False
        self.deferred = Optional[DeferredReport]()
        self.record_try = Optional[UInt64]()
        self.local_halt = Optional[LocalHalt]()
        self.health_reason = Optional[String]()

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The service entry a JSON object (or its array form) says. `name`, `version` and `health` are required; the others read as the
        Rust type reads them (a bad `step`, `commit`, `step_secs`, `promotion_pending` or `deferred` is a refusal; a
        bad `record_try`, `local_halt` or `health_reason` is none).
        """
        var value = struct_object(raw, "struct ServiceBeat", SERVICE_BEAT_FIELDS, strict)
        var name = read_string(required(value, "name", strict))
        var version = Version.from_json(required(value, "version", strict), strict)
        var health = Health.from_json(required(value, "health", strict))
        var beat = Self(name^, version^, health)
        var last_update = present(value, "last_update", strict)
        if last_update:
            beat.last_update = Optional[UpdateResult](UpdateResult.from_json(last_update.value(), strict))
        var updating = present(value, "updating", strict)
        if updating:
            beat.updating = Optional[Version](Version.from_json(updating.value(), strict))
        var step = present(value, "step", strict)
        if step:
            beat.step = Optional[StepRun](StepRun.from_json(step.value(), strict))
        var commit = present(value, "commit", strict)
        if commit:
            beat.commit = Optional[CommitState](CommitState.from_json(commit.value()))
        beat.step_secs = StepSecs.from_json(present(value, "step_secs", strict), strict)
        var pending = present(value, "promotion_pending", strict)
        if pending:
            beat.promotion_pending = read_bool(pending.value())
        var deferred = present(value, "deferred", strict)
        if deferred:
            beat.deferred = Optional[DeferredReport](DeferredReport.from_json(deferred.value(), strict))
        beat.record_try = lenient_u64(value, "record_try", strict)
        beat.local_halt = lenient_local_halt(value, "local_halt", strict)
        beat.health_reason = lenient_string(value, "health_reason", strict)
        return beat^

    def to_json(self) -> JsonValue:
        """The entry as JSON, in the order of the Rust struct's fields: `last_update` and `updating` always (`null`
        when none), each of the others when it is there.
        """
        var obj = JsonValue.empty_object()
        put_member(obj, "name", JsonValue.from_string(self.name.copy()))
        put_member(obj, "version", self.version.to_json())
        put_member(obj, "health", self.health.to_json())
        put_member(obj, "last_update", _last_update_json(self.last_update))
        put_member(obj, "updating", _updating_json(self.updating))
        if self.step:
            put_member(obj, "step", self.step.value().to_json())
        if self.commit:
            put_member(obj, "commit", self.commit.value().to_json())
        if not self.step_secs.is_empty():
            put_member(obj, "step_secs", self.step_secs.to_json())
        if self.promotion_pending:
            put_member(obj, "promotion_pending", JsonValue.from_bool(True))
        if self.deferred:
            put_member(obj, "deferred", self.deferred.value().to_json())
        if self.record_try:
            put_member(obj, "record_try", JsonValue.from_u64(self.record_try.value()))
        if self.local_halt:
            put_member(obj, "local_halt", self.local_halt.value().to_json())
        if self.health_reason:
            put_member(obj, "health_reason", JsonValue.from_string(self.health_reason.value().copy()))
        return obj^

    def as_heartbeat(self, platform: Platform) -> Heartbeat:
        """This service's state as a heartbeat of a host on `platform`."""
        var beat = Heartbeat(platform, self.version.copy(), self.health)
        beat.last_update = self.last_update.copy()
        beat.updating = self.updating.copy()
        beat.step = self.step.copy()
        beat.commit = self.commit.copy()
        beat.step_secs = self.step_secs.copy()
        beat.promotion_pending = self.promotion_pending
        beat.deferred = self.deferred.copy()
        beat.record_try = self.record_try.copy()
        beat.local_halt = self.local_halt.copy()
        return beat^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.version == other.version
            and self.health == other.health
            and same_optional(self.last_update, other.last_update)
            and same_optional(self.updating, other.updating)
            and same_optional(self.step, other.step)
            and same_optional(self.commit, other.commit)
            and self.step_secs == other.step_secs
            and self.promotion_pending == other.promotion_pending
            and same_optional(self.deferred, other.deferred)
            and same_optional(self.record_try, other.record_try)
            and same_optional(self.local_halt, other.local_halt)
            and same_optional(self.health_reason, other.health_reason)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _last_update_json(last_update: Optional[UpdateResult]) -> JsonValue:
    """`last_update` as it is written: the result, or `null` (the field is never skipped)."""
    if last_update:
        return last_update.value().to_json()
    return JsonValue.null()


def _updating_json(updating: Optional[Version]) -> JsonValue:
    """`updating` as it is written: the version, or `null` (the field is never skipped)."""
    if updating:
        return updating.value().to_json()
    return JsonValue.null()


# =============================================================================
# The services list.
# =============================================================================


def check_services(beats: List[ServiceBeat]) raises WireError:
    """The rules of a heartbeat's `services` list: at most `MAX_SERVICES` entries, each named as a service, none
    twice (`services_text` of the Rust crate).
    """
    if len(beats) > MAX_SERVICES:
        raise WireError("too many services")
    for i in range(len(beats)):
        if not is_service_name(beats[i].name):
            raise WireError("not a service name")
        for j in range(i):
            if beats[j].name == beats[i].name:
                raise WireError("a service is listed twice")


def read_services(value: Optional[JsonValue], strict: Bool) raises WireError -> Optional[List[ServiceBeat]]:
    """A heartbeat's `services` as `services_text` reads it: none when it is absent or `null`, else a list of
    entries (each read with `strict`) that keeps `check_services`.
    """
    if not value:
        return Optional[List[ServiceBeat]]()
    var list = value.value().copy()
    if list.is_null():
        return Optional[List[ServiceBeat]]()
    if not list.is_array():
        raise invalid_type(list, "a sequence")
    var beats = List[ServiceBeat]()
    for i in range(len(list.children)):
        beats.append(ServiceBeat.from_json(list.children[i], strict))
    check_services(beats)
    return Optional[List[ServiceBeat]](beats^)


# =============================================================================
# Heartbeat.
# =============================================================================


struct Heartbeat(Copyable, Equatable, Movable):
    """One heartbeat."""

    var platform: Platform
    """The platform the host's release is built for."""
    var version: Version
    """The version the host runs now."""
    var health: Health
    """Its health now."""
    var last_update: Optional[UpdateResult]
    """The last update it ran, if it has run one since it started."""
    var updating: Optional[Version]
    """The target of the update running now: set from the start of the A/B to its end."""
    var services: Optional[List[ServiceBeat]]
    """What the host runs besides the legacy service, one entry per service; absent from an updater that does not know
    services. A bad list is not read as a `Heartbeat`; `read_heartbeat` drops it and keeps the rest."""
    var agent_features: List[String]
    """What this updater can use of the coordinator's side, by feature name: at most `MAX_FEATURES`, none twice."""
    var step: Optional[StepRun]
    """The step the update running now is in, and the try."""
    var commit: Optional[CommitState]
    """Whether the update running now is past the hook's commit point."""
    var step_secs: StepSecs
    """How many seconds each step of the last update took, by step name; at most `MAX_STEP_SECS` steps."""
    var promotion_pending: Bool
    """Serving, but not yet fully its own: the coordinator holds the host's slot."""
    var deferred: Optional[DeferredReport]
    """An update the host declined for a reason about its moment, not the release."""
    var agent: Optional[Agent]
    """The agent that sent the heartbeat; absent, it is counted as `LEGACY_AGENT_NAME`."""
    var sent_unix: Optional[UInt64]
    """The host's clock when it made the heartbeat, in seconds since the epoch."""
    var cert_not_after_unix: Optional[UInt64]
    """The last second the host's current certificate is valid. A value that is no whole number reads as none."""
    var last_renew_error: Optional[String]
    """Why the host's last step of enrollment or renewal failed, cut to `MAX_RENEW_ERROR` bytes; empty reads as none."""
    var record_try: Optional[UInt64]
    """The try the service's step record holds, for the service this heartbeat is about."""
    var local_halt: Optional[LocalHalt]
    """A halt the host holds of the service of its own. A value that is no `LocalHalt` reads as none."""
    var maintenance: Optional[String]
    """The host's maintenance report as padded base64 text, kept as it is. A value that is no text reads as none."""

    def __init__(out self, platform: Platform, var version: Version, health: Health):
        """A heartbeat with every other field none, empty or false."""
        self.platform = platform
        self.version = version^
        self.health = health
        self.last_update = Optional[UpdateResult]()
        self.updating = Optional[Version]()
        self.services = Optional[List[ServiceBeat]]()
        self.agent_features = List[String]()
        self.step = Optional[StepRun]()
        self.commit = Optional[CommitState]()
        self.step_secs = StepSecs()
        self.promotion_pending = False
        self.deferred = Optional[DeferredReport]()
        self.agent = Optional[Agent]()
        self.sent_unix = Optional[UInt64]()
        self.cert_not_after_unix = Optional[UInt64]()
        self.last_renew_error = Optional[String]()
        self.record_try = Optional[UInt64]()
        self.local_halt = Optional[LocalHalt]()
        self.maintenance = Optional[String]()

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The heartbeat a JSON object (or its array form) says, read as the Rust type reads it: a field named twice is refused when
        `strict`, `platform`, `version` and `health` are required, a bad `services` list (too many, a bad name, a name
        twice) or a bad `agent_features`, `step`, `commit`, `step_secs`, `promotion_pending`, `deferred` or `agent` is
        a refusal, and a bad `sent_unix`, `cert_not_after_unix`, `last_renew_error`, `record_try`, `local_halt` or
        `maintenance` is none.
        """
        var value = struct_object(raw, "struct Heartbeat", HEARTBEAT_FIELDS, strict)
        var platform = read_platform(required(value, "platform", strict))
        var version = Version.from_json(required(value, "version", strict), strict)
        var health = Health.from_json(required(value, "health", strict))
        var beat = Self(platform, version^, health)
        var last_update = present(value, "last_update", strict)
        if last_update:
            beat.last_update = Optional[UpdateResult](UpdateResult.from_json(last_update.value(), strict))
        var updating = present(value, "updating", strict)
        if updating:
            beat.updating = Optional[Version](Version.from_json(updating.value(), strict))
        beat.services = read_services(present(value, "services", strict), strict)
        beat.agent_features = read_features(present(value, "agent_features", strict), strict)
        var step = present(value, "step", strict)
        if step:
            beat.step = Optional[StepRun](StepRun.from_json(step.value(), strict))
        var commit = present(value, "commit", strict)
        if commit:
            beat.commit = Optional[CommitState](CommitState.from_json(commit.value()))
        beat.step_secs = StepSecs.from_json(present(value, "step_secs", strict), strict)
        var pending = present(value, "promotion_pending", strict)
        if pending:
            beat.promotion_pending = read_bool(pending.value())
        var deferred = present(value, "deferred", strict)
        if deferred:
            beat.deferred = Optional[DeferredReport](DeferredReport.from_json(deferred.value(), strict))
        var agent = present(value, "agent", strict)
        if agent:
            beat.agent = Optional[Agent](Agent.from_json(agent.value(), strict))
        beat.sent_unix = lenient_u64(value, "sent_unix", strict)
        beat.cert_not_after_unix = lenient_u64(value, "cert_not_after_unix", strict)
        beat.last_renew_error = read_renew_error(value, strict)
        beat.record_try = lenient_u64(value, "record_try", strict)
        beat.local_halt = lenient_local_halt(value, "local_halt", strict)
        beat.maintenance = lenient_string(value, "maintenance", strict)
        return beat^

    @staticmethod
    def parse_json(text: String) raises WireError -> Self:
        """The heartbeat the JSON text `text` says (`from_json`, strict); text that is no JSON is refused with
        komira's message."""
        var value: JsonValue
        try:
            value = parse_json_value(text)
        except e:
            raise WireError(String(e))
        return Self.from_json(value)

    def to_json(self) -> JsonValue:
        """The heartbeat as JSON, in the order of the Rust struct's fields: `last_update` and `updating` always
        (`null` when none), each of the others when it is there (a list or a map when it is not empty, the flag when
        it is true).
        """
        var obj = JsonValue.empty_object()
        put_member(obj, "platform", JsonValue.from_string(String(self.platform.as_str())))
        put_member(obj, "version", self.version.to_json())
        put_member(obj, "health", self.health.to_json())
        put_member(obj, "last_update", _last_update_json(self.last_update))
        put_member(obj, "updating", _updating_json(self.updating))
        if self.services:
            var list = JsonValue.empty_array()
            ref beats = self.services.value()
            for i in range(len(beats)):
                put_element(list, beats[i].to_json())
            put_member(obj, "services", list^)
        if len(self.agent_features) > 0:
            var names = JsonValue.empty_array()
            for i in range(len(self.agent_features)):
                put_element(names, JsonValue.from_string(self.agent_features[i].copy()))
            put_member(obj, "agent_features", names^)
        if self.step:
            put_member(obj, "step", self.step.value().to_json())
        if self.commit:
            put_member(obj, "commit", self.commit.value().to_json())
        if not self.step_secs.is_empty():
            put_member(obj, "step_secs", self.step_secs.to_json())
        if self.promotion_pending:
            put_member(obj, "promotion_pending", JsonValue.from_bool(True))
        if self.deferred:
            put_member(obj, "deferred", self.deferred.value().to_json())
        if self.agent:
            put_member(obj, "agent", self.agent.value().to_json())
        if self.sent_unix:
            put_member(obj, "sent_unix", JsonValue.from_u64(self.sent_unix.value()))
        if self.cert_not_after_unix:
            put_member(obj, "cert_not_after_unix", JsonValue.from_u64(self.cert_not_after_unix.value()))
        if self.last_renew_error:
            put_member(obj, "last_renew_error", JsonValue.from_string(self.last_renew_error.value().copy()))
        if self.record_try:
            put_member(obj, "record_try", JsonValue.from_u64(self.record_try.value()))
        if self.local_halt:
            put_member(obj, "local_halt", self.local_halt.value().to_json())
        if self.maintenance:
            put_member(obj, "maintenance", JsonValue.from_string(self.maintenance.value().copy()))
        return obj^

    def write(self) -> String:
        """The heartbeat as the compact JSON text serde writes."""
        return self.to_json().serialize()

    def agent_name(self) -> String:
        """The name of the agent that sent this heartbeat: the `agent`'s, or `LEGACY_AGENT_NAME` when the heartbeat
        names none.
        """
        if self.agent:
            return self.agent.value().name.as_str()
        return String(LEGACY_AGENT_NAME)

    def agent_version(self) -> Optional[Version]:
        """The version of the agent, if the heartbeat names one."""
        if self.agent:
            return Optional[Version](self.agent.value().version.copy())
        return Optional[Version]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.platform == other.platform
            and self.version == other.version
            and self.health == other.health
            and same_optional(self.last_update, other.last_update)
            and same_optional(self.updating, other.updating)
            and _same_services(self.services, other.services)
            and self.agent_features == other.agent_features
            and same_optional(self.step, other.step)
            and same_optional(self.commit, other.commit)
            and self.step_secs == other.step_secs
            and self.promotion_pending == other.promotion_pending
            and same_optional(self.deferred, other.deferred)
            and same_optional(self.agent, other.agent)
            and same_optional(self.sent_unix, other.sent_unix)
            and same_optional(self.cert_not_after_unix, other.cert_not_after_unix)
            and same_optional(self.last_renew_error, other.last_renew_error)
            and same_optional(self.record_try, other.record_try)
            and same_optional(self.local_halt, other.local_halt)
            and same_optional(self.maintenance, other.maintenance)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _same_services(a: Optional[List[ServiceBeat]], b: Optional[List[ServiceBeat]]) -> Bool:
    """Whether `a` and `b` are both none or both lists of equal entries, in order."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    ref x = a.value()
    ref y = b.value()
    if len(x) != len(y):
        return False
    for i in range(len(x)):
        if x[i] != y[i]:
            return False
    return True
