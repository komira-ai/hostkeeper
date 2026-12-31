# =============================================================================
# archive.mojo -- what an archive version left in the system's directories, and its removal
# (docs/design/packages-native.md, section 10.6, "The move of one service on one host").
# =============================================================================
#
# The port of crates/hostkeeper-placed/src/archive.rs. A release before the native installers linked each unit and file of a
# version into the system's directories, a link to `<packages>/<service>/current/...` at each path, and recorded every path
# in `placed.json` under the top-level key `paths`:
#
# ```json
# "paths": {
#   "/etc/systemd/system/hostkeeper.service": {
#     "service": "hostkeeper", "version": "0.1.240", "kind": "unit", "state": "placed",
#     "link_target": "/var/lib/hostkeeper/packages/hostkeeper/current/units/hostkeeper.service"
#   }
# }
# ```
#
# This daemon links nothing, and keeps the key as it is (`store`), but a version installed natively over such a service has
# to take those paths away: a unit in `/etc/systemd/system/` hides the package's unit of the same name in
# `/usr/lib/systemd/system/`, and once `current` names the native version its link dangles, so systemd finds no unit at all.
#
# `take_away_archive_paths` does it, under the lock of `placed.json`, before the native install: each path the record lists
# for the service is looked at without following a link, and removed when it is the archive's:
#
# | kind | removed when the path holds |
# |---|---|
# | `unit` | a regular file or a link, wherever the link points, dangling or not |
# | `wants_link`, `file` | a link to the recorded `link_target`, or into the packages directory |
#
# A `WantedBy=` link or a file that is anything else is not the archive's (a distribution package's `systemctl enable`, a
# conffile, an operator's) and is left as it is. `daemon-reload` runs when a unit or a `WantedBy=` link went. The record is
# not written: its entries go only once the native version is installed and its units checked (`forget_archive_paths`), so an
# install tried again checks the same units again. An install that fails or defers puts the links it removed back
# (`restore_archive_links`): until a native version is installed, the archive's unit is the one systemd starts the running
# service by.
#
# `archive_enabled_units` reads which of the archive's run units are enabled still: those whose `WantedBy=` link the record
# lists and the host still holds.
#
# `remove_dangling_unit_links` is the repair of a host a release moved without that removal: a link directly in the unit
# directory that points into the package directory of a service the daemon runs natively, and whose target is gone, is
# removed, then `daemon-reload`. A link that points anywhere else, or whose target is there, is left as it is.
#
# Deviations from the Rust: what Rust adds to `PlacedRecord` and `Placer` (`archive_paths`, `take_away_archive_paths`,
# `restore_archive_links`, `forget_archive_paths`, `archive_enabled_units`, `remove_dangling_unit_links`) are free functions
# of this module taking the record or the placer; the paths of the record are read in the byte order of their keys, as
# serde_json's map is; the services of `remove_dangling_unit_links` are a `List[String]` read as a set; each removed link
# is a `TakenLink` (path and target) where Rust has a pair.
# =============================================================================

from json import JsonValue

from hostkeeper_placed._json import member
from hostkeeper_placed._sys import IoError, join
from hostkeeper_placed.error import Owner, PlacedError
from hostkeeper_placed.fs import FileKind, Fs
from hostkeeper_placed.placer import Placer, occupant
from hostkeeper_placed.store import PlacedRecord
from hostkeeper_placed.unit_control import UnitControl

comptime PATHS_KEY = "paths"
"""The top-level key of `placed.json` under which an archive version's paths are recorded."""


struct ArchiveKind(Equatable, ImplicitlyCopyable, Movable):
    """What an archive version placed at a path."""

    comptime UNIT = ArchiveKind(0)
    """A unit file, `<unit dir>/<name>`."""
    comptime FILE = ArchiveKind(1)
    """A file of the version, at the path its manifest named."""
    comptime WANTS_LINK = ArchiveKind(2)
    """The `WantedBy=` link of a `run` unit, `<unit dir>/<target>.wants/<unit>`."""
    var _value: Int

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


def _parse_kind(text: String) -> Optional[ArchiveKind]:
    """The kind as `placed.json` spells it; `None` for a spelling this daemon does not know."""
    if text == "unit":
        return Optional[ArchiveKind](ArchiveKind.UNIT)
    if text == "file":
        return Optional[ArchiveKind](ArchiveKind.FILE)
    if text == "wants_link":
        return Optional[ArchiveKind](ArchiveKind.WANTS_LINK)
    return None


struct ArchivePath(Copyable, Equatable, Movable):
    """One path the record lists for an archive version."""

    var path: String
    """The path, as the host names it."""
    var kind: ArchiveKind
    """What the archive placed there."""
    var link_target: Optional[String]
    """The target the archive's link was written with; `None` when the entry names none."""

    def __init__(out self, path: String, kind: ArchiveKind, link_target: Optional[String]):
        self.path = path.copy()
        self.kind = kind
        self.link_target = link_target.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path and self.kind == other.kind and self.link_target == other.link_target

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct TakenLink(Copyable, Equatable, Movable):
    """A link `take_away_archive_paths` removed, and its target as it was written."""

    var path: String
    """Where the link was."""
    var target: String
    """Its target, as it was written."""

    def __init__(out self, path: String, target: String):
        self.path = path.copy()
        self.target = target.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path and self.target == other.target

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct TakenAway(Copyable, Equatable, Movable):
    """What `take_away_archive_paths` did."""

    var removed: List[String]
    """The paths removed from the disk, in the record's order."""
    var links: List[TakenLink]
    """Each removed link and its target as it was written: what `restore_archive_links` puts back."""
    var left_alone: List[String]
    """The paths the record listed that hold something not the archive's: left as they are."""
    var units: List[String]
    """The file names of the units the record lists that are not left alone (removed now, or already gone): the units whose
    name the native package's own unit now has to answer to."""
    var reloaded: Bool
    """Whether `daemon-reload` ran."""

    def __init__(out self):
        self.removed = List[String]()
        self.links = List[TakenLink]()
        self.left_alone = List[String]()
        self.units = List[String]()
        self.reloaded = False

    def __init__(
        out self,
        var removed: List[String],
        var links: List[TakenLink],
        var left_alone: List[String],
        var units: List[String],
        reloaded: Bool,
    ):
        self.removed = removed^
        self.links = links^
        self.left_alone = left_alone^
        self.units = units^
        self.reloaded = reloaded

    def __eq__(self, other: Self) -> Bool:
        return (
            self.removed == other.removed
            and self.links == other.links
            and self.left_alone == other.left_alone
            and self.units == other.units
            and self.reloaded == other.reloaded
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _text_field(entry: JsonValue, key: String) -> Optional[String]:
    """The member `key` of `entry` when it is text."""
    var found = member(entry, key)
    if found and found.value().is_string():
        return Optional[String](found.value().text.copy())
    return None


def archive_paths(record: PlacedRecord, service: String) -> List[ArchivePath]:
    """The paths the record lists for `service` under `PATHS_KEY`, in the record's order. An entry of another service, or one
    whose `service` or `kind` is missing or not a kind this daemon knows, is not one."""
    var out = List[ArchivePath]()
    var found = record.extra_value(PATHS_KEY)
    if not found or not found.value().is_object():
        return out^
    var paths = found.value().copy()
    for i in range(len(paths.obj_keys)):
        var entry = paths.children[i].copy()
        var named = _text_field(entry, "service")
        if not named or named.value() != service:
            continue
        var text = _text_field(entry, "kind")
        if not text:
            continue
        var kind = _parse_kind(text.value())
        if not kind:
            continue
        out.append(ArchivePath(paths.obj_keys[i], kind.value(), _text_field(entry, "link_target")))
    return out^


def _drop_archive_paths(mut record: PlacedRecord, gone: List[ArchivePath]):
    """Drops the entries of `gone` from `PATHS_KEY`; the key itself stays, empty or not, as the release that wrote it reads it."""
    var found = record.extra_value(PATHS_KEY)
    if not found or not found.value().is_object():
        return
    var paths = found.value().copy()
    var kept = JsonValue.empty_object()
    for i in range(len(paths.obj_keys)):
        var dropped = False
        for one in gone:
            if one.path == paths.obj_keys[i]:
                dropped = True
        if not dropped:
            kept.obj_keys.append(paths.obj_keys[i].copy())
            kept.children.append(paths.children[i].copy())
    record.set_extra(PATHS_KEY, kept)


def _parts(path: String) -> List[String]:
    """The components of `path` that are names (`.`, `..` and the root are not)."""
    var out = List[String]()
    for piece in path.split("/"):
        var part = String(piece)
        if part != "" and part != ".":
            out.append(part^)
    return out^


def _absolute(link: String, target: String) -> String:
    """The target of a link at `link`, made absolute against the link's directory, with its `.` and `..` components resolved
    by their spelling (a `..` above `/` stays at `/`)."""
    var combined = target.copy()
    if not target.startswith("/"):
        combined = _parent(link) + "/" + target
    var out = List[String]()
    for part in _parts(combined):
        if part == "..":
            if len(out) > 0:
                _ = out.pop()
        else:
            out.append(part.copy())
    return "/" + "/".join(out)


def _starts_with(path: String, prefix: String) -> Bool:
    """Whether the components of `prefix` are the first components of `path`: `Path::starts_with`."""
    var a = _parts(path)
    var b = _parts(prefix)
    if len(b) > len(a):
        return False
    for i in range(len(b)):
        if a[i] != b[i]:
            return False
    return True


def _parent(path: String) -> String:
    """The directory of `path`: `Path::parent`, with `/` for a path that has none."""
    var text = path.copy()
    while text.byte_length() > 1 and text.endswith("/"):
        var shorter = String(text[byte = 0 : text.byte_length() - 1])
        text = shorter^
    var cut = text.rfind("/").or_else(-1)
    if cut < 0:
        return String()
    if cut == 0:
        return String("/")
    return String(text[byte=:cut])


def _file_name(path: String) -> Optional[String]:
    """The last component of `path`: `Path::file_name`, `None` for the root."""
    var parts = _parts(path)
    if len(parts) == 0 or parts[len(parts) - 1] == "..":
        return None
    return Optional[String](parts[len(parts) - 1].copy())


def _is_archives[F: Fs, U: UnitControl](placer: Placer[F, U], one: ArchivePath, found: Owner) -> Bool:
    """Whether `found`, what is at `one.path`, is what the archive placed there (the module's table)."""
    if one.kind == ArchiveKind.UNIT and (found.kind == Owner.FILE or found.kind == Owner.LINK):
        return True
    if found.kind == Owner.LINK:
        var recorded = Bool(one.link_target) and one.link_target.value() == found.target
        return recorded or _starts_with(_absolute(one.path, found.target), placer.roots().packages().dir())
    return False


def _remove_synced[F: Fs](fs: F, path: String) raises PlacedError:
    """Removes the file or link at `path` and syncs its directory."""
    var dir = _parent(path)
    try:
        fs.remove_file(path)
    except e:
        raise PlacedError.io("remove", path, e)
    try:
        fs.sync_dir(dir)
    except e:
        raise PlacedError.io("fsync", dir, e)


def take_away_archive_paths[
    F: Fs, U: UnitControl
](placer: Placer[F, U], service: String) raises PlacedError -> TakenAway:
    """Takes away the paths an archive version of `service` placed, under the lock of `placed.json` (the module's header): each
    path that is the archive's, removed, then `daemon-reload` when a unit or a `WantedBy=` link went. The record is read, not
    written."""
    var lock = placer.lock()
    var listed = archive_paths(placer.store().load(), service)
    var fs = placer.fs()
    var taken = TakenAway()
    var units_changed = False
    for one in listed:
        var found = occupant(fs, one.path)
        if found:
            if not _is_archives(placer, one, found.value()):
                taken.left_alone.append(one.path.copy())
                continue
            _remove_synced(fs, one.path)
            taken.removed.append(one.path.copy())
            if found.value().kind == Owner.LINK:
                taken.links.append(TakenLink(one.path, found.value().target))
            units_changed = units_changed or one.kind != ArchiveKind.FILE
        if one.kind == ArchiveKind.UNIT:
            var name = _file_name(one.path)
            if name:
                taken.units.append(name.value().copy())
    if units_changed:
        placer.reload_units()
        taken.reloaded = True
    _ = lock^
    return taken^


def restore_archive_links[
    F: Fs, U: UnitControl
](placer: Placer[F, U], taken: TakenAway) raises PlacedError -> List[String]:
    """Puts back, under the lock, each link of `taken` whose path holds nothing now, as it was written, then `daemon-reload`
    when one was put back: what an install that failed after `take_away_archive_paths` leaves. The links put back. A regular
    file it removed is not put back (the archive linked every path it placed)."""
    var lock = placer.lock()
    var fs = placer.fs()
    var restored = List[String]()
    for link in taken.links:
        var held: Optional[FileKind]
        try:
            held = fs.kind(link.path)
        except e:
            raise PlacedError.io("inspect", link.path, e)
        if held:
            continue
        try:
            fs.symlink(link.target, link.path)
        except e:
            raise PlacedError.io("link", link.path, e)
        var dir = _parent(link.path)
        try:
            fs.sync_dir(dir)
        except e:
            raise PlacedError.io("fsync", dir, e)
        restored.append(link.path.copy())
    if len(restored) > 0:
        placer.reload_units()
    _ = lock^
    return restored^


def forget_archive_paths[F: Fs, U: UnitControl](placer: Placer[F, U], service: String) raises PlacedError -> Bool:
    """Drops every path the record lists for `service` under `PATHS_KEY`, under the lock: the record no longer owns them once
    a native version of the service is installed. `True` when the record listed one and was written; a record that lists none
    is not written."""
    var lock = placer.lock()
    var store = placer.store()
    var record = store.load()
    var listed = archive_paths(record, service)
    if len(listed) == 0:
        _ = lock^
        return False
    _drop_archive_paths(record, listed)
    store.save(record, lock)
    _ = lock^
    return True


def archive_enabled_units[F: Fs, U: UnitControl](placer: Placer[F, U], service: String) raises PlacedError -> List[String]:
    """The run units of `service` an archive version enabled that are enabled still: for each `WantedBy=` link the record
    lists for it (`ArchiveKind.WANTS_LINK`) whose path holds the archive's link (the module's table), the link's file name,
    the unit's, in the record's order. A link that is gone or that is not the archive's (an operator's `systemctl disable`,
    then `enable` of another unit) is not one. The record is read, not written."""
    var listed = archive_paths(placer.store().load(), service)
    var fs = placer.fs()
    var units = List[String]()
    for one in listed:
        if one.kind != ArchiveKind.WANTS_LINK:
            continue
        var found = occupant(fs, one.path)
        var enabled = Bool(found) and _is_archives(placer, one, found.value())
        var name = _file_name(one.path)
        if enabled and name:
            units.append(name.value().copy())
    return units^


def _is_gone[F: Fs](fs: F, path: String) raises PlacedError -> Bool:
    """Whether nothing is at `path`: no file there, or a component above it that is not a directory."""
    try:
        return not Bool(fs.kind(path))
    except e:
        if e.kind == IoError.NOT_A_DIRECTORY:
            return True
        raise PlacedError.io("inspect", path, e)


def remove_dangling_unit_links[
    F: Fs, U: UnitControl
](placer: Placer[F, U], services: List[String]) raises PlacedError -> List[String]:
    """Removes each link directly in the unit directory that points into the package directory of one of `services` and whose
    target is gone, then runs `daemon-reload` when one went (the module's header). The links removed, by name order. A unit
    directory that is not there has none."""
    var fs = placer.fs()
    var dir = placer.roots().unit_dir()
    var names: List[String]
    try:
        names = fs.list(dir)
    except e:
        if e.kind == IoError.NOT_FOUND:
            return List[String]()
        raise PlacedError.io("list", dir, e)
    var packages = placer.roots().packages()
    var removed = List[String]()
    for name in names:
        var path = join(dir, name)
        var kind: Optional[FileKind]
        try:
            kind = fs.kind(path)
        except e:
            raise PlacedError.io("inspect", path, e)
        if not kind or kind.value() != FileKind.SYMLINK:
            continue
        var written: String
        try:
            written = fs.read_link(path)
        except e:
            raise PlacedError.io("read the link", path, e)
        var target = _absolute(path, written)
        var ours = False
        for service in services:
            if _starts_with(target, packages.service(service)):
                ours = True
        if not ours or not _is_gone(fs, target):
            continue
        _remove_synced(fs, path)
        removed.append(path^)
    if len(removed) > 0:
        placer.reload_units()
    return removed^
