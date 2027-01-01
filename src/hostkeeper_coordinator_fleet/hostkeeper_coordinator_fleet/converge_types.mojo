# =============================================================================
# converge_types.mojo -- what a convergence answer holds: its state, role counts, halt note and pick counts.
# =============================================================================
#
# The port of the types of crates/hostkeeper-coordinator/src/converge.rs (`State`, `RoleCounts`, `HaltNote`,
# `PickCounts`, `Convergence` with `Convergence::halted`) and of `HostCounts` of membership.rs. The function that works a
# convergence out of the fleet (`converge.rs` `convergence`, `HostCounts::of`, `deferred_count`) needs the membership of
# a service's hosts and the pick of a release, which later steps port.
#
# Differences from the Rust: `Convergence.commit` is a `String` the caller gives (the Rust's is the build's
# `&'static str`); the `serde` shape of the answer (`skip_serializing_if`) is the answer's, not these types'.
# =============================================================================

from hostkeeper_wire import Version

from hostkeeper_coordinator_store.halts import Halt


struct State(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where the farm stands, written as the answer writes it (`converged`, `blocked`, `halted`, `in_progress`)."""

    var _index: Int

    comptime CONVERGED = State(0)
    """Every live host counted runs the desired version, and none is updating, failed, baking or waiting for a
    promotion."""
    comptime BLOCKED = State(1)
    """A live host failed its update to the desired version."""
    comptime HALTED = State(2)
    """A host reported a failure no version can repair and an operator has not cleared it."""
    comptime IN_PROGRESS = State(3)
    """Neither."""

    def __init__(out self, index: Int):
        self._index = index

    def as_str(self) -> String:
        """The state as the answer writes it."""
        if self._index == 0:
            return "converged"
        if self._index == 1:
            return "blocked"
        if self._index == 2:
            return "halted"
        return "in_progress"

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


@fieldwise_init
struct RoleCounts(Copyable, Equatable, Movable, Writable):
    """The hosts of one role, by where they stand."""

    var role: String
    """The role (`frontend`, `storage`, `daemon`, `mac-daemon`, or another a definition names)."""
    var at_desired: Int
    """Live and running the desired version."""
    var updating: Int
    """Live and updating."""
    var failed: Int
    """Live, behind, not updating, and the last update to the desired version failed."""
    var down: Int
    """Silent for `DOWN_AFTER` or more."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.role == other.role
            and self.at_desired == other.at_desired
            and self.updating == other.updating
            and self.failed == other.failed
            and self.down == other.down
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            self.role, ": ", self.at_desired, " at desired, ", self.updating, " updating, ", self.failed, " failed, ", self.down, " down"
        )


@fieldwise_init
struct HaltNote(Copyable, Equatable, Movable, Writable):
    """The halt a convergence names: the host, the check and the version."""

    var node_id: String
    """The host that reported it."""
    var check: String
    """The check that failed."""
    var target: Version
    """The version it was updating to."""

    @staticmethod
    def of(halt: Halt) -> Self:
        """The note of `halt` (`From<Halt> for HaltNote`)."""
        return Self(halt.node_id.copy(), halt.check.copy(), halt.target.copy())

    def __eq__(self, other: Self) -> Bool:
        return self.node_id == other.node_id and self.check == other.check and self.target == other.target

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.node_id, " ", self.check, " ", self.target)


struct PickCounts(Copyable, Equatable, Movable, Writable):
    """For a desired version set with targets, how many of a service's hosts the release picks an entry for, and how many
    it picks none for, by why."""

    var picked: Int
    """Picked an entry."""
    var no_target: Int
    """Of a platform the release has no list for (`no_target`)."""
    var no_build_for_host: Int
    """Not running the service, with no entry its daemon can install (`no_build_for_host`)."""
    var installer_dropped: Int
    """Running the service with an installer the release dropped (`installer_dropped`)."""
    var dropped: List[String]
    """The node ids of those, in order."""

    def __init__(out self):
        self.picked = 0
        self.no_target = 0
        self.no_build_for_host = 0
        self.installer_dropped = 0
        self.dropped = List[String]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.picked == other.picked
            and self.no_target == other.no_target
            and self.no_build_for_host == other.no_build_for_host
            and self.installer_dropped == other.installer_dropped
            and self.dropped == other.dropped
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            self.picked, " picked, ", self.no_target, " no_target, ", self.no_build_for_host, " no_build_for_host, ",
            self.installer_dropped, " installer_dropped",
        )


@fieldwise_init
struct HostCounts(Copyable, Equatable, Movable, Writable):
    """How many nodes a service does not count, by why."""

    var missing: Int
    """Selected and live, but never announced the service."""
    var absent: Int
    """Declared and never registered."""
    var excluded: Int
    """Taken out by an operator."""
    var unmanaged: Int
    """Selected, with an agent that cannot list services."""
    var deferred: Int
    """Declined the update to the desired version, and still within their wait."""

    @staticmethod
    def none() -> Self:
        """The counts of no node (`HostCounts::default()`)."""
        return Self(0, 0, 0, 0, 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.missing == other.missing
            and self.absent == other.absent
            and self.excluded == other.excluded
            and self.unmanaged == other.unmanaged
            and self.deferred == other.deferred
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            self.missing, " missing, ", self.absent, " absent, ", self.excluded, " excluded, ", self.unmanaged,
            " unmanaged, ", self.deferred, " deferred",
        )


struct Convergence(Copyable, Movable):
    """What CI reads."""

    var desired: Optional[Version]
    """The desired version, if one was ever set."""
    var quiet: Bool
    """The coordinator is still within its quiet period and orders nothing."""
    var state: State
    """Where the farm stands."""
    var roles: List[RoleCounts]
    """The counts of every role that has a host, in role order."""
    var halt: Optional[HaltNote]
    """The halt that stands, when the state is `halted`."""
    var hosts: Optional[HostCounts]
    """The hosts that are not counted in `roles`, by why."""
    var picks: Optional[PickCounts]
    """For a desired version set with targets, the hosts picked an entry of it and those picked none."""
    var in_repair: List[String]
    """The node ids, in order, of the service's hosts cordoned for repair, which are in no count of `roles`."""
    var commit: String
    """The commit this coordinator was built from: what a client compares with a release before it orders one."""

    def __init__(out self, quiet: Bool, state: State, var commit: String):
        """A convergence with no desired version, no counts and nothing named."""
        self.desired = Optional[Version]()
        self.quiet = quiet
        self.state = state
        self.roles = List[RoleCounts]()
        self.halt = Optional[HaltNote]()
        self.hosts = Optional[HostCounts]()
        self.picks = Optional[PickCounts]()
        self.in_repair = List[String]()
        self.commit = commit^

    def halted(var self, halt: Halt) -> Self:
        """This convergence of a service that `halt` stops: `halted`, naming the halt."""
        self.state = State.HALTED
        self.halt = Optional[HaltNote](HaltNote.of(halt))
        return self^
