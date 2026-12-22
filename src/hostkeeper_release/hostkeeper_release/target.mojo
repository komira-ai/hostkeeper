# =============================================================================
# target.mojo -- what the coordinator checks of the targets of a `SetDesired`.
# =============================================================================
#
# The port of crates/hostkeeper-release/src/target.rs: the platforms, each
# list, and each entry with its manifest by the rules that need no host and no
# knowledge of the entry's installer.
#
# An entry is a repository entry when its `repository` is set and an artifact
# entry when it is not; its kind is told by that field alone, never by the
# installer's name. A native entry is a repository entry, or an artifact entry
# whose installer is native. The service `hostkeeper` is set with one native
# entry per list.
#
# Platforms are checked in the order of their spellings and entries in list
# order, so a set that breaks several rules is always refused for the same one.
# =============================================================================

from hostkeeper_config import Platform, ServiceName
from hostkeeper_proto.release import Blob, Location, Target, TargetList
from hostkeeper_release._sort import sorted_strings
from proto_codec import encode_proto

from hostkeeper_release.grammar import (
    check_locator,
    is_installer_name,
    is_package_name,
    is_package_version,
    is_repository_name,
    is_sha256,
    is_store_name,
)
from hostkeeper_release.installer import Installer
from hostkeeper_release.limits import (
    MAX_ATTESTATION_BYTES,
    MAX_ENTRIES,
    MAX_ENTRY_BYTES,
    MAX_LOCATIONS,
    MAX_LOCATOR_BYTES_PER_ENTRY,
)
from hostkeeper_release.manifest import check_hook_of, check_manifest
from hostkeeper_release.target_error import EntryError, TargetError

comptime SELF_SERVICE = "hostkeeper"
"""The service hostkeeper updates itself as: its release is, per platform, one native entry."""


def is_repository_entry(entry: Target) -> Bool:
    """Whether `entry` is a repository entry: its `repository` is set, whatever
    it holds and whatever its installer."""
    return Bool(entry.repository)


def _installer_of(entry: Target) -> Optional[Installer]:
    """The installer `entry` names, when this package knows it."""
    try:
        return Optional[Installer](Installer.parse(entry.installer))
    except e:
        return None


def _is_installer(entry: Target, installer: Installer) -> Bool:
    var known = _installer_of(entry)
    return Bool(known) and known.value() == installer


def is_native_entry(entry: Target) -> Bool:
    """Whether `entry` is a native entry: a repository entry, or an entry whose
    installer is native by its exact spelling."""
    if is_repository_entry(entry):
        return True
    var known = _installer_of(entry)
    return Bool(known) and known.value().is_native()


def check_targets(
    service: ServiceName, targets: Dict[String, TargetList]
) raises TargetError:
    """Checks the targets of a set for `service`: at least one platform, each
    key a platform, each list 1 to 8 entries with no installer twice, every
    entry by `check_entry`, and for the service `hostkeeper` each list one
    native entry. Keys are judged in the order of their spellings."""
    var keys = List[String]()
    for item in targets.items():
        keys.append(item.key)
    keys = sorted_strings(keys)
    var platforms = List[Platform]()
    for key in keys:
        try:
            platforms.append(Platform.parse(key))
        except e:
            raise TargetError.unknown_platform(e)
    if len(platforms) == 0:
        raise TargetError.no_platform()
    for i in range(len(platforms)):
        var list = targets.get(keys[i]).value().copy()
        _check_list(service, platforms[i], list.entries)


def _check_list(
    service: ServiceName, platform: Platform, entries: List[Target]
) raises TargetError:
    var count = len(entries)
    if count < 1 or count > MAX_ENTRIES:
        raise TargetError.entries(platform, count)
    for at in range(count):
        try:
            check_entry(service, platform, entries[at])
        except e:
            raise TargetError.entry_(platform, at, e)
        for before in range(at):
            if entries[before].installer == entries[at].installer:
                raise TargetError.duplicate_installer(platform, entries[at].installer)
    if service.as_str() == SELF_SERVICE and not _is_self_list(entries):
        raise TargetError.self_list(platform)


def _is_self_list(entries: List[Target]) -> Bool:
    """Whether `entries` are one native entry and no entry after it."""
    return len(entries) == 1 and is_native_entry(entries[0])


def check_entry(
    service: ServiceName, platform: Platform, entry: Target
) raises EntryError:
    """Checks one entry: at most 24 KiB encoded and its installer's name; then
    a repository entry by its own rules, and an artifact entry by no
    `package_version`, the artifact's digest, size and 1 to 8 locations, an
    attestation of 1 byte to 1 MiB with its digest and 1 to 8 locations (none
    on a `macos-pkg` entry), every location's store and locator, at most 2 KiB
    of locators in all, and its manifest."""
    var bytes = MAX_ENTRY_BYTES + 1
    try:
        bytes = len(encode_proto(entry))
    except:
        pass
    if bytes > MAX_ENTRY_BYTES:
        raise EntryError.too_large(bytes)
    if not is_installer_name(entry.installer):
        raise EntryError.installer_(entry.installer)
    if is_repository_entry(entry):
        _check_repository_entry(service, platform, entry)
        return
    if entry.package_version:
        raise EntryError.version_without_repository()
    _digest("artifact", entry.digest)
    if entry.bytes == 0:
        raise EntryError.zero_bytes()
    _locations("artifact", entry.locations)
    var total = 0
    for location in entry.locations:
        total += len(location.locator.as_bytes())
    if _is_installer(entry, Installer.MACOS_PKG):
        if entry.attestation:
            raise EntryError.macos_pkg_attestation()
    else:
        if not entry.attestation:
            raise EntryError.no_attestation()
        var attestation = entry.attestation.value().copy()
        _check_attestation(attestation)
        for location in attestation.locations:
            total += len(location.locator.as_bytes())
    if total > MAX_LOCATOR_BYTES_PER_ENTRY:
        raise EntryError.locator_bytes(total)
    _check_manifest(service, platform, entry)


def _check_manifest(
    service: ServiceName, platform: Platform, entry: Target
) raises EntryError:
    """Checks the manifest of `entry`, present, by `check_manifest` and then by
    `check_hook_of` for the entry's installer."""
    if not entry.manifest:
        raise EntryError.no_manifest()
    var manifest = entry.manifest.value().copy()
    try:
        check_manifest(service, platform, manifest)
        check_hook_of(is_native_entry(entry), manifest)
    except e:
        raise EntryError.manifest_(e)


def _check_repository_entry(
    service: ServiceName, platform: Platform, entry: Target
) raises EntryError:
    """Checks a repository entry past its size and its installer's name, in
    this order: its `repository`; its `package_version`, present and of its
    grammar; no location, no attestation and `bytes` 0 (a `macos-pkg` entry
    names `bytes` instead: required); the pin; a manifest whose `package` is
    present and of its grammar; and that manifest."""
    var repository = entry.repository.value().copy() if entry.repository else String()
    if not is_repository_name(repository):
        raise EntryError.repository_(repository)
    if not entry.package_version:
        raise EntryError.no_package_version()
    var version = entry.package_version.value().copy()
    if not is_package_version(version):
        raise EntryError.package_version(version)
    var sized = _is_installer(entry, Installer.MACOS_PKG)
    if len(entry.locations) != 0:
        raise EntryError.artifact_field("locations")
    if entry.bytes != 0 and not sized:
        raise EntryError.artifact_field("bytes")
    if entry.attestation:
        raise EntryError.artifact_field("attestation")
    if sized and entry.bytes == 0:
        raise EntryError.no_bytes()
    _digest("package", entry.digest)
    if not entry.manifest:
        raise EntryError.no_manifest()
    if not entry.manifest.value().package:
        raise EntryError.no_package()
    var package = entry.manifest.value().package.value().copy()
    if not is_package_name(package):
        raise EntryError.package_(package)
    _check_manifest(service, platform, entry)


def _check_attestation(attestation: Blob) raises EntryError:
    _digest("attestation", attestation.digest)
    if attestation.bytes < 1 or attestation.bytes > MAX_ATTESTATION_BYTES:
        raise EntryError.attestation_bytes(attestation.bytes)
    _locations("attestation", attestation.locations)


def _digest(of: String, digest: String) raises EntryError:
    if not is_sha256(digest):
        raise EntryError.digest_(of, digest)


def _locations(of: String, locations: List[Location]) raises EntryError:
    var count = len(locations)
    if count < 1 or count > MAX_LOCATIONS:
        raise EntryError.locations(of, count)
    for location in locations:
        if not is_store_name(location.store):
            raise EntryError.store_(location.store)
        try:
            check_locator(location.locator)
        except e:
            raise EntryError.locator_(location.locator, e)
