# =============================================================================
# repositories.mojo -- the repository set the coordinator pushes and the report of it.
# =============================================================================
#
# The port of crates/hostkeeper-link/src/repositories.rs: `HeartbeatResponse.repositories`
# and `HeartbeatRequest.repositories` of `hostkeeper.agent.v1`, as plain data for
# the loop. The loop judges none of it: the daemon's `RepositorySink` checks and
# writes the set.
#
# Deviation from the Rust: `Repository` is a generated message with no equality of
# its own, so two sets are equal when their entries encode to the same bytes (the
# way `order.Entry` compares).
# =============================================================================

from hostkeeper_proto.release import Repository
from hostkeeper_wire.wire import same_optional
from proto_codec import encode_proto

comptime MAX_REFUSAL_REASON: Int = 256
"""The longest reason of a refusal, in bytes, that the coordinator reads."""


def _encoded(entry: Repository) -> List[UInt8]:
    """The bytes `entry` encodes to; none when it cannot be encoded."""
    try:
        return encode_proto(entry)
    except:
        return List[UInt8]()


struct PushedSet(Copyable, Equatable, Movable):
    """The repositories of a host, whole, as the coordinator sent them."""

    var generation: UInt64
    """The registry's generation when the coordinator sent the set."""
    var digest: String
    """The SHA-256 of the files the set is written as, 64 lower-case hex digits."""
    var entries: List[Repository]
    """The repositories, by name."""

    def __init__(out self):
        self.generation = 0
        self.digest = String()
        self.entries = List[Repository]()

    def __init__(out self, generation: UInt64, digest: String, var entries: List[Repository]):
        self.generation = generation
        self.digest = digest.copy()
        self.entries = entries^

    def __eq__(self, other: Self) -> Bool:
        if self.generation != other.generation or self.digest != other.digest:
            return False
        if len(self.entries) != len(other.entries):
            return False
        for i in range(len(self.entries)):
            if _encoded(self.entries[i]) != _encoded(other.entries[i]):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RepositoryRefusal(Copyable, Equatable, Movable):
    """A set the daemon refused, and why."""

    var generation: UInt64
    """The refused set's generation."""
    var digest: String
    """The refused set's digest."""
    var reason: String
    """Why, at most `MAX_REFUSAL_REASON` bytes."""

    def __init__(out self):
        self.generation = 0
        self.digest = String()
        self.reason = String()

    def __init__(out self, generation: UInt64, digest: String, reason: String):
        self.generation = generation
        self.digest = digest.copy()
        self.reason = reason.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.generation == other.generation and self.digest == other.digest and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RepositoriesReport(Copyable, Equatable, Movable):
    """What the daemon's repository configuration holds, and the last set it refused."""

    var generation: UInt64
    """The generation of the set in force; 0 while none the coordinator sent is."""
    var digest: String
    """The digest of the set in force; empty with generation 0."""
    var refused: Optional[RepositoryRefusal]
    """The last set refused, while it is the last one sent."""

    def __init__(out self):
        self.generation = 0
        self.digest = String()
        self.refused = None

    def __init__(out self, generation: UInt64, digest: String, var refused: Optional[RepositoryRefusal]):
        self.generation = generation
        self.digest = digest.copy()
        self.refused = refused^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.generation == other.generation
            and self.digest == other.digest
            and same_optional(self.refused.copy(), other.refused.copy())
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
