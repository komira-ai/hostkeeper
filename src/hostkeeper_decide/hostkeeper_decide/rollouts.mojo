# =============================================================================
# rollouts.mojo -- where an update plan stands: the position kept per service.
# =============================================================================
#
# The port of the data of crates/hostkeeper-coordinator/src/rollouts.rs: `Rollout`, `Pause`,
# `Rollout.entered_for` and `Rollout.is_empty`. Where the plan stands is the number of stages of
# the rollout file it has entered, kept per service in the ops store; none kept for the desired
# version is the first stage when it advances by itself, and none when it waits for an operator.
# The operator calls that change it (Advance, Pause, Resume) are not here.
# =============================================================================

from hostkeeper_wire import Version

from hostkeeper_decide.ordered import SSet
from hostkeeper_decide.plan import Plan, first_entered


struct Pause(Copyable, Equatable, Movable):
    """An operator's pause of a plan."""

    var by: String
    """The name of the operator's token."""
    var reason: String
    """Why, in the operator's words."""

    def __init__(out self, var by: String, var reason: String):
        self.by = by^
        self.reason = reason^

    def __eq__(self, other: Self) -> Bool:
        return self.by == other.by and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Rollout(Copyable, Equatable, Movable):
    """Where the update plan of a service stands for one desired version."""

    var version: Optional[Version]
    """The desired version the position is for."""
    var entered: Int
    """How many stages of the rollout file it has entered."""
    var done: SSet
    """The hosts recorded done (by node id), in order."""
    var paused: Optional[Pause]
    """The pause, when an operator paused the plan."""

    def __init__(out self):
        """The empty position."""
        self.version = Optional[Version]()
        self.entered = 0
        self.done = SSet()
        self.paused = Optional[Pause]()

    def entered_for(self, plan: Plan, version: Version) -> Int:
        """How many stages of `plan` the plan has entered for `version`: the kept position's, when it is for
        `version`, else the first stage if it advances by itself."""
        if self.version and self.version.value() == version:
            return self.entered
        return first_entered(plan)

    def is_empty(self) -> Bool:
        """Whether this is the empty position."""
        return self == Self()

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.version) != Bool(other.version):
            return False
        if self.version and self.version.value() != other.version.value():
            return False
        if self.entered != other.entered or self.done != other.done:
            return False
        if Bool(self.paused) != Bool(other.paused):
            return False
        if self.paused and self.paused.value() != other.paused.value():
            return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
