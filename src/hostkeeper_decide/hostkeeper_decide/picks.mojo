# =============================================================================
# picks.mojo -- the build picked for a host: which entry of a kept release a host is ordered.
# =============================================================================
#
# The port of `Pick`, `pick`, `picked` and `order_of` (with `Ordered`) of
# crates/hostkeeper-coordinator/src/picks.rs; the state they read is `Fleet.picks`
# (picks_state.mojo). A version with no release kept orders nothing. `Pick.kind` is `ENTRY` for an
# entry the host may be ordered, else why not; `skip` and `unpicked` turn the kind into a decision's
# `Skip` (`NO_TARGET` is `Skip::NoTarget`, `NO_BUILD_FOR_HOST` `Skip::NoBuildForHost`,
# `INSTALLER_DROPPED` `Skip::InstallerDropped`, `UNHEARD` `Skip::NotAMember`). The pick counts of the
# convergence (`counts`) are not here.
# =============================================================================

from hostkeeper_wire import Health, HostId, PackageDigest, Platform, Version

from hostkeeper_decide.consts import ARCHIVE_INSTALLER, PRIVATE_FEATURE, TARGET_FEATURE
from hostkeeper_decide.decide_types import Skip
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.picks_state import PickEntry


def index_platform(platform: Platform) -> String:
    """The platform in the index's spelling (`index_platform` of registry.rs)."""
    if platform == Platform.LINUX_X86_64:
        return String("linux-x86_64")
    if platform == Platform.LINUX_ARM64:
        return String("linux-arm64")
    return String("macos-arm64")


struct Pick(Copyable, Movable):
    """What a pick found for a host: an entry, or why none."""

    comptime ENTRY: Int = 0
    """An entry the host may be ordered."""
    comptime NO_TARGET: Int = 1
    """The release has no list for the host's platform, or the entry is private and the host cannot read it."""
    comptime NO_BUILD_FOR_HOST: Int = 2
    """No release is kept, the daemon did not announce `target-v1`, or none of the entries is one the host lists."""
    comptime INSTALLER_DROPPED: Int = 3
    """The host runs the service with an installer its daemon no longer offers (or the archive move has no entry)."""
    comptime UNHEARD: Int = 4
    """The host's daemon has not said which installers it lists."""

    var kind: Int
    """`ENTRY`, `NO_TARGET`, `NO_BUILD_FOR_HOST`, `INSTALLER_DROPPED` or `UNHEARD`."""
    var entry: Optional[PickEntry]
    """The entry of an `ENTRY`."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.entry = Optional[PickEntry]()

    def __init__(out self, var entry: PickEntry):
        self.kind = Self.ENTRY
        self.entry = Optional[PickEntry](entry^)


def _runs(fleet: Fleet, service: String, id: HostId) -> Bool:
    """Whether the host runs `service`: it has a record, its node lists the service (when it has a node) and it is not
    absent."""
    var host = fleet.get_in(service, id)
    if not host:
        return False
    var node = fleet.node(id)
    if node and not node.value().announced.contains(service):
        return False
    return host.value().beat.health != Health.ABSENT


def _installable(entry: PickEntry, listed: List[String]) -> Bool:
    if entry.installer == String(ARCHIVE_INSTALLER):
        return False
    for i in range(len(listed)):
        if listed[i] == entry.installer:
            return True
    return False


def pick(fleet: Fleet, service: String, version: Version, id: HostId) -> Pick:
    """The entry of the release kept for `service` at `version` that the host `id` is ordered, or why none."""
    var release = fleet.picks.release(service, version)
    if not release:
        return Pick(Pick.NO_BUILD_FOR_HOST)
    var platform = fleet.platform_of(service, id)
    if not platform:
        return Pick(Pick.NO_TARGET)
    var list = release.value().targets.get(index_platform(platform.value()))
    if not list:
        return Pick(Pick.NO_TARGET)
    if not fleet.announced(id, String(TARGET_FEATURE)):
        return Pick(Pick.NO_BUILD_FOR_HOST)
    var heard = fleet.picks.listed(id.as_str())
    if not heard:
        return Pick(Pick.UNHEARD)
    var listed = heard.value().copy()
    var entries = list.value().copy()
    var found = Optional[PickEntry]()
    if _runs(fleet, service, id):
        var running = fleet.picks.running(id.as_str(), service).or_else(String(ARCHIVE_INSTALLER))
        if running == String(ARCHIVE_INSTALLER):
            var moves = False
            for i in range(len(listed)):
                if listed[i] == String(ARCHIVE_INSTALLER):
                    moves = True
            for i in range(len(entries)):
                if _installable(entries[i], listed) and moves and entries[i].is_native():
                    found = Optional[PickEntry](entries[i].copy())
                    break
        else:
            for i in range(len(entries)):
                if _installable(entries[i], listed) and entries[i].installer == running:
                    found = Optional[PickEntry](entries[i].copy())
                    break
        if not found:
            return Pick(Pick.INSTALLER_DROPPED)
    else:
        for i in range(len(entries)):
            if _installable(entries[i], listed):
                found = Optional[PickEntry](entries[i].copy())
                break
        if not found:
            return Pick(Pick.NO_BUILD_FOR_HOST)
    var entry = found.take()
    if fleet.picks.is_private(entry) and not fleet.announced(id, String(PRIVATE_FEATURE)):
        return Pick(Pick.NO_TARGET)
    return Pick(entry^)


def skip(fleet: Fleet, service: String, version: Version, id: HostId) -> Optional[Skip]:
    """Why the host `id` is ordered nothing of `service` at `version` though every other rule lets it be: the skip of a
    pick that found no entry (`Skip.NOT_A_MEMBER` for a daemon whose list is not read yet: the coordinator has no word
    of what it can install). None when an entry is picked."""
    var kind = pick(fleet, service, version, id).kind
    if kind == Pick.ENTRY:
        return Optional[Skip]()
    if kind == Pick.NO_TARGET:
        return Optional[Skip](Skip.NO_TARGET)
    if kind == Pick.NO_BUILD_FOR_HOST:
        return Optional[Skip](Skip.NO_BUILD_FOR_HOST)
    if kind == Pick.INSTALLER_DROPPED:
        return Optional[Skip](Skip.INSTALLER_DROPPED)
    return Optional[Skip](Skip.NOT_A_MEMBER)


def unpicked(fleet: Fleet, service: String, version: Version, id: HostId) -> Bool:
    """Whether the release picked the host nothing by its own choice (no list for its platform, no entry it can
    install, the installer it runs dropped): such a host is not counted, not missing and not failed. A host whose
    list is not read yet is not one."""
    var why = skip(fleet, service, version, id)
    return Bool(why) and why.value() != Skip.NOT_A_MEMBER


def picked(fleet: Fleet, service: String, version: Version, id: HostId) -> Bool:
    """Whether the host `id` is picked an entry for `service` at `version`."""
    return pick(fleet, service, version, id).kind == Pick.ENTRY


struct Ordered(Copyable, Movable):
    """The build an order carries: the package digest, the digest of the release index, and the entry picked."""

    var digest: PackageDigest
    """The package digest."""
    var index_digest: Optional[PackageDigest]
    """The digest of the release index kept with the release, if any."""
    var entry: PickEntry
    """The entry picked."""

    def __init__(out self, var digest: PackageDigest, var index_digest: Optional[PackageDigest], var entry: PickEntry):
        self.digest = digest^
        self.index_digest = index_digest^
        self.entry = entry^


def order_of(fleet: Fleet, service: String, version: Version, id: HostId) -> Optional[Ordered]:
    """What an order of `service` at `version` to the host `id` carries, if the host is picked an entry whose digest is
    a package digest."""
    var found = pick(fleet, service, version, id)
    if found.kind != Pick.ENTRY:
        return Optional[Ordered]()
    var entry = found.entry.take()
    var digest = PackageDigest.parse(entry.digest)
    if not digest:
        return Optional[Ordered]()
    var release = fleet.picks.release(service, version)
    if not release:
        return Optional[Ordered]()
    return Optional[Ordered](Ordered(digest.take(), release.value().index_digest.copy(), entry^))
