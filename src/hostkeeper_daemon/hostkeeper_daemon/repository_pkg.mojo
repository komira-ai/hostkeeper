# =============================================================================
# repository_pkg.mojo -- the steps of a `macos-pkg` entry: the order, activate, remove and drift of the Mac's installer.
# =============================================================================
#
# The port of `Repository::{pkg_ports, with_pkg, pkg_order, version_path, holds_pkg, replaced, activate_pkg, removal_order, kept,
# remove_pkg, drift_pkg}` of crates/hostkeeper-daemon/src/macos_pkg.rs (lines 150 to 420). `stage_pkg` is `repository_stage`'s
# (`PkgFill`, which needs the stage's own fill and sealing).
#
#   * `activate_pkg` activates the version the directory holds, replacing the version `current` names when that one is a
#     `macos-pkg` version too, then enables the daemon's own job when the service is hostkeeper's own, records the drift it
#     repaired, and switches `current`.
#   * `remove_pkg` removes the service: the files of the receipt and of the versions still kept, then clears its record.
#   * `drift_pkg` is what the observer found, with no tool run.
#
# Every step takes the ports from `RepositoryPorts.macos_pkg`; a host that has none raises `Failure(IO_ERROR, NO_MACOS_PKG)`.
#
# Deviations from the Rust:
#   * The steps are free functions over `RepositoryParts[P]` (as `repository_switch`'s are), the installer is built by
#     `pkg_installer` for each step, and a failure of the installer is `Failure.from_pkg`.
#   * `Failure` of the repository installer holds a `Reason` and a text, which is what `io` and `Failure::from` make of the
#     installer's own failures and of `Display`able errors.
# =============================================================================

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_install.host_tools import HostTools
from hostkeeper_install.installer import StageOrder
from hostkeeper_install.macos_activate import Activated, Replaced
from hostkeeper_install.macos_drift import Drift as PkgDrift
from hostkeeper_install.macos_drift import observe
from hostkeeper_install.macos_record import PkgRecord
from hostkeeper_install.macos_order import Bounds, Order as PkgOrder, run_of
from hostkeeper_install.macos_pkg import MacosInstaller
from hostkeeper_install.repository import Drift
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_launchd.label import Label
from hostkeeper_proto.release import Target
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import join

from hostkeeper_daemon._sys import stat_follow
from hostkeeper_daemon.installed import CURRENT, PREVIOUS, linked_version
from hostkeeper_daemon.macos_pkg import MacosPkgPorts, NO_MACOS_PKG
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.repository_parts import RepositoryParts
from hostkeeper_daemon.repository_ports import REMOVE_SECS_WITHOUT_BOUNDS
from hostkeeper_daemon.repository_records import PkgPlacedRecords, placer_of, records_of
from hostkeeper_daemon.target import read as read_target

from libc.path_calls import FileKind


def _io(error: Some[Writable]) -> Failure:
    """The `io_error` failure of an error that is not the installer's."""
    return Failure(Reason.IO_ERROR, String(error))


def pkg_ports[P: DaemonPorts](parts: RepositoryParts[P]) raises Failure -> MacosPkgPorts:
    """The `macos-pkg` installer's ports of the host; `io_error` with `NO_MACOS_PKG` when it has none."""
    if not parts.ports.macos_pkg:
        raise Failure(Reason.IO_ERROR, String(NO_MACOS_PKG))
    return parts.ports.macos_pkg.value().copy()


def pkg_installer[
    P: DaemonPorts
](parts: RepositoryParts[P], ports: MacosPkgPorts) -> MacosInstaller[HostTools, PkgPlacedRecords[P.Files, P.Units]]:
    """The installer over the host's tools and `ports`, its records those of `placed.json` and its lock the installer lock."""
    return MacosInstaller[HostTools, PkgPlacedRecords[P.Files, P.Units]](
        HostTools(),
        ports.host.copy(),
        PkgPlacedRecords[P.Files, P.Units](records_of(parts)),
        parts.ports.lock.copy(),
        ports.signers.copy(),
    )


def pkg_order(service: ServiceName, version: Version, entry: Target) raises Failure -> Tuple[PkgOrder, Sha256Hex]:
    """The order of `entry` for `service` at `version`, and the digest the package must have: `order_invalid` for a digest that is
    no SHA-256, and the installer's own failure for an entry its order refuses."""
    var digest = Sha256Hex.parse(entry.digest)
    if not digest:
        raise Failure(Reason.ORDER_INVALID, "the entry's digest is no SHA-256")
    var stage = StageOrder(service.copy(), version.copy(), digest.value().copy(), Optional[Target](entry.copy()))
    try:
        return (PkgOrder.of(stage), digest.take())
    except failure:
        raise Failure.from_pkg(failure)


def version_path[P: DaemonPorts](parts: RepositoryParts[P], service: ServiceName, version: String) -> String:
    """The directory of `version` of `service` in the packages directory."""
    return join(join(parts.ports.packages_dir, service.as_str()), version)


def holds_pkg(dir: String) raises Failure -> Bool:
    """Whether the version directory `dir` was staged for a `macos-pkg` entry."""
    try:
        var sealed = read_target(dir)
        return Bool(sealed) and sealed.value().installer == Installer.MACOS_PKG.as_str()
    except e:
        raise _io(e)


def replaced[
    P: DaemonPorts
](parts: RepositoryParts[P], service: ServiceName, version: Version) raises Failure -> Optional[Replaced]:
    """The version `current` names, when it is another than `version` and a `macos-pkg` version: its directory and the jobs its
    manifest ran."""
    var current: Optional[String]
    try:
        current = placer_of(parts).current(service.as_str())
    except e:
        raise _io(e)
    if not current or current.value() == version.as_str():
        return Optional[Replaced]()
    var dir = version_path(parts, service, current.value())
    var sealed: Optional[Target]
    try:
        sealed = read_target(dir)
    except e:
        raise _io(e)
    if not sealed or sealed.value().installer != Installer.MACOS_PKG.as_str():
        return Optional[Replaced]()
    var run = List[Label]()
    if sealed.value().manifest:
        try:
            run = run_of(sealed.value().manifest.value())
        except failure:
            raise Failure.from_pkg(failure)
    return Optional[Replaced](Replaced(dir, run^))


def activate_pkg[
    P: DaemonPorts
](parts: RepositoryParts[P], service: ServiceName, version: Version, dir: String, entry: Target) raises Failure:
    """Activates the `macos-pkg` version `dir` holds for `entry`, then switches `current` to `version`. The daemon's own job is
    enabled when the service is hostkeeper's own. A drift the activate repaired is kept for the order's verdict."""
    var ports = pkg_ports(parts)
    var pair = pkg_order(service, version, entry)
    var order = pair[0].copy()
    var from_ = replaced(parts, service, version)
    var installer = pkg_installer(parts, ports)
    var activated: Activated
    try:
        activated = installer.activate(order, dir, from_^)
        if service.as_str() == SELF_SERVICE:
            installer.enable(Label.daemon(), order.bounds.activate)
    except failure:
        raise Failure.from_pkg(failure)
    if activated.drifted:
        parts.repaired.record(service, Drift(activated.drift_version.copy(), Optional[String]()))
    try:
        _ = placer_of(parts).switch_current(service, version)
    except e:
        raise _io(e)


def removal_order[
    P: DaemonPorts
](parts: RepositoryParts[P], service: ServiceName, entry: Target) raises Failure -> Optional[PkgOrder]:
    """The order that removes `service`: none when no record names it; that of `entry` when the entry has a manifest, else one
    that holds the record's identifier and `REMOVE_SECS_WITHOUT_BOUNDS` for each bound."""
    var record: Optional[PkgRecord]
    try:
        record = records_of(parts).load_pkg(service)
    except e:
        raise _io(e)
    if not record:
        return Optional[PkgOrder]()
    var version: Version
    try:
        version = Version.parse(record.value().version)
    except e:
        raise _io(e)
    if entry.manifest:
        return Optional[PkgOrder](pkg_order(service, version, entry)[0].copy())
    var bound = REMOVE_SECS_WITHOUT_BOUNDS
    return Optional[PkgOrder](
        PkgOrder(
            service.copy(),
            version^,
            record.value().identifier.copy(),
            List[Label](),
            Bounds(bound, bound, bound),
            Optional[String](),
        )
    )


def _is_dir(path: String) -> Bool:
    """Whether `path` is a directory, or a link to one."""
    try:
        var found = stat_follow(path)
        return Bool(found) and found.value().kind == FileKind.DIRECTORY
    except:
        return False


def kept[P: DaemonPorts](parts: RepositoryParts[P], service: ServiceName) raises Failure -> List[String]:
    """The version directories of `service` that `current` and `previous` name and that were staged for a `macos-pkg` entry,
    each once, `current`'s first."""
    var named = List[String]()
    var current: Optional[String]
    try:
        current = placer_of(parts).current(service.as_str())
    except e:
        raise _io(e)
    if current:
        named.append(version_path(parts, service, current.value()))
    var previous = linked_version(parts.ports.packages_dir, service, PREVIOUS)
    if previous:
        named.append(version_path(parts, service, previous.value().as_str()))
    var found = List[String]()
    for dir in named:
        var seen = False
        for one in found:
            if one == dir:
                seen = True
        if not seen and _is_dir(dir) and holds_pkg(dir):
            found.append(dir.copy())
    return found^


def remove_pkg[
    P: DaemonPorts
](parts: RepositoryParts[P], service: ServiceName, entry: Target) raises Failure:
    """Removes the `macos-pkg` service: the files of its receipt and of the versions still kept, the directories it created, its
    receipt, then its record. A service with no record is already removed."""
    var ports = pkg_ports(parts)
    var order = removal_order(parts, service, entry)
    if not order:
        return
    var versions = kept(parts, service)
    var installer = pkg_installer(parts, ports)
    try:
        installer.remove(order.value(), versions)
    except failure:
        raise Failure.from_pkg(failure)
    try:
        records_of(parts).clear(service)
    except e:
        raise _io(e)


def drift_pkg[
    P: DaemonPorts
](parts: RepositoryParts[P], service: ServiceName, entry: Target) raises Failure -> Optional[Drift]:
    """The drift of the `macos-pkg` service, as the observer finds it with no tool run: the receipt's version against the
    record's, and the files of the current version that are missing or differ."""
    var ports = pkg_ports(parts)
    var identifier = String()
    if entry.manifest and entry.manifest.value().package:
        identifier = entry.manifest.value().package.value().copy()
    var record: Optional[PkgRecord]
    var current: Optional[String]
    try:
        record = records_of(parts).load_pkg(service)
    except e:
        raise _io(e)
    try:
        current = placer_of(parts).current(service.as_str())
    except e:
        raise _io(e)
    var dir = Optional[String]()
    if current:
        dir = Optional[String](version_path(parts, service, current.value()))
    var seen = ports.seen.take(service.as_str())
    var found: Optional[PkgDrift]
    try:
        found = observe(ports.host, identifier, record, dir, seen)
    except e:
        ports.seen.put(service.as_str(), seen^)
        raise _io(e)
    ports.seen.put(service.as_str(), seen^)
    if not found:
        return Optional[Drift]()
    return Optional[Drift](Drift(found.value().found.copy(), found.value().recorded.copy()))
