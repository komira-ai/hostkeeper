# =============================================================================
# repository_records.mojo -- the services' `installed` entries of `placed.json`, as the repository installer reads and writes
# them.
# =============================================================================
#
# The port of `PlacedRecords`, `package_record` and `Repository::{records, placer, unpend}` of
# crates/hostkeeper-daemon/src/repository.rs: the `Records` port of the repository installer over `placed.json`. The placed lock
# is taken for each write alone, never across a tool's run.
#
# Deviations from the Rust:
#   * `PlacedRecords` holds the `Placer` itself (the Rust holds the roots, the filesystem and the units and makes a `Placer`
#     for each use): `Placer.new(roots, fs, units)` is the same value, and the placer is what every method needs.
#   * `change(|installed| ...)` is three private steps, `save`, `clear` and `unpend`, each taking the placed lock, reading the
#     record, changing it and writing it back: Mojo has no closure over the entries. The entries are changed through
#     `PlacedRecord`'s methods; `clear` rebuilds the record without the service's entry (`_without`), keeping the schema, every
#     other entry, the tombstones and the keys of a newer writer.
#   * `unpend` (a method of `Repository` in Rust) is a method of `PlacedRecords`, which is where the Rust reads the record
#     (`records.placer().store()`, `records.change`); `Repository.unpend` forwards to it.
#   * `records_of` and `placer_of` are the Rust `Repository::records` and `Repository::placer` over `RepositoryParts`.
#   * `record_error(error: impl Display)` is `RecordError(String(error))`.
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_install.repository_record import PackageRecord, RecordError, Records
from hostkeeper_placed.fs import Fs
from hostkeeper_placed.lock import PlacedLock
from hostkeeper_placed.placer import Placer
from hostkeeper_placed.store import InstalledEntry, PlacedRecord
from hostkeeper_placed.unit_control import UnitControl

from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.repository_parts import RepositoryParts


def package_record(entry: InstalledEntry) -> Optional[PackageRecord]:
    """The package record an `installed` entry holds; `None` for an entry that names no package, no version or no repository."""
    if not entry.package or not entry.version or not entry.repository:
        return None
    return Optional[PackageRecord](
        PackageRecord(
            entry.installer,
            entry.package.value(),
            entry.version.value(),
            entry.repository.value(),
            entry.links,
            entry.pending,
        )
    )


def _without(record: PlacedRecord, service: String) -> PlacedRecord:
    """`record` with the `installed` entry of `service` taken out and everything else as it was."""
    var next = PlacedRecord()
    next.schema = record.schema
    for name in record.installed_services():
        if name != service:
            var entry = record.installed_entry(name)
            if entry:
                next.put_installed(name, entry.take())
    for name in record.tombstone_services():
        var tombstone = record.tombstone(name)
        if tombstone:
            next.put_tombstone(name, tombstone.take())
    for key in record.extra_keys():
        var value = record.extra_value(key)
        if value:
            next.set_extra(key, value.value())
    return next^


struct PlacedRecords[F: Fs, U: UnitControl](Records, Copyable, Movable):
    """The services' `installed` entries of `placed.json`, as the repository installer reads and writes them: the placed lock is
    taken for each write alone, never across a tool's run."""

    var placer: Placer[Self.F, Self.U]
    """The placer of the host's roots, filesystem and units."""

    def __init__(out self, var placer: Placer[Self.F, Self.U]):
        self.placer = placer^

    def _lock(self) raises RecordError -> PlacedLock:
        """The placed lock."""
        try:
            return self.placer.lock()
        except e:
            raise RecordError(String(e))

    def _load(self) raises RecordError -> PlacedRecord:
        """The record, an empty one when there is no file."""
        try:
            return self.placer.store().load()
        except e:
            raise RecordError(String(e))

    def _store(self, record: PlacedRecord, lock: PlacedLock) raises RecordError:
        """Writes `record`; the caller holds `lock`."""
        try:
            self.placer.store().save(record, lock)
        except e:
            raise RecordError(String(e))

    def load(self, service: ServiceName) raises RecordError -> Optional[PackageRecord]:
        """The record of `service`, if its entry names a package."""
        var record = self._load()
        var entry = record.installed_entry(service.as_str())
        if not entry:
            return None
        return package_record(entry.value())

    def save(self, service: ServiceName, record: PackageRecord) raises RecordError:
        """Writes the record of `service` into its entry (made when it has none), keeping every other field of the entry, every
        other entry and the tombstones, under the placed lock."""
        var lock = self._lock()
        var placed = self._load()
        var entry = InstalledEntry(record.installer)
        var found = placed.installed_entry(service.as_str())
        if found:
            entry = found.take()
        entry.installer = record.installer.copy()
        entry.package = Optional[String](record.package.copy())
        entry.version = Optional[String](record.version.copy())
        entry.repository = Optional[String](record.repository.copy())
        entry.links = record.links.copy()
        entry.pending = record.pending
        placed.put_installed(service.as_str(), entry^)
        self._store(placed, lock)
        _ = lock^

    def clear(self, service: ServiceName) raises RecordError:
        """Drops the entry of `service`, under the placed lock."""
        var lock = self._lock()
        var placed = self._load()
        self._store(_without(placed, service.as_str()), lock)
        _ = lock^

    def holder(self, package: String, service: ServiceName) raises RecordError -> Optional[ServiceName]:
        """The service other than `service` whose entry names `package`, the first by name; a name that is no service name is
        passed over."""
        var placed = self._load()
        for name in placed.installed_services():
            if name == service.as_str():
                continue
            var entry = placed.installed_entry(name)
            if not entry or not entry.value().package or entry.value().package.value() != package:
                continue
            try:
                return Optional[ServiceName](ServiceName.parse(name))
            except:
                continue
        return None

    def unpend(self, service: ServiceName) raises RecordError -> Bool:
        """The record of `service` written whole again when an `activate` left it `pending`: the `activate` of hostkeeper's own
        package failed, and the version it was to install, against the one the package manager still shows, is the drift the
        heartbeat reports (docs/design/packages-native.md, section 10.4, step 5). `False` when there was none."""
        var shown = self._load().installed_entry(service.as_str())
        var pending = Bool(shown) and shown.value().pending
        if pending:
            var lock = self._lock()
            var placed = self._load()
            var entry = placed.installed_entry(service.as_str())
            if entry:
                var changed = entry.take()
                changed.pending = False
                placed.put_installed(service.as_str(), changed^)
                self._store(placed, lock)
            _ = lock^
        return pending


def placer_of[P: DaemonPorts](parts: RepositoryParts[P]) -> Placer[P.Files, P.Units]:
    """The placer of the host's roots, filesystem and units."""
    return Placer[P.Files, P.Units](parts.roots, parts.fs.copy(), parts.units.copy())


def records_of[P: DaemonPorts](parts: RepositoryParts[P]) -> PlacedRecords[P.Files, P.Units]:
    """The `installed` entries of `placed.json` as the repository installer reads them."""
    return PlacedRecords[P.Files, P.Units](placer_of(parts))
