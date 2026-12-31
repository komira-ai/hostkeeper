# =============================================================================
# link_seam.mojo -- the daemon's stand-ins for what the Links row (step H18) will give it.
# =============================================================================
#
# The values and the two sinks the heartbeat hands to the daemon: the facts a coordinator pushed (`PushedFacts`), the set of
# repositories it pushed (`PushedSet`), what the host answers about the set it holds (`RepositoriesReport`), the platform the
# coordinator names a host by (`LinkPlatform`), and the sinks that take them (`FactsSink`, `RepositorySink`). The Rust types
# are those of crates/hostkeeper-link (`PushedFacts`, `PushedSet`, `Platform`, `FactsSink`, `RepositorySink`) and of
# crates/hostkeeper-daemon/src/repository_push.rs. H18 (komira-ai/hostkeeper#709) has no library code yet; the constructors take
# their fields positionally, as the H18 tests will, so that replacing these with aliases of H18's is mechanical.
#
# Deviations from the Rust:
#   * `Platform` of the link is `LinkPlatform` (its spelling is the link's: `darwin-arm64`, not the config's `macos-arm64`), so
#     that it is never taken for `hostkeeper_config.platform.Platform`.
#   * `Log` is not defined here: it is `hostkeeper_daemon.alerts.Log` (one method, implemented by `AlertSink`).
#   * `RepositoryEntry` is the proto `Repository` of `hostkeeper_proto.release`.
#   * The sinks are traits; a heartbeat owns its sink by value.
# =============================================================================

from hostkeeper_proto.release import Repository as RepositoryEntry
from hostkeeper_release.installer import Installer

from hostkeeper_install.announce import Announcement

comptime MAX_REFUSAL_REASON: Int = 256
"""The most bytes of the reason a refusal reports (`MAX_REFUSAL_REASON` of repositories.rs)."""


struct LinkPlatform(Copyable, Equatable, Movable):
    """The platform of a host, as the coordinator names it: `linux-x86_64`, `linux-arm64` or `darwin-arm64`."""

    comptime LINUX_X86_64: Int = 0
    comptime LINUX_ARM64: Int = 1
    comptime DARWIN_ARM64: Int = 2

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def as_str(self) -> String:
        """The name the link spells it with."""
        if self.kind == Self.LINUX_X86_64:
            return "linux-x86_64"
        if self.kind == Self.LINUX_ARM64:
            return "linux-arm64"
        return "darwin-arm64"

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


struct Label(Copyable, Equatable, Movable):
    """One label of a host: a key and its value."""

    var key: String
    var value: String

    def __init__(out self, key: String, value: String):
        self.key = key.copy()
        self.value = value.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PushedFacts(Copyable, Movable):
    """The facts of a host the coordinator pushed in a heartbeat reply."""

    var generation: UInt64
    """The generation of the facts."""
    var host_id: String
    var host_group: String
    var labels: List[Label]
    """The labels, sorted by key."""

    def __init__(out self, generation: UInt64, host_id: String, host_group: String, var labels: List[Label]):
        self.generation = generation
        self.host_id = host_id.copy()
        self.host_group = host_group.copy()
        self.labels = labels^


struct PushedSet(Copyable, Movable):
    """The set of repositories the coordinator pushed: its generation, its digest and its entries."""

    var generation: UInt64
    var digest: String
    var entries: List[RepositoryEntry]

    def __init__(out self, generation: UInt64, digest: String, var entries: List[RepositoryEntry]):
        self.generation = generation
        self.digest = digest.copy()
        self.entries = entries^


struct RepositoryRefusal(Copyable, Equatable, Movable):
    """A set the host refused: its generation and digest, and why (at most `MAX_REFUSAL_REASON` bytes)."""

    var generation: UInt64
    var digest: String
    var reason: String

    def __init__(out self, generation: UInt64, digest: String, reason: String):
        self.generation = generation
        self.digest = digest.copy()
        self.reason = reason.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.generation == other.generation and self.digest == other.digest and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RepositoriesReport(Copyable, Equatable, Movable):
    """What a host reports of the repositories it holds: the generation and digest in force, and the set it last refused."""

    var generation: UInt64
    var digest: String
    var refused: Optional[RepositoryRefusal]

    def __init__(out self, generation: UInt64, digest: String, var refused: Optional[RepositoryRefusal]):
        self.generation = generation
        self.digest = digest.copy()
        self.refused = refused^

    def __eq__(self, other: Self) -> Bool:
        if self.generation != other.generation or self.digest != other.digest:
            return False
        if Bool(self.refused) != Bool(other.refused):
            return False
        if self.refused:
            return self.refused.value() == other.refused.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait RepositorySink(Deinitable, Movable):
    """What takes the repositories a coordinator pushed (`RepositorySink` of the link)."""

    def report(self) -> RepositoriesReport:
        """What the host holds and last refused."""
        ...

    def apply(mut self, set: PushedSet):
        """Takes the set pushed: writes it, adopts it or refuses it, and remembers which."""
        ...

    def installers(self, base: Announcement) -> List[Installer]:
        """The installers the host announces now: `base`'s, with the repository installer's native one when a set is in force."""
        ...


trait FactsSink(Deinitable, Movable):
    """What takes the facts a coordinator pushed (`FactsSink` of the link)."""

    def generation(self) -> Optional[UInt64]:
        """The generation of the facts held, `None` before the first."""
        ...

    def apply(mut self, facts: PushedFacts) -> Bool:
        """Takes the facts; whether they are held now (and so their generation may be reported)."""
        ...
