# =============================================================================
# order.mojo -- the coordinator's reply, the order it may carry, and the verdict.
# =============================================================================
#
# The port of crates/hostkeeper-link/src/order.rs (design 4.1 and 5.2). An `Order`
# is a verb and typed arguments only: an order id, a try, and a `Target` of a
# service name, a version, a package digest, optionally an index digest and
# optionally the `Entry` the coordinator picked, each a word with a grammar. No
# field of it, at any depth, is a free string, so an order cannot carry a command,
# a path or a URL. The verbs are those of the protobuf `Order` the loop runs:
# `update`, `force_rollback`, the forced update, `install`, `uninstall`, `abort`
# and `clear_record`.
#
# Not ported: `MaintainOrder` and the `maintain`, `operator_keys`, `ssh` and
# `prerequisites` fields of `Reply` (the first Mojo daemon announces none of those
# features, step H18, design section 4).
#
# Deviations from the Rust: an enum with data is a struct with a `kind` and the
# fields of every kind (`Verb`, `Outcome`), with a static constructor per variant;
# `OrderResult.to_json` is the compact text of `serde_json::Value::to_string`, its
# keys in byte order, where Rust returns the `Value`; `Verb.target()` and `Order.target()`
# return a copy.
# =============================================================================

from hostkeeper_config import ServiceName, Version
from hostkeeper_hook import Class, Phase
from hostkeeper_proto.release import Target as ReleaseTarget
from hostkeeper_wire.wire import same_optional
from proto_codec import encode_proto

from hostkeeper_link._json_out import JsonObject, strings_array
from hostkeeper_link.host_facts import PushedFacts
from hostkeeper_link.names import OrderId, PackageDigest, Reason
from hostkeeper_link.repositories import PushedSet
from hostkeeper_link.words import Feature, Features


struct OrderRef(Copyable, Equatable, Movable):
    """The coordinator's identity for one try of an order: what a verdict names, and what an acknowledgement echoes."""

    var id: OrderId
    var order_try: UInt64
    """The coordinator's number for this try of the order, from 1."""

    def __init__(out self, var id: OrderId, order_try: UInt64):
        self.id = id^
        self.order_try = order_try

    def __eq__(self, other: Self) -> Bool:
        return self.id == other.id and self.order_try == other.order_try

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Acknowledged(Copyable, Equatable, Movable):
    """A verdict the coordinator has stored: the service it is about and the order try. Order ids are per service on the
    coordinator, so the service is part of the identity."""

    var service: ServiceName
    var order: OrderRef

    def __init__(out self, var service: ServiceName, var order: OrderRef):
        self.service = service^
        self.order = order^

    def __eq__(self, other: Self) -> Bool:
        return self.service == other.service and self.order == other.order

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _encoded(target: ReleaseTarget) -> List[UInt8]:
    """The bytes `target` encodes to; none when it cannot be encoded."""
    try:
        return encode_proto(target)
    except:
        return List[UInt8]()


struct Entry(Copyable, Equatable, Movable):
    """The entry of a release's targets that an order carries: the protobuf `Target` of `hostkeeper.release.v1`, unchanged. Two
    entries are equal when their encoded bytes are, so a resent order compares equal to the one it repeats and an entry that
    differs in any field is another order."""

    var _target: ReleaseTarget

    def __init__(out self, var target: ReleaseTarget):
        """The entry as the protobuf decoded it."""
        self._target = target^

    def as_target(self) -> ReleaseTarget:
        """The protobuf entry, as a copy."""
        return self._target.copy()

    def __eq__(self, other: Self) -> Bool:
        return _encoded(self._target) == _encoded(other._target)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Target(Copyable, Equatable, Movable):
    """What an order acts on."""

    var service: ServiceName
    var version: Version
    """The version the service is to run."""
    var digest: PackageDigest
    """The digest its package must have; nothing runs from a package that does not match it."""
    var index_digest: Optional[PackageDigest]
    """The SHA-256 of the release index its package was listed in: the daemon refuses an index that hashes to another. None
    from a coordinator that does not send one (and on the JSON route): the index is not checked."""
    var entry: Optional[Entry]
    """The entry of the version's targets the coordinator picked for this host (gRPC route only; `target-v1`): none from a
    coordinator that picks none, and always none on the JSON route. The link carries whatever entry the protobuf decoded; the
    daemon judges it."""

    def __init__(
        out self,
        var service: ServiceName,
        var version: Version,
        var digest: PackageDigest,
        var index_digest: Optional[PackageDigest] = None,
        var entry: Optional[Entry] = None,
    ):
        self.service = service^
        self.version = version^
        self.digest = digest^
        self.index_digest = index_digest^
        self.entry = entry^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.service == other.service
            and self.version == other.version
            and self.digest == other.digest
            and same_optional(self.index_digest.copy(), other.index_digest.copy())
            and same_optional(self.entry.copy(), other.entry.copy())
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Verb(Copyable, Equatable, Movable):
    """The verbs the loop runs: the first four act on a `Target`, the last three on a service alone."""

    comptime UPDATE: Int = 0
    """Fetch, verify and unpack the package, read its manifest and run its hook's steps."""
    comptime FORCE_ROLLBACK: Int = 1
    """The update to a version below the one the service runs, which an `update` is refused (`below_running`): the same steps,
    hook and verdict as an update. Taken over the gRPC route from a coordinator that advertised `force-rollback-v1`."""
    comptime FORCE: Int = 2
    """The hookless update (`forced` in a JSON reply), run only while the coordinator's last reply advertised `forced-v1`."""
    comptime INSTALL: Int = 3
    """Add a service the host does not run, by the update path with no previous version."""
    comptime UNINSTALL: Int = 4
    """Stop the service's units, run its `uninstall` hook and remove its package and placed paths. Its verdict names the
    version the service ran."""
    comptime ABORT: Int = 5
    """Stop the service's running step and end its order in the halt phase. It is not an order of its own for the verdicts:
    the order it stops reports how it ended."""
    comptime CLEAR_RECORD: Int = 6
    """Set aside the service's step record when it does not read. It runs no update: its verdict names the version the
    service runs, and it neither waits for nor ends a deferral."""

    var kind: Int
    """Which verb: `UPDATE`, `FORCE_ROLLBACK`, `FORCE`, `INSTALL`, `UNINSTALL`, `ABORT` or `CLEAR_RECORD`."""
    var _target: Optional[Target]
    var _service: Optional[ServiceName]

    def __init__(out self, kind: Int, var target: Optional[Target], var service: Optional[ServiceName]):
        self.kind = kind
        self._target = target^
        self._service = service^

    @staticmethod
    def update(var target: Target) -> Self:
        """An `update` of `target`."""
        return Self(Self.UPDATE, Optional[Target](target^), None)

    @staticmethod
    def force_rollback(var target: Target) -> Self:
        """A `force_rollback` to `target`."""
        return Self(Self.FORCE_ROLLBACK, Optional[Target](target^), None)

    @staticmethod
    def force(var target: Target) -> Self:
        """The hookless update to `target`."""
        return Self(Self.FORCE, Optional[Target](target^), None)

    @staticmethod
    def install(var target: Target) -> Self:
        """An `install` of `target`."""
        return Self(Self.INSTALL, Optional[Target](target^), None)

    @staticmethod
    def uninstall(var service: ServiceName) -> Self:
        """An `uninstall` of `service`."""
        return Self(Self.UNINSTALL, None, Optional[ServiceName](service^))

    @staticmethod
    def abort(var service: ServiceName) -> Self:
        """An `abort` of what runs for `service`."""
        return Self(Self.ABORT, None, Optional[ServiceName](service^))

    @staticmethod
    def clear_record(var service: ServiceName) -> Self:
        """A `clear_record` of `service`."""
        return Self(Self.CLEAR_RECORD, None, Optional[ServiceName](service^))

    def target(self) -> Optional[Target]:
        """The target of an `update`, `force_rollback`, `force` or `install`; none for the others."""
        return self._target.copy()

    def service(self) -> ServiceName:
        """The service the verb is about."""
        if self._target:
            return self._target.value().service.copy()
        return self._service.value().copy()

    def word(self) -> StaticString:
        """The verb's name, as the logs say it."""
        if self.kind == Self.UPDATE:
            return "update"
        if self.kind == Self.FORCE_ROLLBACK:
            return "force_rollback"
        if self.kind == Self.FORCE:
            return "force"
        if self.kind == Self.INSTALL:
            return "install"
        if self.kind == Self.UNINSTALL:
            return "uninstall"
        if self.kind == Self.ABORT:
            return "abort"
        return "clear_record"

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and same_optional(self._target.copy(), other._target.copy())
            and same_optional(self._service.copy(), other._service.copy())
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Order(Copyable, Equatable, Movable):
    """One order of the coordinator."""

    var id: OrderId
    var order_try: UInt64
    """The coordinator's number for this try, from 1: a resend keeps it, a new try raises it."""
    var verb: Verb

    def __init__(out self, var id: OrderId, order_try: UInt64, var verb: Verb):
        self.id = id^
        self.order_try = order_try
        self.verb = verb^

    def service(self) -> ServiceName:
        """The service the order is about."""
        return self.verb.service()

    def target(self) -> Optional[Target]:
        """The version and package the order runs; none for an `uninstall`, an `abort` and a `clear_record`, which name only
        the service."""
        return self.verb.target()

    def reference(self) -> OrderRef:
        """Its order id and try."""
        return OrderRef(self.id.copy(), self.order_try)

    def is_forced(self) -> Bool:
        """Whether it is the hookless update."""
        return self.verb.kind == Verb.FORCE

    def __eq__(self, other: Self) -> Bool:
        return self.id == other.id and self.order_try == other.order_try and self.verb == other.verb

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Outcome(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How an order ended."""

    comptime SUCCEEDED: Int = 0
    """The host runs the target and confirmed it healthy."""
    comptime FAILED: Int = 1
    """It did not; where the service is now is in its version."""
    comptime DEFERRED: Int = 2
    """The host declined for a reason about its moment, not about the release; nothing was switched. The same target is not
    run again for `retry_after_secs`."""

    var kind: Int
    """Which outcome: `SUCCEEDED`, `FAILED` or `DEFERRED`."""
    var retry_after: UInt64
    """The retry time of a deferral, in seconds; 0 for the other outcomes."""

    def __init__(out self, kind: Int, retry_after: UInt64 = 0):
        self.kind = kind
        self.retry_after = retry_after

    @staticmethod
    def succeeded() -> Self:
        return Self(Self.SUCCEEDED)

    @staticmethod
    def failed() -> Self:
        return Self(Self.FAILED)

    @staticmethod
    def deferred(retry_after_secs: UInt64) -> Self:
        """A deferral: the same target is not run again for `retry_after_secs`."""
        return Self(Self.DEFERRED, retry_after_secs)

    def as_str(self) -> StaticString:
        """Its word in a heartbeat."""
        if self.kind == Self.SUCCEEDED:
            return "succeeded"
        if self.kind == Self.FAILED:
            return "failed"
        return "deferred"

    def retry_after_secs(self) -> Optional[UInt64]:
        """The retry time of a deferral, in seconds; none for the other outcomes."""
        if self.kind == Self.DEFERRED:
            return Optional[UInt64](self.retry_after)
        return None

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.retry_after == other.retry_after

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct OrderResult(Copyable, Equatable, Movable):
    """The verdict of an order: the shape of a heartbeat's `last_update` (`UpdateResult` of `hostkeeper.agent.v1`), what the
    executor answers and the step record keeps."""

    var order: OrderRef
    """The order and try this is the verdict of."""
    var target: Version
    """The version the order named."""
    var outcome: Outcome
    var phase: Optional[Phase]
    """Where a failure happened; none when not reported."""
    var class_: Optional[Class]
    """Whom a failure is blamed on; none when not reported."""
    var reason: Optional[Reason]
    """The check or cause, as a token; none when not reported."""
    var forced: Bool
    """The verdict of a forced update."""
    var detail: Optional[String]
    """What the hook or the daemon said of the outcome."""
    var log_tail: List[String]
    """The end of the standard error of the hook's step that decided the outcome, line by line (the step record's
    `stderr_tail`): at most 20 lines of at most 200 bytes. Empty when it wrote none, and for a verdict that succeeded."""

    def __init__(out self, var order: OrderRef, var target: Version, outcome: Outcome):
        """A verdict of `order` with `outcome`, naming `target`, and nothing else reported."""
        self.order = order^
        self.target = target^
        self.outcome = outcome
        self.phase = None
        self.class_ = None
        self.reason = None
        self.forced = False
        self.detail = None
        self.log_tail = List[String]()

    @staticmethod
    def busy(order: Order, var target: Version) -> OrderResult:
        """The answer to an order that arrived while another one ran: it is not started, and it fails with the reason `busy`,
        the answer the executor gives for the same case. `target` is the version the verdict names: the order's own, or the
        one an `uninstall` would remove."""
        var result = OrderResult(order.reference(), target^, Outcome.failed())
        result.reason = Optional[Reason](Reason.busy())
        result.forced = order.is_forced()
        return result^

    def shaped(self, features: Features) -> OrderResult:
        """This verdict as a coordinator that advertised `features` reads it. Without `deferred-v1` a deferral is a failure
        before the commit point; without `halt-v1` a halt is a plain failure, with no phase. These are the shapes kbf's
        coordinator reads."""
        var shaped = self.copy()
        if shaped.outcome.kind == Outcome.DEFERRED and not features.has(Feature.DEFERRED_V1):
            shaped.outcome = Outcome.failed()
            shaped.phase = Optional[Phase](Phase.BEFORE_COMMIT)
        if shaped.phase and shaped.phase.value() == Phase.HALT and not features.has(Feature.HALT_V1):
            shaped.phase = None
        return shaped^

    def to_json(self) -> String:
        """The verdict as compact JSON, with the wire's names; what the heartbeat's size is measured on. `log_tail` is
        written only when it holds a line."""
        var json = JsonObject()
        json.put_string("order_id", self.order.id.as_str())
        json.put_u64("order_try", self.order.order_try)
        json.put_string("target", self.target.as_str())
        json.put_string("outcome", String(self.outcome.as_str()))
        json.put_opt_u64("retry_after_secs", self.outcome.retry_after_secs())
        if self.phase:
            json.put_string("phase", String(self.phase.value()))
        else:
            json.put("phase", "null")
        if self.class_:
            json.put_string("class", String(self.class_.value().as_str()))
        else:
            json.put("class", "null")
        if self.reason:
            json.put_string("reason", self.reason.value().as_str())
        else:
            json.put("reason", "null")
        json.put_bool("forced", self.forced)
        json.put_opt_string("detail", self.detail.copy())
        if len(self.log_tail) > 0:
            json.put("log_tail", strings_array(self.log_tail))
        return json.text()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.order == other.order
            and self.target == other.target
            and self.outcome == other.outcome
            and same_optional(self.phase.copy(), other.phase.copy())
            and same_optional(self.class_.copy(), other.class_.copy())
            and same_optional(self.reason.copy(), other.reason.copy())
            and self.forced == other.forced
            and same_optional(self.detail.copy(), other.detail.copy())
            and self.log_tail == other.log_tail
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct DeferredReport(Copyable, Equatable, Movable):
    """A deferral as the heartbeat reports it, while its retry time is ahead: the target the host did not take, why, and how
    many seconds are left."""

    var target: Version
    var reason: Reason
    var retry_after_secs: UInt64

    def __init__(out self, var target: Version, var reason: Reason, retry_after_secs: UInt64):
        self.target = target^
        self.reason = reason^
        self.retry_after_secs = retry_after_secs

    def to_json(self) -> String:
        """The report as compact JSON, with the wire's names."""
        var json = JsonObject()
        json.put_string("target", self.target.as_str())
        json.put_string("reason", self.reason.as_str())
        json.put_u64("retry_after_secs", self.retry_after_secs)
        return json.text()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.target == other.target
            and self.reason == other.reason
            and self.retry_after_secs == other.retry_after_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Reply(Copyable, Equatable, Movable):
    """The coordinator's answer to a heartbeat."""

    var order: Optional[Order]
    """What to do now; none: nothing."""
    var features: List[Feature]
    """The features of those announced that the coordinator supports. A name the daemon does not know is dropped by the
    link."""
    var halt_generations: List[Tuple[ServiceName, UInt64]]
    """How many times an operator has cleared a halt of each service."""
    var acknowledged: List[Acknowledged]
    """The verdicts the coordinator has stored, by service, order id and try: these are not sent again. An acknowledgement
    drops only the verdict of the service it names (and, from a coordinator that advertises `verdict-acks-v1`, the older ones
    of that service)."""
    var repositories: Optional[PushedSet]
    """The repositories the host's services need, whole, over gRPC only; none: keep what the host has. The loop gives it to
    the daemon's repository sink only while the coordinator advertises `repositories-v1`."""
    var facts: Optional[PushedFacts]
    """The host's facts, whole, over gRPC only; none: the facts file holds the ones the coordinator wants. The loop gives
    them to the daemon's facts sink only while the coordinator advertises `facts-v1`, before the order of the same reply."""
    var health_written: List[String]
    """The `event_id`s of the host health records the coordinator wrote, over gRPC only; empty from a coordinator that wrote
    none or does not advertise `host-health-v1`."""

    def __init__(out self):
        self.order = None
        self.features = List[Feature]()
        self.halt_generations = List[Tuple[ServiceName, UInt64]]()
        self.acknowledged = List[Acknowledged]()
        self.repositories = None
        self.facts = None
        self.health_written = List[String]()

    def __eq__(self, other: Self) -> Bool:
        if not same_optional(self.order.copy(), other.order.copy()):
            return False
        if self.features != other.features or self.acknowledged != other.acknowledged:
            return False
        if self.health_written != other.health_written:
            return False
        if len(self.halt_generations) != len(other.halt_generations):
            return False
        for i in range(len(self.halt_generations)):
            if self.halt_generations[i][0] != other.halt_generations[i][0]:
                return False
            if self.halt_generations[i][1] != other.halt_generations[i][1]:
                return False
        return (
            same_optional(self.repositories.copy(), other.repositories.copy())
            and same_optional(self.facts.copy(), other.facts.copy())
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def answered(result: OrderResult) -> String:
    """An answer as the log says it: the outcome, then the reason and the detail when it has them."""
    var text = String(result.outcome.as_str())
    if result.reason:
        text += ": "
        text += result.reason.value().as_str()
    if result.detail:
        text += " ("
        text += result.detail.value()
        text += ")"
    return text^
