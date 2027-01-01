# =============================================================================
# picks_state.mojo -- what the fleet keeps to pick a build for a host: the releases kept, and what each
# daemon lists.
# =============================================================================
#
# The port of the state of crates/hostkeeper-coordinator/src/picks.rs: `Heard`, `Picks`, and the
# plain data of a kept release (`Release`, `PickEntry`) as `pick` reads it from the proto `Target`
# and `releases.rs`. A release lists, per platform in the registry's spelling (`linux-x86_64`,
# `linux-arm64`, `macos-arm64`), its entries in the order they were set; each entry names the
# installer, the digest, and either a repository channel or the stores its locations are in. What
# the Rust `Picks` keeps for the macOS sources and a heartbeat's drift report, which no pick reads,
# is not here. The pick itself (`pick`, `picked`, `order_of`) is in picks.mojo, since it reads the fleet.
# =============================================================================

from hostkeeper_wire import PackageDigest, Version

from hostkeeper_decide._text import is_name
from hostkeeper_decide.consts import COORDINATOR_STORE
from hostkeeper_decide.ordered import SMap, SSet, pair_key

comptime MAX_INSTALLERS: Int = 16
"""The most installers a daemon may list (picks.rs)."""
comptime MAX_INSTALLER_NAME: Int = 32
"""The longest name of an installer, in bytes."""


struct EntryReadiness(Copyable, Equatable, Movable):
    """What the manifest of an entry asks of the readiness restart (`readiness_of` of hostkeeper-release): the seconds a
    service must be seen unready before it is restarted, and the most restarts an hour."""

    var restart_after_secs: UInt64
    var max_per_hour: UInt32

    def __init__(out self, restart_after_secs: UInt64, max_per_hour: UInt32):
        self.restart_after_secs = restart_after_secs
        self.max_per_hour = max_per_hour

    def __eq__(self, other: Self) -> Bool:
        return self.restart_after_secs == other.restart_after_secs and self.max_per_hour == other.max_per_hour

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PickEntry(Copyable, Movable):
    """An entry of a release's list: what `Target` carries that a pick or an order reads."""

    var installer: String
    """The installer the entry is for."""
    var digest: String
    """The digest of the package, as text."""
    var repository: Optional[String]
    """The channel of a repository entry; none for an artifact entry."""
    var stores: List[String]
    """The store of each location of an artifact entry."""
    var readiness: Optional[EntryReadiness]
    """What the manifest asks of the readiness restart, when it has a `readiness` (coordinator readiness_restart.rs)."""
    var target_json: String
    """The entry as proto3 JSON, whole (its locations, its manifest), for the order that carries it to a daemon
    (`PickedTarget` of orders.rs); empty for an entry built with no such text."""

    def __init__(out self, installer: String, digest: String):
        """An artifact entry of `installer` with `digest`, no location, no readiness policy and no JSON text."""
        self.installer = installer.copy()
        self.digest = digest.copy()
        self.repository = Optional[String]()
        self.stores = List[String]()
        self.readiness = Optional[EntryReadiness]()
        self.target_json = String()

    def is_native(self) -> Bool:
        """Whether the entry is a native entry: a repository entry, or one of the installers `apt` and `macos-pkg`
        (hostkeeper-release's `is_native_entry`)."""
        if self.repository:
            return True
        return self.installer == "apt" or self.installer == "macos-pkg"


struct Release(Copyable, Movable):
    """A kept release: the entries of each platform, and the digest of the release index set with them."""

    var targets: SMap[List[PickEntry]]
    """The entries, per platform in the registry's spelling."""
    var index_digest: Optional[PackageDigest]
    """The digest of the release index set with the targets."""

    def __init__(out self):
        """A release with no target."""
        self.targets = SMap[List[PickEntry]]()
        self.index_digest = Optional[PackageDigest]()


struct Heard(Copyable, Movable):
    """What a daemon said of the installers it lists and the installer each of its services runs with."""

    var listed: List[String]
    """The installers it lists, in its order."""
    var running: SMap[String]
    """Per service, the installer it runs with."""

    def __init__(out self, var listed: List[String], var running: SMap[String]):
        self.listed = listed^
        self.running = running^

    @staticmethod
    def of(var listed: List[String], var running: SMap[String]) -> Optional[Heard]:
        """What a request says, if it keeps the rules: at most `MAX_INSTALLERS` installers, none twice, each (and
        each running installer) a name of 1 to 32 bytes of `[a-z0-9-]`; none otherwise (`Heard::of`)."""
        var seen = SSet()
        var good = len(listed) <= MAX_INSTALLERS
        for i in range(len(listed)):
            if not seen.add(listed[i]):
                good = False
            if not is_name(listed[i], MAX_INSTALLER_NAME):
                good = False
        for i in range(len(running)):
            if not is_name(running.value_at(i), MAX_INSTALLER_NAME):
                good = False
        if not good:
            return Optional[Heard]()
        return Optional[Heard](Heard(listed^, running^))


struct Picks(Copyable, Movable):
    """What the fleet keeps to pick a build for a host."""

    var heard: SMap[Heard]
    """Per host id, what its daemon said."""
    var releases: SMap[Release]
    """Per service and version, by `pair_key(service, version text)`, the release kept."""
    var private: SSet
    """The repository channels only a daemon that announced the private-repository feature reads."""

    def __init__(out self):
        self.heard = SMap[Heard]()
        self.releases = SMap[Release]()
        self.private = SSet()

    def hear(mut self, id: String, var heard: Heard):
        """Keeps what the host `id` said."""
        self.heard.put(id, heard^)

    def forget(mut self, id: String):
        """Forgets what the host `id` said."""
        _ = self.heard.remove(id)

    def keep_one(mut self, service: String, version: Version, var release: Release):
        """Keeps `release` as the release of `service` at `version`."""
        self.releases.put(pair_key(service, version.as_str()), release^)

    def keep_private(mut self, var channels: SSet):
        """Keeps the repository channels that are private."""
        self.private = channels^

    def is_private(self, entry: PickEntry) -> Bool:
        """Whether `entry` is only readable by a daemon that announced the private-repository feature: a repository
        entry whose channel is private, or an entry whose locations are all of the coordinator's store."""
        if entry.repository:
            return self.private.contains(entry.repository.value())
        if len(entry.stores) == 0:
            return False
        for i in range(len(entry.stores)):
            if entry.stores[i] != String(COORDINATOR_STORE):
                return False
        return True

    def listed(self, id: String) -> Optional[List[String]]:
        """The installers the host `id` listed, if its daemon said."""
        var heard = self.heard.get(id)
        if not heard:
            return Optional[List[String]]()
        return Optional[List[String]](heard.value().listed.copy())

    def running(self, id: String, service: String) -> Optional[String]:
        """The installer the host `id` runs `service` with, if its daemon said."""
        var heard = self.heard.get(id)
        if not heard:
            return Optional[String]()
        return heard.value().running.get(service)

    def release(self, service: String, version: Version) -> Optional[Release]:
        """The release kept for `service` at `version`."""
        return self.releases.get(pair_key(service, version.as_str()))
