# =============================================================================
# repository_switch.mojo -- the switch of a repository version: activate, put back, remove and read the drift.
# =============================================================================
#
# The port of the switch half of crates/hostkeeper-daemon/src/repository.rs (`Repository::{with, activate_version,
# activate_installed, put_back, activate, back, remove, drift, take_repaired}`): the installer's `activate` of a version from its
# own copy of the index and the package, then `current` switched to it; the previous version activated again for a rollback, or
# for a first install the `run` units stopped and the package removed; the installer's `remove`; the drift of the heartbeat.
#
# Deviations from the Rust:
#   * The methods of `Repository` are free functions over `RepositoryParts`; `repository.Repository` forwards to them.
#   * `Repository::with(backend, service, step)`, whose `step` is a closure over the installer, is `installer_of(parts,
#     service)`, which returns the `RepositoryInstaller` (`PartsInstaller`) for the caller to call a step on. Its ports are the
#     daemon's: `LauncherTools` sharing the daemon's run counter, `PlacedRecords`, the installer lock, a snapshot of the
#     entries, `ClockPause`, and the mirror of the ports. `order_of` is `Repository::order`; the one backend there is is `Apt`.
#   * `BackTo` is the Rust `previous: Option<(&Version, &Path, &Target)>` of `back`: the version, its directory and its sealed
#     entry. It is defined here, where `back` takes it, and `repository` re-exports it.
#   * `place::names` is `_service_of` and `_version_of`, which raise the `SwitchError` of the Rust `map_err(SwitchError::Failed)`.
#   * The `macos-pkg` steps (`activate_pkg`, `remove_pkg`, `drift_pkg`) are `repository_pkg`'s: on a host with no `macos-pkg` ports
#     they raise `Failure(IO_ERROR, NO_MACOS_PKG)`.
#   * `Repository::put_back` reads `TakenAway` from `hostkeeper_placed.archive`; the Rust `PoisonError` handling of `repaired`
#     is not needed (`Repaired` is a handle over a `SpinMutex`, which does not poison).
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_install.apt import Apt
from hostkeeper_install.repository import Drift, Order
from hostkeeper_install.repository_installer import RepositoryInstaller
from hostkeeper_install.repository_launcher import LauncherTools
from hostkeeper_install.repository_loaded import check_units
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_install.repository_stage import TREE
from hostkeeper_placed.archive import (
    TakenAway,
    forget_archive_paths,
    restore_archive_links,
    take_away_archive_paths,
)
from hostkeeper_placed.error import PlacedError
from hostkeeper_proto.release import Target
from hostkeeper_steps._sys import join
from hostkeeper_steps.order import UpdateOrder
from hostkeeper_steps.switch import SwitchError

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.fetch_seam import NoFetch
from hostkeeper_daemon.mirror import CoordinatorMirror
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.repository_parts import RepositoryParts
from hostkeeper_daemon.repository_ports import (
    ClockPause,
    DRIFT_QUERY_SECS,
    REMOVE_SECS_WITHOUT_BOUNDS,
    parent_path,
)
from hostkeeper_daemon.repository_pkg import activate_pkg, drift_pkg, remove_pkg
from hostkeeper_daemon.repository_records import PlacedRecords, placer_of, records_of
from hostkeeper_daemon.repository_verdict import (
    Native,
    backend_of_entry,
    native_of_entry,
    no_backend,
    switch_error,
)

comptime PartsInstaller[P: DaemonPorts] = RepositoryInstaller[
    LauncherTools[P.Launcher],
    PlacedRecords[P.Files, P.Units],
    ClockPause[P.Clock, AlertSink],
    CoordinatorMirror[NoFetch],
]
"""The repository installer with the daemon's ports, for one service."""


struct BackTo(Copyable, Movable):
    """The previous version a rollback puts back: its version, its sealed directory and the entry that directory holds."""

    var version: Version
    """The previous version."""
    var dir: String
    """Its sealed version directory."""
    var sealed: Target
    """The entry its `target.json` holds."""

    def __init__(out self, var version: Version, var dir: String, var sealed: Target):
        self.version = version^
        self.dir = dir^
        self.sealed = sealed^


def installer_of[P: DaemonPorts](parts: RepositoryParts[P], service: ServiceName) -> PartsInstaller[P]:
    """The repository installer of `service` with the daemon's ports: its tools run through the step launcher as transient
    units of the service, numbered by the daemon's one counter; the entries are a snapshot taken now; a wait for the package
    manager's lock sleeps on the daemon's clock and is said in the log."""
    var tools = LauncherTools[P.Launcher].sharing(parts.launcher.copy(), service.as_str(), parts.tool_runs.copy())
    var pause = ClockPause[P.Clock, AlertSink](parts.clock.copy(), parts.log.copy(), service.as_str())
    return PartsInstaller[P](
        tools^,
        records_of(parts),
        parts.ports.lock.copy(),
        parts.ports.repositories.snapshot(),
        parts.ports.dirs.copy(),
        pause^,
        parts.ports.lock_wait_secs,
        parts.ports.mirror.copy(),
    )


def order_of[
    P: DaemonPorts
](parts: RepositoryParts[P], service: ServiceName, version: Version, entry: Target) raises Failure -> Order:
    """The order of `entry` for `service` at `version`."""
    return Order.from_entry(Apt(), service, version, entry, parts.max_package_bytes)


def _service_of(order: UpdateOrder) raises SwitchError -> ServiceName:
    """The service of `order`, in its grammar."""
    try:
        return ServiceName.parse(order.service)
    except e:
        raise SwitchError.failed(String(e))


def _version_of(order: UpdateOrder) raises SwitchError -> Version:
    """The target of `order`, in its grammar."""
    try:
        return Version.parse(order.target_version)
    except e:
        raise SwitchError.failed(String(e))


def _is_pkg(entry: Target) -> Bool:
    """Whether `entry` is a `macos-pkg` entry."""
    var native = native_of_entry(entry)
    return Bool(native) and native.value().kind == Native.MACOS_PKG


def _archive(error: PlacedError) -> Failure:
    """The failure of the paths an archive version of the service placed."""
    return Failure(Reason.IO_ERROR, "the paths of the archive version: " + String(error))


def _put_back[P: DaemonPorts](parts: RepositoryParts[P], taken: TakenAway, failure: Failure) -> Failure:
    """`failure`, the installer's `activate` that failed or deferred after `taken` was taken away, once the links `taken` removed
    are put back: with no native version installed, the archive's unit is still the one systemd starts the service by. A
    put-back that fails is said in the failure's detail; its reason stays the installer's."""
    try:
        _ = restore_archive_links(placer_of(parts), taken)
        return failure.copy()
    except e:
        return Failure(
            failure.reason(),
            failure.detail() + "; the archive's links were not put back: " + String(e),
        )


def activate_installed[
    P: DaemonPorts
](
    parts: RepositoryParts[P], service: ServiceName, version: Version, dir: String, entry: Target
) raises Failure:
    """The installer's `activate` of the version `dir` holds for `entry`, then `current` switched to `version`, with the
    installer's failure as it is: what the new binary of hostkeeper's own update runs after it confirmed itself. A version staged
    for an installer with no backend here, and a `current` that cannot be switched, are `io_error`: nothing of the package said
    so.

    A service an archive version of an earlier release placed paths for (the move, docs/design/packages-native.md section 10.6)
    has them taken away first, and systemd reloaded; after the installer's `activate`, each unit the archive placed that the
    package installs must be loaded from the package's own file (`check_units`: `unit_not_loaded` otherwise), and only then are
    the paths dropped from `placed.json`, so a failed or deferred `activate` takes them away and checks again on its next try.
    An installer's `activate` that fails or defers puts the links it removed back first (`_put_back`). A failure of the removal
    or of the record is `io_error`."""
    if _is_pkg(entry):
        activate_pkg(parts, service, version, dir, entry)
        return
    if not backend_of_entry(entry):
        raise Failure(
            Reason.IO_ERROR,
            version.as_str()
            + " of "
            + service.as_str()
            + " was staged for the installer "
            + debug_str(entry.installer)
            + ", which has no backend here",
        )
    var order = order_of(parts, service, version, entry)
    var placer = placer_of(parts)
    var taken: TakenAway
    try:
        taken = take_away_archive_paths(placer, service.as_str())
    except e:
        raise _archive(e)
    var installer = installer_of(parts, service)
    var activated: Optional[Drift]
    try:
        activated = installer.activate(order, dir).drift.copy()
    except failure:
        raise _put_back(parts, taken, failure)
    if activated:
        parts.repaired.record(service, activated.value())
    if len(taken.units) > 0:
        var tools = LauncherTools[P.Launcher].sharing(parts.launcher.copy(), service.as_str(), parts.tool_runs.copy())
        check_units(tools, join(dir, TREE), taken.units, DRIFT_QUERY_SECS)
    try:
        _ = forget_archive_paths(placer, service.as_str())
    except e:
        raise _archive(e)
    try:
        _ = placer.switch_current(service, version)
    except e:
        raise Failure(Reason.IO_ERROR, String(e))


def activate_version[
    P: DaemonPorts
](
    parts: RepositoryParts[P], service: ServiceName, version: Version, dir: String, entry: Target
) raises SwitchError:
    """The installer's `activate` of the version `dir` holds for `entry`, then `current` switched to `version`: the switch of a
    hooked order, and step 11 of a force."""
    try:
        activate_installed(parts, service, version, dir, entry)
    except failure:
        raise switch_error(failure)


def activate[P: DaemonPorts](parts: RepositoryParts[P], order: UpdateOrder, entry: Target) raises SwitchError:
    """The switch before `cutover` of `order`, whose version directory holds `entry`."""
    var service = _service_of(order)
    var version = _version_of(order)
    activate_version(parts, service, version, order.staged.dir(), entry)


def remove[P: DaemonPorts](parts: RepositoryParts[P], service: ServiceName, entry: Target) raises Failure:
    """The installer's `remove` of `service`, installed from `entry`, within its `remove_secs`."""
    if _is_pkg(entry):
        remove_pkg(parts, service, entry)
        return
    var remove_secs = REMOVE_SECS_WITHOUT_BOUNDS
    if entry.manifest and entry.manifest.value().installer_bounds:
        remove_secs = entry.manifest.value().installer_bounds.value().remove_secs
    if not backend_of_entry(entry):
        raise Failure(Reason.ORDER_INVALID, no_backend(entry.installer))
    var installer = installer_of(parts, service)
    _ = installer.remove(service, remove_secs)


def back[
    P: DaemonPorts
](parts: RepositoryParts[P], order: UpdateOrder, entry: Target, previous: Optional[BackTo]) raises SwitchError:
    """The switch before `rollback` of `order`: the previous version activated again from its sealed directory, which holds
    `previous`; or, for a first install (`previous` none), the `run` units of `entry` stopped and the package removed, then
    `current` when it names the target."""
    var service = _service_of(order)
    var version = _version_of(order)
    if previous:
        activate_version(parts, service, previous.value().version, previous.value().dir, previous.value().sealed)
        return
    if entry.manifest:
        for unit in entry.manifest.value().run:
            try:
                parts.units.stop_unit(unit)
            except e:
                raise SwitchError.failed(String(e))
    if not native_of_entry(entry):
        raise SwitchError.failed(no_backend(entry.installer))
    try:
        remove(parts, service, entry)
    except failure:
        raise switch_error(failure)
    var placer = placer_of(parts)
    var named: Optional[String]
    try:
        named = placer.current(service.as_str())
    except e:
        raise SwitchError.failed(String(e))
    if not named or named.value() != version.as_str():
        return
    var current = placer.roots().packages().current(service.as_str())
    try:
        parts.fs.remove_file(current)
        parts.fs.sync_dir(parent_path(current))
    except e:
        raise SwitchError.failed(String(e))


def drift[
    P: DaemonPorts
](parts: RepositoryParts[P], service: ServiceName, entry: Target) raises Failure -> Optional[Drift]:
    """The drift of `service`, whose `current` version holds `entry`, at this heartbeat: `None` when there is none, or when the
    installed version cannot be read."""
    if _is_pkg(entry):
        return drift_pkg(parts, service, entry)
    if not backend_of_entry(entry):
        raise Failure(Reason.ORDER_INVALID, no_backend(entry.installer))
    var package = String()
    if entry.manifest and entry.manifest.value().package:
        package = entry.manifest.value().package.value().copy()
    var installer = installer_of(parts, service)
    return installer.drift(service, package, DRIFT_QUERY_SECS)


def take_repaired[P: DaemonPorts](parts: RepositoryParts[P], service: ServiceName) -> Optional[Drift]:
    """The drift the last `activate` of `service` repaired, taken: the update that ran it ends `Succeeded` with the reason
    `drift_repaired`."""
    return parts.repaired.take(service)
