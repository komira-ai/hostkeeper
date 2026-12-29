# =============================================================================
# reply.mojo -- how the daemon answered an order, the refusal of an abort or a clear, and what the daemon holds about its
# services (what `Daemon.status` reports).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/executor.rs, lines 436-630: `Reply`, `Refused`, `LastUninstall`, `RecordState`,
# `ForcedResult`, `ServiceStatus`, `DaemonStatus` and `StatusError`.
#
# Deviations from the Rust:
# - A Rust enum with data is a struct with a `kind` and the fields its kinds use (`Reply`, `RecordState`); the fields a kind does
#   not use hold their defaults. `Reply` writes Rust's `Debug` text, which the harness's `Missed` texts and the tests compare.
# - `Refused` is also the error type of `raises Refused`; `Reply.of_refused` is Rust's `From<Refused> for Reply`.
# - `RecordState.read()` is Rust's private `RecordState::of` applied to `store.load()`: the daemon's status and the verbs build it
#   from the store, not from a loaded value, so the one caller does not repeat the three arms.
# - The boxes of `Unfinished(Box<Record>)` and `Finished(Box<Record>)` are the `Optional[Record]` the kind uses.
# - The module imports `checks` (for `finished_of`) and `installed` (for `Lifecycle`), which sit above it in the package's order.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_hook import Verdict
from hostkeeper_observe.observe import Observation
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.force import ForceVerdict
from hostkeeper_steps.record import Finished, Loaded, Record, State
from hostkeeper_steps.record_store import RecordError, RecordStore

from hostkeeper_daemon.checks import finished_of
from hostkeeper_daemon.installed import Lifecycle
from hostkeeper_daemon.refusal import Refusal


struct Refused(Copyable, Equatable, Movable, Writable):
    """A refusal of `abort`, `clear_halt` or `clear_record`: its token, and a text for the log. Nothing was written."""

    var refusal: Refusal
    """The token."""
    var detail: String
    """The text for the log."""

    def __init__(out self, refusal: Refusal, detail: String):
        self.refusal = refusal
        self.detail = detail.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.refusal == other.refusal and self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write("Refused { refusal: ", self.refusal, ", detail: ", debug_str(self.detail), " }")


struct Reply(Copyable, Equatable, Movable, Writable):
    """How the daemon answered an order."""

    comptime FINISHED: Int = 0
    """The order ran to a verdict, now (`resent` false) or before, and its step record answers for it (`resent` true)."""
    comptime RUNNING: Int = 1
    """The same order is running now: a resend while it runs. Nothing more was started."""
    comptime REFUSED: Int = 2
    """The order was refused: nothing ran and nothing was written."""
    comptime INTERRUPTED: Int = 3
    """The runner stopped without a verdict; the step record says where, and a resend of the order resumes it."""
    var kind: Int
    """Which answer: `FINISHED`, `RUNNING`, `REFUSED` or `INTERRUPTED`."""
    var verdict: Verdict
    """`FINISHED`: the verdict."""
    var reason: Optional[String]
    """`FINISHED`: the reason that goes with it."""
    var resent: Bool
    """`FINISHED`: the answer is the step record's, for an order sent before."""
    var cause: Refusal
    """`REFUSED`, `INTERRUPTED`: the token."""
    var detail: String
    """`REFUSED`, `INTERRUPTED`: the text for the log."""

    def __init__(
        out self,
        kind: Int,
        var verdict: Verdict,
        var reason: Optional[String],
        resent: Bool,
        cause: Refusal,
        var detail: String,
    ):
        self.kind = kind
        self.verdict = verdict^
        self.reason = reason^
        self.resent = resent
        self.cause = cause
        self.detail = detail^

    @staticmethod
    def finished(var verdict: Verdict, var reason: Optional[String], resent: Bool = False) -> Self:
        """The order ran to `verdict`."""
        return Self(Self.FINISHED, verdict^, reason^, resent, Refusal.INVALID_ORDER, String())

    @staticmethod
    def running() -> Self:
        """The order is running now."""
        return Self(Self.RUNNING, Verdict.succeeded(False), Optional[String](), False, Refusal.INVALID_ORDER, String())

    @staticmethod
    def refused(refusal: Refusal, detail: String) -> Self:
        """A refusal."""
        return Self(Self.REFUSED, Verdict.succeeded(False), Optional[String](), False, refusal, detail.copy())

    @staticmethod
    def interrupted(refusal: Refusal, detail: String) -> Self:
        """The runner stopped without a verdict."""
        return Self(Self.INTERRUPTED, Verdict.succeeded(False), Optional[String](), False, refusal, detail.copy())

    @staticmethod
    def of_refused(refused: Refused) -> Self:
        """The answer of a refusal of `abort`, `clear_halt` or `clear_record` (Rust's `From<Refused>`)."""
        return Self.refused(refused.refusal, refused.detail)

    def refusal(self) -> Optional[Refusal]:
        """The refusal of a `REFUSED` or `INTERRUPTED` answer."""
        if self.kind == Self.REFUSED or self.kind == Self.INTERRUPTED:
            return Optional[Refusal](self.cause)
        return Optional[Refusal]()

    def resent_copy(self) -> Self:
        """This answer as a resend gets it: a `FINISHED` one with `resent` set, any other unchanged."""
        var copy = self.copy()
        if copy.kind == Self.FINISHED:
            copy.resent = True
        return copy^

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.FINISHED:
            if self.verdict != other.verdict or self.resent != other.resent:
                return False
            if Bool(self.reason) != Bool(other.reason):
                return False
            return not Bool(self.reason) or self.reason.value() == other.reason.value()
        if self.kind == Self.RUNNING:
            return True
        return self.cause == other.cause and self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self.kind == Self.RUNNING:
            writer.write("Running")
        elif self.kind == Self.FINISHED:
            writer.write("Finished { verdict: ", self.verdict, ", reason: ")
            if self.reason:
                writer.write("Some(", debug_str(self.reason.value()), ")")
            else:
                writer.write("None")
            writer.write(", resent: ", "true" if self.resent else "false", " }")
        else:
            writer.write("Refused" if self.kind == Self.REFUSED else "Interrupted")
            writer.write(" { refusal: ", self.cause, ", detail: ", debug_str(self.detail), " }")


struct LastUninstall(Copyable, Equatable, Movable):
    """How the last uninstall of a service ended, and the try of its order (0 for one the daemon's start resumed)."""

    var finished: Finished
    """How it ended."""
    var order_try: UInt64
    """The try of its order."""

    def __init__(out self, var finished: Finished, order_try: UInt64):
        self.finished = finished^
        self.order_try = order_try

    def __eq__(self, other: Self) -> Bool:
        return self.finished == other.finished and self.order_try == other.order_try

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RecordState(Copyable, Equatable, Movable):
    """What a service's step record says, as `Daemon.status` reports it."""

    comptime ABSENT: Int = 0
    """No order has run for the service."""
    comptime UNFINISHED: Int = 1
    """An order is under way, or stopped without a verdict."""
    comptime FINISHED: Int = 2
    """The last order ended."""
    comptime UNREADABLE: Int = 3
    """The record cannot be read; no order runs for the service until it can."""
    comptime NEWER: Int = 4
    """The record was written by a newer daemon."""
    var kind: Int
    """Which: `ABSENT`, `UNFINISHED`, `FINISHED`, `UNREADABLE` or `NEWER`."""
    var record: Optional[Record]
    """`UNFINISHED`, `FINISHED`: the record."""
    var text: String
    """`UNREADABLE`: why."""
    var schema: UInt64
    """`NEWER`: the schema it was written under."""

    def __init__(out self, kind: Int, var record: Optional[Record], var text: String, schema: UInt64):
        self.kind = kind
        self.record = record^
        self.text = text^
        self.schema = schema

    @staticmethod
    def absent() -> Self:
        """No record."""
        return Self(Self.ABSENT, Optional[Record](), String(), UInt64(0))

    @staticmethod
    def unfinished(var record: Record) -> Self:
        """An order under way."""
        return Self(Self.UNFINISHED, Optional[Record](record^), String(), UInt64(0))

    @staticmethod
    def finished(var record: Record) -> Self:
        """An order that ended."""
        return Self(Self.FINISHED, Optional[Record](record^), String(), UInt64(0))

    @staticmethod
    def unreadable(text: String) -> Self:
        """A record that cannot be read."""
        return Self(Self.UNREADABLE, Optional[Record](), text.copy(), UInt64(0))

    @staticmethod
    def newer(schema: UInt64) -> Self:
        """A record of a newer schema."""
        return Self(Self.NEWER, Optional[Record](), String(), schema)

    @staticmethod
    def read(store: RecordStore) -> Self:
        """The state of the record `store` holds (Rust's `RecordState::of(store.load())`)."""
        try:
            var loaded = store.load()
            if loaded.kind == Loaded.ABSENT:
                return Self.absent()
            if loaded.kind == Loaded.NEWER:
                return Self.newer(loaded.schema)
            var rec = loaded.record.take()
            if rec.state.kind == State.FINISHED:
                return Self.finished(rec^)
            return Self.unfinished(rec^)
        except e:
            return Self.unreadable(String(e))

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.UNFINISHED or self.kind == Self.FINISHED:
            return self.record.value() == other.record.value()
        if self.kind == Self.UNREADABLE:
            return self.text == other.text
        if self.kind == Self.NEWER:
            return self.schema == other.schema
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ForcedResult(Copyable, Equatable, Movable):
    """How a `force` ended, with the order it answers."""

    var order_id: Optional[String]
    """The coordinator's id of the order, when it gave one."""
    var order_try: UInt64
    """The try of the order."""
    var target: String
    """The version the force switched to."""
    var verdict: ForceVerdict
    """How it ended."""

    def __init__(out self, var order_id: Optional[String], order_try: UInt64, var target: String, var verdict: ForceVerdict):
        self.order_id = order_id^
        self.order_try = order_try
        self.target = target^
        self.verdict = verdict^

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.order_id) != Bool(other.order_id):
            return False
        if self.order_id and self.order_id.value() != other.order_id.value():
            return False
        return (
            self.order_try == other.order_try and self.target == other.target and self.verdict == other.verdict
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ServiceStatus(Copyable, Movable):
    """What the daemon holds about one service."""

    var service: ServiceName
    """The service."""
    var running_version: Optional[Version]
    """The version `current` names; none when the service runs none."""
    var held_halt: Optional[UInt64]
    """The generation of halt clears the service is held under; none when it cannot be read."""
    var locked: Bool
    """An order holds the service's lock now (or a step that could not be stopped holds it)."""
    var stuck: Bool
    """The lock is held by a step that could not be stopped: it stays held until `abort`."""
    var record: RecordState
    """What the step record says."""
    var lifecycle: Lifecycle
    """Where the service is in its life."""
    var uninstall: Optional[LastUninstall]
    """How its last uninstall ended, while the daemon runs; none when none ran or it succeeded."""
    var observation: Optional[Observation]
    """How the service runs now; none when it has no `current`, or the manifest of the version `current` names does not load."""

    def __init__(
        out self,
        var service: ServiceName,
        var running_version: Optional[Version],
        held_halt: Optional[UInt64],
        locked: Bool,
        stuck: Bool,
        var record: RecordState,
        lifecycle: Lifecycle,
        var uninstall: Optional[LastUninstall],
        var observation: Optional[Observation],
    ):
        self.service = service^
        self.running_version = running_version^
        self.held_halt = held_halt
        self.locked = locked
        self.stuck = stuck
        self.record = record^
        self.lifecycle = lifecycle
        self.uninstall = uninstall^
        self.observation = observation^

    def last_result(self) -> Optional[Finished]:
        """How the last order ended; none when none has or one is under way."""
        if self.record.kind == RecordState.FINISHED:
            return finished_of(self.record.record.value())
        return Optional[Finished]()

    def forced(self) -> Optional[ForcedResult]:
        """The verdict of the last order, when it was a `force` that ended (design section 5.6, step 17): what the heartbeat
        reports as a forced verdict, with the order's id and try, beside `last_result`. The record keeps it until the next order
        of the service, so every read until then returns it again."""
        if self.record.kind != RecordState.FINISHED:
            return Optional[ForcedResult]()
        ref rec = self.record.record.value()
        if not rec.force:
            return Optional[ForcedResult]()
        ref force = rec.force.value()
        if not force.verdict:
            return Optional[ForcedResult]()
        return Optional[ForcedResult](
            ForcedResult(force.order_id.copy(), force.order_try, force.target_version.copy(), force.verdict.value().copy())
        )

    def step_running(self) -> Bool:
        """Whether a step of the service is running: an order holds its lock, or its record holds an unfinished order."""
        return self.locked or self.record.kind == RecordState.UNFINISHED


struct DaemonStatus(Copyable, Movable):
    """What the daemon holds."""

    var version: HostkeeperVersion
    """This daemon's version."""
    var services: List[ServiceStatus]
    """Every service with a package directory, a state directory or a tombstone, by name."""

    def __init__(out self, version: HostkeeperVersion, var services: List[ServiceStatus]):
        self.version = version
        self.services = services^


struct StatusError(Copyable, Movable, Writable):
    """Why `Daemon.status` could not list the services."""

    var dir: String
    """The directory it could not list."""
    var source: IoError
    """Why."""

    def __init__(out self, dir: String, source: IoError):
        self.dir = dir.copy()
        self.source = source.copy()

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Display` writes it."""
        writer.write("cannot list the services under ", self.dir, ": ", self.source)
