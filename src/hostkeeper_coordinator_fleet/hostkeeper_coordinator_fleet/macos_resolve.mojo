# =============================================================================
# macos_resolve.mojo -- where a Mac finds the `.pkg` a release names by version.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/macos_resolve.rs (docs/design/packages-repositories.md section 4.7): a
# `macos-pkg` repository entry, `{installer macos-pkg, repository "komira-testing", packageVersion, digest, bytes, manifest}`, is
# turned into the artifact entry daemons install, with the implicit `coordinator` store as its location and a locator that the
# coordinator serves from the repository's origin.
#
# The resolution is pure: a function of the entry, the service, the platform and what the registry holds (`Source`, one per
# channel of a repository whose descriptor has a `macos-pkg` format). It reads no network and no file. The daemon, its
# `stores.toml` and the MDM change nothing: it fetches from the coordinator, checks the size and SHA-256 the release names (the
# pin) and the package's signature against its signers, as for an entry with explicit locations. The repository is trusted for
# where the file is, never for its bytes.
#
# An entry that does not resolve (a channel no repository holds, a repository with no macOS format, a platform it does not
# build for, a private repository) is left out of the release the picks read, so the host is picked no entry
# (`no_build_for_host`); the release the coordinator stored is as CI sent it.
#
# Differences from the Rust: `resolved` answers a release by value, and none when the release names no `.pkg` by version (the
# caller keeps the release it holds), where the Rust returns the same `Arc`.
# =============================================================================

from hostkeeper_proto.release import Location, Target, TargetList
from hostkeeper_release.descriptor import MacosPkg, check_descriptor
from hostkeeper_release.installer import Installer
from hostkeeper_release.registry import channels, is_private

from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.repositories import Registry

from hostkeeper_decide.consts import COORDINATOR_STORE

from hostkeeper_coordinator_fleet.releases import release_of, targets_of

comptime PKG: StaticString = "pkg"
"""The directory of the macOS format in a locator the coordinator serves: the segment after the repository's name,
`repositories/<name>/pkg/<dir>/<version>/<file>`."""


struct Source(Copyable, Equatable, Movable):
    """What the coordinator knows of where a channel's macOS installers are."""

    var repository: String
    """The repository's name."""
    var platforms: List[String]
    """The platforms the installers are built for."""
    var packages: OrderedMap[String]
    """The package names whose installers are in a directory of another name."""

    def __init__(out self, repository: String, var platforms: List[String], var packages: OrderedMap[String]):
        self.repository = repository.copy()
        self.platforms = platforms^
        self.packages = packages^

    def dir(self, package: String) -> String:
        """The directory of `package`'s installers."""
        var found = self.packages.get(package)
        if found:
            return found.take()
        return package.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.repository == other.repository
            and self.platforms == other.platforms
            and self.packages == other.packages
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def sources_of(registry: Registry) -> OrderedMap[Source]:
    """The macOS source of each channel (`<name>-<suite>`) of the public repositories of `registry` whose descriptor has a
    `macos-pkg` format."""
    var sources = OrderedMap[Source]()
    var held = registry.listed()
    for i in range(len(held)):
        var repository = held[i].repository.copy()
        if is_private(repository):
            continue
        var mac = Optional[MacosPkg]()
        try:
            mac = check_descriptor(repository.descriptor.copy()).macos_pkg.copy()
        except:
            pass  # A descriptor that does not read names no macOS format.
        if not mac:
            continue
        var found = mac.value().copy()
        var packages = OrderedMap[String]()
        for item in found.packages.items():
            _ = packages.insert(item.key, item.value)
        var names = channels(repository)
        for j in range(len(names)):
            _ = sources.insert(names[j], Source(repository.name, found.platforms.copy(), packages.copy()))
    return sources^


def is_named(entry: Target) -> Bool:
    """Whether `entry` is the named-version form of a Mac's entry: installer `macos-pkg` with a `repository`."""
    return entry.installer == Installer.MACOS_PKG.as_str() and Bool(entry.repository)


def has_named(release: Kept) -> Bool:
    """Whether `release` has a named-version entry of a Mac in any platform's list."""
    var lists = targets_of(release)
    for i in range(len(lists)):
        for j in range(len(lists[i].list.entries)):
            if is_named(lists[i].list.entries[j]):
                return True
    return False


def resolve(entry: Target, service: String, platform: String, sources: OrderedMap[Source]) -> Optional[Target]:
    """The artifact entry `entry` of `service` resolves to for `platform`: the same digest, size and manifest, no attestation,
    one location in the coordinator's store. None when the entry's channel has no source, the source does not build for
    `platform`, or the entry names no version."""
    if not entry.repository:
        return Optional[Target]()
    var found = sources.get(entry.repository.value())
    if not found:
        return Optional[Target]()
    var source = found.take()
    var builds = False
    for i in range(len(source.platforms)):
        if source.platforms[i] == platform:
            builds = True
    if not builds or not entry.package_version:
        return Optional[Target]()
    var version = entry.package_version.value()
    var file = String(service, "-", version, "-", platform, ".pkg")
    var locator = String("repositories/", source.repository, "/", PKG, "/", source.dir(service), "/", version, "/", file)
    var locations = List[Location]()
    locations.append(Location(String(COORDINATOR_STORE), locator^))
    var out = entry.copy()
    out.repository = Optional[String]()
    out.package_version = Optional[String]()
    out.locations = locations^
    return Optional[Target](out^)


def resolved(service: String, release: Kept, sources: OrderedMap[Source]) -> Optional[Kept]:
    """`release` of `service` as the picks read it: each named-version entry of a platform's list resolved by `resolve`, or
    left out when it does not resolve. None when the release has no such entry: the release as it is stands."""
    if not has_named(release):
        return Optional[Kept]()
    var targets = Dict[String, TargetList]()
    var lists = targets_of(release)
    for i in range(len(lists)):
        var entries = List[Target]()
        for j in range(len(lists[i].list.entries)):
            var entry = lists[i].list.entries[j].copy()
            if is_named(entry):
                var made = resolve(entry, service, lists[i].platform, sources)
                if made:
                    entries.append(made.take())
            else:
                entries.append(entry^)
        targets[lists[i].platform] = TargetList(entries^)
    var index = release.index_digest.copy()
    return Optional[Kept](release_of(targets, index^))
