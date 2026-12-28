# =============================================================================
# stage_types.mojo -- where a host stands in an update plan, and why a plan orders no new host.
# =============================================================================
#
# The port of `HostState`, `Member` and `Wait` of crates/hostkeeper-coordinator/src/stages.rs: plain data. A
# `HostState` is ordered as the Rust enum is (done first, waiting last), which is the order the members of a plan sort
# in. `HostState.as_str` and `Wait.as_str` are the snake case spellings the status uses. The plan itself (`View`) is
# `stages.mojo`'s.
# =============================================================================

from hostkeeper_wire import HostId


@fieldwise_init
struct HostState(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where a host stands in the plan. The variants are in the order of the Rust enum, which is the order the members
    of a plan sort in."""

    var _index: Int

    comptime DONE = HostState(0)
    """Up at the desired version and baked, or recorded done."""
    comptime BAKING = HostState(1)
    """Up at the desired version, still baking."""
    comptime UPDATING = HostState(2)
    """Ordered, updating, or at the version and not up."""
    comptime FAILED = HostState(3)
    """It failed an update or install to the desired version."""
    comptime WAITING = HostState(4)
    """It has not started."""

    def as_str(self) -> StaticString:
        """The snake case spelling the status uses."""
        if self._index == 0:
            return "done"
        if self._index == 1:
            return "baking"
        if self._index == 2:
            return "updating"
        if self._index == 3:
            return "failed"
        return "waiting"

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def __lt__(self, other: Self) -> Bool:
        return self._index < other._index

    def __le__(self, other: Self) -> Bool:
        return self._index <= other._index

    def __gt__(self, other: Self) -> Bool:
        return self._index > other._index

    def __ge__(self, other: Self) -> Bool:
        return self._index >= other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Member(Copyable, Equatable, Movable):
    """An eligible host of the plan."""

    var id: HostId
    """The host."""
    var role: String
    """Its role."""
    var state: HostState
    """Where it stands."""
    var stage: Int
    """The stage it is in or waits for, from 1."""
    var deferring: Bool
    """Whether it declined the update and its wait is not over."""

    def __init__(out self, var id: HostId, role: String, state: HostState, stage: Int, deferring: Bool):
        self.id = id^
        self.role = role.copy()
        self.state = state
        self.stage = stage
        self.deferring = deferring

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.role == other.role
            and self.state == other.state
            and self.stage == other.stage
            and self.deferring == other.deferring
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Wait(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a plan orders no new host: the status says it in snake case (`manual_advance`). The variants are in the
    order of the Rust enum."""

    var _index: Int

    comptime HALTED = Wait(0)
    """A halt of the service holds every host of it at its desired version, or its desired version is marked bad."""
    comptime PAUSED = Wait(1)
    """An operator paused the plan."""
    comptime QUIET = Wait(2)
    """The coordinator started less than its quiet start ago."""
    comptime ROLLOUT_ELSEWHERE = Wait(3)
    """Other services' rollouts are live, as many as `--live-rollouts` lets be."""
    comptime MANUAL_ADVANCE = Wait(4)
    """The stage is done, or none is entered yet, and the next waits for an operator's Advance."""
    comptime FAILED_HOST = Wait(5)
    """A host of the stage failed the desired version and is still eligible, and holds the plan: any failed host does
    under `failed_hosts = stop`, and under `continue` one of the canary, or as many as the ceiling."""
    comptime BELOW_MIN_UP = Wait(6)
    """The next host of the stage would leave fewer hosts of its role up than `min_up`."""
    comptime UPDATING = Wait(7)
    """Hosts of the stage are ordered or updating, or its free places are not taken yet."""
    comptime DEFERRING = Wait(8)
    """The hosts of the stage that are left to order declined the update and wait."""
    comptime BAKING = Wait(9)
    """Every host of the stage runs the desired version, and some are still baking."""

    def as_str(self) -> StaticString:
        """The snake case spelling the status uses."""
        if self._index == 0:
            return "halted"
        if self._index == 1:
            return "paused"
        if self._index == 2:
            return "quiet"
        if self._index == 3:
            return "rollout_elsewhere"
        if self._index == 4:
            return "manual_advance"
        if self._index == 5:
            return "failed_host"
        if self._index == 6:
            return "below_min_up"
        if self._index == 7:
            return "updating"
        if self._index == 8:
            return "deferring"
        return "baking"

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())
