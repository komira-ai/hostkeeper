# =============================================================================
# force.mojo -- the force record: the journal of a hookless `force`, kept in
# the step record as its optional `force` field.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/force.rs: `ForcePhase` (how far a
# force got), `ForceFailure` (why it failed), `ForceVerdict` (how it ended) and
# `ForceRecord` (the journal). The strings they have on disk are fixed by a
# golden file (`fixtures/force/strings.json`); `token()` of each is that string.
# The JSON of these types, both ways, is in `record_json` with the rest of the
# record's.
#
# Deviations from the Rust: enums are structs over an integer, as komira's
# `hostkeeper_hook` has them (`comptime` constants, `==`); `ForcePhase` has its
# order (`<`, `<=`, `>`, `>=`) of the Rust `Ord`; the Rust `Hash` is not ported
# (nothing uses it). `write_to` writes the Rust `Debug` (`UnitsStopped`); the
# on-disk spelling is `token()`.
# =============================================================================


@fieldwise_init
struct ForcePhase(Equatable, ImplicitlyCopyable, Writable):
    """How far a force got: the last part of the switch it finished, in the order the parts run."""

    var _value: Int

    comptime STARTED = ForcePhase(0)
    """The record is written; nothing has changed yet."""
    comptime UNITS_STOPPED = ForcePhase(1)
    """The `run` units of the version left are stopped (step 9)."""
    comptime UNLINKED = ForcePhase(2)
    """The units and files the target does not list are stopped, disabled and unlinked (step 10)."""
    comptime SWITCHED = ForcePhase(3)
    """`current` names the target, `previous` the version left (step 11)."""
    comptime LINKED = ForcePhase(4)
    """The target's units and files are linked (step 12)."""
    comptime RELOADED = ForcePhase(5)
    """`daemon-reload` ran (step 13)."""
    comptime UNITS_STARTED = ForcePhase(6)
    """The target's `run` units are started and the run set was seen live (steps 14 and 15)."""
    comptime VERDICTED = ForcePhase(7)
    """The verdict is recorded (step 16)."""

    @staticmethod
    def all() -> List[ForcePhase]:
        """Every phase, in the order a force passes them."""
        return [
            ForcePhase.STARTED,
            ForcePhase.UNITS_STOPPED,
            ForcePhase.UNLINKED,
            ForcePhase.SWITCHED,
            ForcePhase.LINKED,
            ForcePhase.RELOADED,
            ForcePhase.UNITS_STARTED,
            ForcePhase.VERDICTED,
        ]

    def token(self) -> String:
        """The phase's spelling on disk."""
        if self._value == 0:
            return "started"
        if self._value == 1:
            return "units_stopped"
        if self._value == 2:
            return "unlinked"
        if self._value == 3:
            return "switched"
        if self._value == 4:
            return "linked"
        if self._value == 5:
            return "reloaded"
        if self._value == 6:
            return "units_started"
        return "verdicted"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def __lt__(self, other: Self) -> Bool:
        return self._value < other._value

    def __le__(self, other: Self) -> Bool:
        return self._value <= other._value

    def __gt__(self, other: Self) -> Bool:
        return self._value > other._value

    def __ge__(self, other: Self) -> Bool:
        return self._value >= other._value

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self._value == 0:
            writer.write("Started")
        elif self._value == 1:
            writer.write("UnitsStopped")
        elif self._value == 2:
            writer.write("Unlinked")
        elif self._value == 3:
            writer.write("Switched")
        elif self._value == 4:
            writer.write("Linked")
        elif self._value == 5:
            writer.write("Reloaded")
        elif self._value == 6:
            writer.write("UnitsStarted")
        else:
            writer.write("Verdicted")


@fieldwise_init
struct ForceFailure(Equatable, ImplicitlyCopyable, Writable):
    """Why a force failed once it began to change the host. The host stays where the failure left it: nothing is rolled
    back, and the repair is a second force."""

    var _value: Int

    comptime LINK_FAILED = ForceFailure(0)
    """A unit or file could not be stopped, unlinked, switched or linked (steps 9 to 12)."""
    comptime DAEMON_RELOAD_FAILED = ForceFailure(1)
    """`systemctl daemon-reload` failed (step 13)."""
    comptime START_FAILED = ForceFailure(2)
    """A `run` unit of the target did not start, none was active in time, or one seen active did not stay so (steps 14 and 15)."""

    def token(self) -> String:
        """The reason token, as the record and the reply spell it."""
        if self._value == 0:
            return "link_failed"
        if self._value == 1:
            return "daemon_reload_failed"
        return "start_failed"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self._value == 0:
            writer.write("LinkFailed")
        elif self._value == 1:
            writer.write("DaemonReloadFailed")
        else:
            writer.write("StartFailed")


struct ForceVerdict(Copyable, Equatable, Movable, Writable):
    """How a force ended: `Succeeded`, or `Failed { reason }`."""

    comptime SUCCEEDED: Int = 0
    """The target's run set was seen live: one of its `run` units active."""
    comptime FAILED: Int = 1
    """It stopped at a part of the switch."""
    var kind: Int
    """Which verdict: `SUCCEEDED` or `FAILED`."""
    var reason: ForceFailure
    """Why, for `FAILED`; `LINK_FAILED` and read by nothing for `SUCCEEDED`."""

    def __init__(out self, kind: Int, reason: ForceFailure):
        self.kind = kind
        self.reason = reason

    @staticmethod
    def succeeded() -> Self:
        """The force succeeded."""
        return Self(Self.SUCCEEDED, ForceFailure.LINK_FAILED)

    @staticmethod
    def failed(reason: ForceFailure) -> Self:
        """The force failed, for `reason`."""
        return Self(Self.FAILED, reason)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        return self.kind == Self.SUCCEEDED or self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self.kind == Self.SUCCEEDED:
            writer.write("Succeeded")
        else:
            writer.write("Failed { reason: ", self.reason, " }")


struct ForceRecord(Copyable, Equatable, Movable):
    """The journal of one force."""

    var target_version: String
    """The version the force moves to."""
    var target_digest: String
    """The package digest the order named: 64 lower-case hex digits."""
    var from_version: Optional[String]
    """The version `current` named when the force began; none when it named none."""
    var phase: ForcePhase
    """How far the force got."""
    var order_try: UInt64
    """The coordinator's try of the order."""
    var halt_generation: UInt64
    """The halt generation the order carried."""
    var order_id: Optional[String]
    """The coordinator's id of the order, when it gave one."""
    var verdict: Optional[ForceVerdict]
    """None until the force has ended."""

    def __init__(
        out self,
        var target_version: String,
        var target_digest: String,
        var from_version: Optional[String],
        phase: ForcePhase,
        order_try: UInt64,
        halt_generation: UInt64,
        var order_id: Optional[String],
        var verdict: Optional[ForceVerdict],
    ):
        self.target_version = target_version^
        self.target_digest = target_digest^
        self.from_version = from_version^
        self.phase = phase
        self.order_try = order_try
        self.halt_generation = halt_generation
        self.order_id = order_id^
        self.verdict = verdict^

    def moves_current(self) -> Bool:
        """Whether the switch of this force moves `current`: it began on another version."""
        if not self.from_version:
            return True
        return self.from_version.value() != self.target_version

    def __eq__(self, other: Self) -> Bool:
        if (
            self.target_version != other.target_version
            or self.target_digest != other.target_digest
            or self.phase != other.phase
            or self.order_try != other.order_try
            or self.halt_generation != other.halt_generation
        ):
            return False
        if not _same_text(self.from_version, other.from_version):
            return False
        if not _same_text(self.order_id, other.order_id):
            return False
        if Bool(self.verdict) and Bool(other.verdict):
            return self.verdict.value() == other.verdict.value()
        return not Bool(self.verdict) and not Bool(other.verdict)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _same_text(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether two optional texts are both none or both the same text."""
    if a and b:
        return a.value() == b.value()
    return not a and not b
