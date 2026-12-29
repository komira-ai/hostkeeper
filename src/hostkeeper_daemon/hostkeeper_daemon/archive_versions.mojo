# =============================================================================
# archive_versions.mojo -- the archive version a native service left as `previous` (docs/design/packages-native.md, section
# 10.7): at its start, after the boot pass, the daemon deletes the version directory of a service it runs natively whose
# `previous` link names a version with no `target.json`, a `hostkeeper-archive` version the move left (the move's rollback is
# gone: no archive version is activatable), and nothing else.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/archive_versions.rs.
#
# A service is swept only when everything says the move is over:
#
#   * `placed.json` records a native installer for it (`Installer.is_native`), with no `pending` install, and holds no
#     tombstone for it;
#   * no order holds its lock, and its step record is absent or ended, with no `activate` of its package still pending
#     (hostkeeper's own package, whose `current` names its native version only once its new binary confirmed it);
#   * `current` names a version with a `target.json` and `previous` a different one, a directory with none.
#
# The `previous` link is removed first, so that no link names a version that is being deleted, and then the version's directory
# and seal (`hostkeeper_steps.prune.delete_version`). A crash in between leaves a version no link names, which the next
# confirmed switch's prune deletes; a crash inside the deletion leaves a `.stage-prune-*` directory or a seal with no tree, which
# the sweep of leftovers before the boot pass removes at the next start. A deletion that fails is an alert, and the start goes
# on.
#
# Deviations from the Rust:
#   * `sweep` takes the narrow pieces the Rust reads from `Ctx` (the placer, the store seam, the locks, the directories and the
#     alert sink) and not the `Ctx`, which this module is below (API_core D2); `Ctx.archive_sweep()` builds them.
#   * The step record is read through a `RecordStore` of the service's state directory with the store seam applied, as
#     `Ctx.store()` makes it, but without the shared `RecordLock` of the context: the sweep runs at start, before any order, and
#     only reads.
#   * `deleted` is `Optional[String]` (none = the Rust `Ok(())`, `Some(why)` = `Err(why)`).
#   * The Rust `&` and `|` of the quiet and archive tests evaluate every operand; here `and` short-circuits, which changes
#     nothing observable (each operand is a read).
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_placed.error import PlacedError
from hostkeeper_placed.fs import Fs
from hostkeeper_placed.placer import Placer
from hostkeeper_placed.store import PlacedRecord
from hostkeeper_placed.unit_control import UnitControl
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import IoError, fsync_dir, join, unlink
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.prune import delete_version
from hostkeeper_steps.record import Loaded
from hostkeeper_steps.record_store import RecordStore

from hostkeeper_daemon._sys import stat_follow
from hostkeeper_daemon.alerts import ALERT_START, AlertSink, alert_line
from hostkeeper_daemon.checks import finished_of
from hostkeeper_daemon.installed import CURRENT, PREVIOUS, linked_version, service_dirs
from hostkeeper_daemon.locks import ServiceLocks
from hostkeeper_daemon.ports import Dirs, StoreSeam
from hostkeeper_daemon.target import read


struct ArchiveVersion(Copyable, Equatable, Movable):
    """One archive version the start swept, and how it went."""

    var service: ServiceName
    """The service whose `previous` it was."""
    var version: Version
    """The version."""
    var deleted: Optional[String]
    """None once the link and the directory are gone, else what failed."""

    def __init__(out self, var service: ServiceName, var version: Version, var deleted: Optional[String]):
        self.service = service^
        self.version = version^
        self.deleted = deleted^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.service == other.service
            and self.version == other.version
            and self.deleted == other.deleted
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def sweep[
    F: Fs, U: UnitControl
](
    placer: Placer[F, U], stores: StoreSeam, locks: ServiceLocks, dirs: Dirs, alerts: AlertSink
) -> List[ArchiveVersion]:
    """Deletes the archive version `previous` of each native service that is quiet (the header). Each version found is in the
    result with how its deletion went; one that failed is also the alert `ALERT_START`. A `placed.json` or a package directory
    that cannot be read is an alert and nothing is swept."""
    var swept = List[ArchiveVersion]()
    var record: PlacedRecord
    try:
        record = placer.store().load()
    except e:
        alerts.emit(
            alert_line(ALERT_START, "placed.json cannot be read, so no archive version is deleted: " + String(e))
        )
        return swept^
    var services: List[ServiceName]
    try:
        services = service_dirs(dirs.packages)
    except e:
        alerts.emit(
            alert_line(
                ALERT_START,
                "the package directory cannot be listed, so no archive version is deleted: " + String(e),
            )
        )
        return swept^
    for service in services:
        var version = _archive_previous(stores, locks, dirs, record, service)
        if not version:
            continue
        var found = version.take()
        var deleted = Optional[String]()
        try:
            _delete(join(dirs.packages, service.as_str()), found)
        except e:
            var why = String(e)
            alerts.emit(
                alert_line(
                    ALERT_START,
                    "service=" + String(service) + ": the archive version " + String(found) + " was not deleted: " + why,
                )
            )
            deleted = Optional[String](why^)
        swept.append(ArchiveVersion(service.copy(), found^, deleted^))
    return swept^


def _is_native(record: PlacedRecord, service: ServiceName) -> Bool:
    """Whether `placed.json` records a native installer for `service`, with no pending install and no tombstone."""
    var entry = record.installed_entry(service.as_str())
    if not entry:
        return False
    var native = False
    try:
        native = Installer.parse(entry.value().installer).is_native()
    except:
        native = False
    if not native:
        return False
    if entry.value().pending:
        return False
    return not Bool(record.tombstone(service.as_str()))


def _has_target(dir: String) -> Bool:
    """Whether `dir` holds a readable `target.json` that names an entry (the Rust `matches!(read, Ok(Some(_)))`)."""
    try:
        return Bool(read(dir))
    except:
        return False


def _has_no_target(dir: String) -> Bool:
    """Whether `dir` is read and holds no `target.json` (the Rust `matches!(read, Ok(None))`); an unreadable one is not."""
    try:
        return not Bool(read(dir))
    except:
        return False


def _is_dir(path: String) -> Bool:
    """Whether `path` is a directory, a link followed (`Path::is_dir`)."""
    try:
        var meta = stat_follow(path)
        return Bool(meta) and meta.value().kind == FileKind.DIRECTORY
    except:
        return False


def _archive_previous(
    stores: StoreSeam, locks: ServiceLocks, dirs: Dirs, record: PlacedRecord, service: ServiceName
) -> Optional[Version]:
    """The archive version `previous` names for `service`, when the service is quiet and runs natively (the header); none
    otherwise."""
    if not _is_native(record, service):
        return Optional[Version]()
    if Bool(locks.holder(service)):
        return Optional[Version]()
    if not _record_ended(stores, dirs, service):
        return Optional[Version]()
    var current = linked_version(dirs.packages, service, CURRENT)
    if not current:
        return Optional[Version]()
    var previous = linked_version(dirs.packages, service, PREVIOUS)
    if not previous:
        return Optional[Version]()
    var base = join(dirs.packages, service.as_str())
    var current_dir = join(base, current.value().as_str())
    var previous_dir = join(base, previous.value().as_str())
    if not _has_target(current_dir):
        return Optional[Version]()
    if not (_is_dir(previous_dir) and _has_no_target(previous_dir)):
        return Optional[Version]()
    if previous.value() == current.value():
        return Optional[Version]()
    return previous^


def _record_ended(stores: StoreSeam, dirs: Dirs, service: ServiceName) -> Bool:
    """Whether the step record of `service` is absent, or ended with no `activate` of its package pending."""
    var store = stores.apply(service, RecordStore(join(dirs.state, service.as_str())))
    try:
        var loaded = store.load()
        if loaded.kind == Loaded.ABSENT:
            return True
        if loaded.kind == Loaded.CURRENT:
            var rec = loaded.record.value().copy()
            if not Bool(finished_of(rec)):
                return False
            return not Bool(rec.progress.activate)
        return False
    except:
        return False


def _delete(service_dir: String, version: Version) raises IoError:
    """The `previous` link of the service in `service_dir` removed, then the directory and seal of `version`."""
    unlink(join(service_dir, PREVIOUS))
    fsync_dir(service_dir)
    delete_version(Layout.package(service_dir), version.as_str())
