# =============================================================================
# prerequisites.mojo -- the host prerequisites the coordinator sends and the report the daemon sends of them.
# =============================================================================
#
# The port of crates/hostkeeper-link/src/prerequisites.rs: `HeartbeatResponse.prerequisites` and
# `HeartbeatRequest.prerequisites` of `hostkeeper.agent.v1`, as plain data for the loop. The loop judges none of it: the
# daemon's `PrerequisitesSink` checks the set (`hostkeeper_wire.prerequisites`) and makes sure of it on the host.
#
# Deviations from the Rust:
#   * `PrerequisiteStatus` is a struct of a kind, as the other enums of the package are; its `as_str` is the wire name.
#   * `PrerequisitesSink` is a trait of a handle: its copies are one sink (the Rust holds it behind an `Arc`), and its two
#     methods take `self`.
#
# Not ported: nothing. As for the probe (`probe`), the report is not yet a fact of `Heartbeat` and the set is not read from the
# reply by `proto_map` (see README.md, "Not ported").
# =============================================================================

comptime MAX_PREREQUISITE_REASON: Int = 256
"""The longest reason of a refusal, and of a failure, in bytes, that the coordinator reads."""

comptime MAX_PREREQUISITE_VERSION: Int = 64
"""The longest version of a present prerequisite, in bytes, that the coordinator reads."""


struct PushedPrerequisites(Copyable, Equatable, Movable, Writable):
    """The host prerequisites of the host's group, whole, as the coordinator sent them."""

    var digest: String
    """The SHA-256 of the names (`hostkeeper_wire.prerequisites.digest`), 64 lower-case hex digits, as the coordinator says it."""
    var names: List[String]
    """The names, in order; none: the group needs nothing."""

    def __init__(out self, digest: String):
        self = Self(digest, List[String]())

    def __init__(out self, digest: String, var names: List[String]):
        self.digest = digest.copy()
        self.names = names^

    def __eq__(self, other: Self) -> Bool:
        return self.digest == other.digest and self.names == other.names

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PushedPrerequisites { digest: ", self.digest, ", names: ", len(self.names), " }")


struct PrerequisitesRefusal(Copyable, Equatable, Movable, Writable):
    """A set of prerequisites the daemon refused, and why."""

    var digest: String
    """The refused set's digest."""
    var reason: String
    """Why, at most `MAX_PREREQUISITE_REASON` bytes."""

    def __init__(out self, digest: String, reason: String):
        self.digest = digest.copy()
        self.reason = reason.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.digest == other.digest and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PrerequisitesRefusal { digest: ", self.digest, ", reason: ", self.reason, " }")


struct PrerequisiteStatus(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where one prerequisite stands on the host."""

    comptime PENDING: Int = 0
    """Held, and not looked at on the host yet."""
    comptime PRESENT: Int = 1
    """The host has it."""
    comptime INSTALLING: Int = 2
    """The host did not have it and the daemon is installing it."""
    comptime FAILED: Int = 3
    """The last try failed; the daemon tries again from `PrerequisiteState.next_try_unix`."""
    comptime NOT_APPLICABLE: Int = 4
    """Of another platform than the host's: nothing is done."""
    comptime UNKNOWN: Int = 5
    """A name the daemon does not know: nothing is done."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    @staticmethod
    def pending() -> Self:
        return Self(Self.PENDING)

    @staticmethod
    def present() -> Self:
        return Self(Self.PRESENT)

    @staticmethod
    def installing() -> Self:
        return Self(Self.INSTALLING)

    @staticmethod
    def failed() -> Self:
        return Self(Self.FAILED)

    @staticmethod
    def not_applicable() -> Self:
        return Self(Self.NOT_APPLICABLE)

    @staticmethod
    def unknown() -> Self:
        return Self(Self.UNKNOWN)

    def as_str(self) -> StaticString:
        """Its wire name, `PREREQUISITE_STATUS_` and its name in capitals."""
        if self.kind == Self.PENDING:
            return "PREREQUISITE_STATUS_PENDING"
        if self.kind == Self.PRESENT:
            return "PREREQUISITE_STATUS_PRESENT"
        if self.kind == Self.INSTALLING:
            return "PREREQUISITE_STATUS_INSTALLING"
        if self.kind == Self.FAILED:
            return "PREREQUISITE_STATUS_FAILED"
        if self.kind == Self.NOT_APPLICABLE:
            return "PREREQUISITE_STATUS_NOT_APPLICABLE"
        return "PREREQUISITE_STATUS_UNKNOWN"

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct PrerequisiteState(Copyable, Equatable, Movable, Writable):
    """The state of one prerequisite of the held set."""

    var name: String
    """Its name, as the set names it."""
    var status: PrerequisiteStatus
    """Where it stands."""
    var version: String
    """`PRESENT`: the version the host has, at most `MAX_PREREQUISITE_VERSION` bytes; empty otherwise."""
    var reason: String
    """`FAILED`: why, at most `MAX_PREREQUISITE_REASON` bytes; empty otherwise."""
    var failures: UInt32
    """`FAILED`: how many tries in a row failed; 0 otherwise."""
    var next_try_unix: UInt64
    """`FAILED`: the Unix time from which the daemon tries again; 0 otherwise."""
    var seen_unix: UInt64
    """The Unix time the daemon last looked at the host for it; 0 before it first did."""

    def __init__(out self, name: String):
        self = Self(name, PrerequisiteStatus.pending())

    def __init__(out self, name: String, status: PrerequisiteStatus):
        self.name = name.copy()
        self.status = status
        self.version = String()
        self.reason = String()
        self.failures = 0
        self.next_try_unix = 0
        self.seen_unix = 0

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.status == other.status
            and self.version == other.version
            and self.reason == other.reason
            and self.failures == other.failures
            and self.next_try_unix == other.next_try_unix
            and self.seen_unix == other.seen_unix
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "PrerequisiteState { name: ",
            self.name,
            ", status: ",
            self.status,
            ", version: ",
            self.version,
            ", reason: ",
            self.reason,
            ", failures: ",
            self.failures,
            ", next_try_unix: ",
            self.next_try_unix,
            ", seen_unix: ",
            self.seen_unix,
            " }",
        )


struct PrerequisitesReport(Copyable, Equatable, Movable, Writable):
    """What the daemon holds of the host prerequisites: the set's digest, the last set refused, and the state of each
    prerequisite of the held set."""

    var digest: String
    """The digest of the set the daemon holds; empty while it holds none since it started."""
    var refused: Optional[PrerequisitesRefusal]
    """The last set refused, while it is the last one sent."""
    var states: List[PrerequisiteState]
    """The state of each prerequisite of the held set, in its order."""

    def __init__(out self):
        self.digest = String()
        self.refused = None
        self.states = List[PrerequisiteState]()

    def __eq__(self, other: Self) -> Bool:
        var same_refusal = False
        if Bool(self.refused) and Bool(other.refused):
            same_refusal = self.refused.value() == other.refused.value()
        elif (not Bool(self.refused)) and (not Bool(other.refused)):
            same_refusal = True
        return self.digest == other.digest and same_refusal and self.states == other.states

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PrerequisitesReport { digest: ", self.digest, ", states: ", len(self.states), " }")


trait PrerequisitesSink(Copyable, Deinitable, Movable):
    """The daemon's host prerequisites: the set the coordinator sent is made sure of on the host, and the state of each
    prerequisite is reported. A handle: its copies are one sink."""

    def report(self) -> PrerequisitesReport:
        """What the daemon holds now; a report may start the work that has come due."""
        ...

    def apply(self, set: PushedPrerequisites):
        """The set of the host's group, whole, as the coordinator sent it: held, or refused."""
        ...
