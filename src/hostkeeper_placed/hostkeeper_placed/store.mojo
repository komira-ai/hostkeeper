# =============================================================================
# store.mojo -- `placed.json`: what the daemon records of the services it installed (design section 10, "Placed-path
# ownership record").
# =============================================================================
#
# The port of crates/hostkeeper-placed/src/store.rs.
#
# ```json
# {
#   "schema": 1,
#   "uninstalling": { "other": {}, "old": { "hook_done": true } },
#   "installed": {
#     "web": { "installer": "apt", "package": "web", "version": "1.4.0-1", "repository": "main",
#              "links": ["/etc/systemd/system/multi-user.target.wants/web.service"] }
#   }
# }
# ```
#
# `installed` maps a service to its installer and, for a repository package, also its package, version, repository and the
# enablement links its `activate` wrote, `pending` while an install is under way (packages-lifecycle.md section 6.5). The
# installer's name is kept as written: the daemon refuses to act for a service of one it has no steps of, and the record is
# read whatever it names. It is written only when not empty.
#
# Schema 1, changed additively only: a key this daemon does not know, at the top level, in an entry or in a tombstone, is
# kept as it is when the record is written again. The `paths` and `reload_pending` keys of the placed-path linking an earlier
# release wrote are such keys: they are read as they are and written back as they were, so a release that still reads them
# finds them. A record with a newer schema, one that does not parse, or one whose known fields break their rules (schema 1,
# services in their grammar), is an error naming the file, and the file is left as it is. A write needs the lock of the file
# (`PlacedLock`). Every write is a temporary file in the same directory, an `fsync` of the file, a rename and an `fsync` of
# the directory.
#
# Deviations from the Rust: the maps of the record (`BTreeMap`) are private, as sorted lists, behind `put_installed`,
# `put_tombstone`, `installed_entry`, `tombstone`, `installed_services` and `tombstone_services`; the sets of an entry
# (`links`, `created_dirs`) are sorted lists kept free of repeats by `add_link` and `add_created_dir`; the keys of another
# writer are read with `extra_keys`, `extra_json` and `extra_value` and set with `set_extra`. What serde derives (`Serialize`,
# `Deserialize`, `flatten`) is written out in `_to_json` and `_from_json`: serde_json's pretty bytes, the known fields in the
# order of the struct and then the other keys in the byte order of their names. A message of a record of the wrong shape
# names no line and column, and a number keeps the text it was written with (`_json`).
# =============================================================================

from json import JsonValue, parse_uint64_text

from hostkeeper_config import debug_str
from hostkeeper_config.names import is_service_name

from hostkeeper_placed._json import (
    Extras,
    JsonShape,
    bool_of,
    expect_object,
    invalid_type,
    member,
    parse,
    string_array,
    string_of,
    to_pretty,
    u64_of,
)
from hostkeeper_placed._sys import IoError, join
from hostkeeper_placed.error import PlacedError, SCHEMA_READ
from hostkeeper_placed.fs import Fs
from hostkeeper_placed.lock import PlacedLock
from hostkeeper_placed.roots import LOCK_FILE, PLACED_FILE

comptime SCHEMA: UInt64 = SCHEMA_READ
"""The schema this daemon reads and writes."""
comptime TEMPORARY_FILE = ".hk~placed.json~tmp"
"""The temporary name `placed.json` is written under, beside it. `~` is outside the path grammar, so no placed path can have
this name."""


def _insert_sorted(mut items: List[String], item: String):
    """Puts `item` in its place in the sorted list `items`, unless it is there."""
    var at = len(items)
    while at > 0 and items[at - 1] >= item:
        at -= 1
    if at < len(items) and items[at] == item:
        return
    items.insert(at, item.copy())


def _find(keys: List[String], key: String) -> Int:
    """The place of `key` in `keys`, -1 when it is not there."""
    for i in range(len(keys)):
        if keys[i] == key:
            return i
    return -1


def _place(keys: List[String], key: String) -> Int:
    """Where `key` goes in the sorted list `keys`."""
    var at = len(keys)
    while at > 0 and keys[at - 1] > key:
        at -= 1
    return at


def _strings_json(items: List[String]) raises -> JsonValue:
    var out = JsonValue.empty_array()
    for item in items:
        out.push(JsonValue.from_string(item.copy()))
    return out^


def _opt_string(obj: JsonValue, key: String) raises JsonShape -> Optional[String]:
    """The string member `key`; absent or `null` is none."""
    var found = member(obj, key)
    if not found or found.value().is_null():
        return None
    return Optional[String](string_of(found.value()))


def _flag(obj: JsonValue, key: String) raises JsonShape -> Bool:
    """The boolean member `key`; absent is false (`#[serde(default)]`)."""
    var found = member(obj, key)
    if not found:
        return False
    return bool_of(found.value())


def _set_of(obj: JsonValue, key: String) raises JsonShape -> List[String]:
    """The array of strings `key`, as a sorted set; absent is empty."""
    var found = member(obj, key)
    var out = List[String]()
    if not found:
        return out^
    for item in string_array(found.value()):
        _insert_sorted(out, item)
    return out^


struct Tombstone(Copyable, Equatable, Movable):
    """The tombstone of a service being uninstalled (design section 4.7, "Uninstall", step 1). Its paths are not linked while
    it stands. Its fields say how far the uninstall got, so that a restart resumes it from what is on disk; each is written
    only when set, so a tombstone of an uninstall that has not run its hook is `{}`, as the release before these fields wrote
    it."""

    var hook_done: Bool
    """The `uninstall` step of the hook exited 0: a resumed uninstall does not run it again."""
    var halted: Bool
    """The `uninstall` step exited 76 (halt): nothing more of the uninstall runs until the halt is cleared."""
    var _extra: Extras
    """The keys of a newer writer, kept on rewrite."""

    def __init__(out self, hook_done: Bool = False, halted: Bool = False):
        self.hook_done = hook_done
        self.halted = halted
        self._extra = Extras()

    def extra_keys(self) -> List[String]:
        """The keys of a newer writer, in the byte order of their names."""
        return self._extra.keys()

    def extra_json(self, key: String) -> Optional[String]:
        """The compact text of the value a newer writer gave `key`."""
        return self._extra.json(key)

    @staticmethod
    def _from_json(value: JsonValue) raises JsonShape -> Self:
        expect_object(value, "struct Tombstone")
        var out = Self(_flag(value, "hook_done"), _flag(value, "halted"))
        var known = List[String]()
        known.append("hook_done")
        known.append("halted")
        out._extra = Extras.unknown(value, known)
        return out^

    def _to_json(self) raises -> JsonValue:
        var out = JsonValue.empty_object()
        if self.hook_done:
            out.set_member("hook_done", JsonValue.from_bool(True))
        if self.halted:
            out.set_member("halted", JsonValue.from_bool(True))
        self._extra.append_to(out)
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.hook_done == other.hook_done and self.halted == other.halted and self._extra == other._extra

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct InstalledEntry(Copyable, Equatable, Movable):
    """How a service was installed. A repository package's entry also names the package, the version installed (or being
    installed while `pending`), the repository and the enablement links its `activate` wrote (packages-repositories.md section
    4.3); a `macos-pkg` entry names the package's identifier, the version and the directories its installs created (section
    4.7). Each of these keys is written only when set, so an entry of the installer alone is written as before."""

    var installer: String
    """The installer's name, as the entry spells it."""
    var package: Optional[String]
    """The package, as the package manager knows it."""
    var version: Optional[String]
    """The version the package manager installed, as it spells it."""
    var repository: Optional[String]
    """The entry of the host's repository configuration the version came from."""
    var links: List[String]
    """The enablement links of the `run` units the installer wrote, absolute: a sorted set (`add_link`)."""
    var pending: Bool
    """Written before the install, cleared once the package manager shows `version`."""
    var created_dirs: List[String]
    """The directories a `macos-pkg` install created that were not on the host before, as logical paths: its `remove` deletes
    them once they are empty. A sorted set (`add_created_dir`)."""
    var _extra: Extras
    """The keys of a newer writer, kept on rewrite."""

    def __init__(out self, installer: String):
        """An entry for `installer`, naming nothing else."""
        self.installer = installer.copy()
        self.package = None
        self.version = None
        self.repository = None
        self.links = List[String]()
        self.pending = False
        self.created_dirs = List[String]()
        self._extra = Extras()

    @staticmethod
    def new(installer: String) -> Self:
        """An entry for `installer`, naming nothing else."""
        return Self(installer)

    def add_link(mut self, link: String):
        """Adds `link` to the enablement links (a set: once, in the byte order of the names)."""
        _insert_sorted(self.links, link)

    def add_created_dir(mut self, dir: String):
        """Adds `dir` to the directories an install created (a set: once, in the byte order of the names)."""
        _insert_sorted(self.created_dirs, dir)

    def extra_keys(self) -> List[String]:
        """The keys of a newer writer, in the byte order of their names."""
        return self._extra.keys()

    def extra_json(self, key: String) -> Optional[String]:
        """The compact text of the value a newer writer gave `key`."""
        return self._extra.json(key)

    @staticmethod
    def _from_json(value: JsonValue) raises JsonShape -> Self:
        expect_object(value, "struct InstalledEntry")
        var installer = member(value, "installer")
        if not installer:
            raise JsonShape("missing field `installer`")
        var out = Self(string_of(installer.value()))
        out.package = _opt_string(value, "package")
        out.version = _opt_string(value, "version")
        out.repository = _opt_string(value, "repository")
        out.links = _set_of(value, "links")
        out.pending = _flag(value, "pending")
        out.created_dirs = _set_of(value, "created_dirs")
        var known = List[String]()
        for key in ["installer", "package", "version", "repository", "links", "pending", "created_dirs"]:
            known.append(String(key))
        out._extra = Extras.unknown(value, known)
        return out^

    def _to_json(self) raises -> JsonValue:
        var out = JsonValue.empty_object()
        out.set_member("installer", JsonValue.from_string(self.installer.copy()))
        if self.package:
            out.set_member("package", JsonValue.from_string(self.package.value().copy()))
        if self.version:
            out.set_member("version", JsonValue.from_string(self.version.value().copy()))
        if self.repository:
            out.set_member("repository", JsonValue.from_string(self.repository.value().copy()))
        if len(self.links) > 0:
            out.set_member("links", _strings_json(self.links))
        if self.pending:
            out.set_member("pending", JsonValue.from_bool(True))
        if len(self.created_dirs) > 0:
            out.set_member("created_dirs", _strings_json(self.created_dirs))
        self._extra.append_to(out)
        return out^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.installer == other.installer
            and self.package == other.package
            and self.version == other.version
            and self.repository == other.repository
            and self.links == other.links
            and self.pending == other.pending
            and self.created_dirs == other.created_dirs
            and self._extra == other._extra
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PlacedRecord(Copyable, Equatable, Movable):
    """The contents of `placed.json`."""

    var schema: UInt64
    """The schema of the record: `SCHEMA` for one this daemon writes."""
    var _tombstone_keys: List[String]
    var _tombstones: List[Tombstone]
    """The tombstones, by service: sorted by service, as a `BTreeMap` is."""
    var _installed_keys: List[String]
    var _installed: List[InstalledEntry]
    """The installer of each installed service; a service without an entry has none recorded. Written only when not empty."""
    var _extra: Extras
    """The keys of a newer writer, kept on rewrite."""

    def __init__(out self):
        """The empty record of schema `SCHEMA`."""
        self.schema = SCHEMA
        self._tombstone_keys = List[String]()
        self._tombstones = List[Tombstone]()
        self._installed_keys = List[String]()
        self._installed = List[InstalledEntry]()
        self._extra = Extras()

    def put_installed(mut self, service: String, var entry: InstalledEntry):
        """Records `entry` for `service`, replacing the one it had."""
        var at = _find(self._installed_keys, service)
        if at >= 0:
            self._installed[at] = entry^
            return
        at = _place(self._installed_keys, service)
        self._installed_keys.insert(at, service.copy())
        self._installed.insert(at, entry^)

    def put_tombstone(mut self, service: String, var tombstone: Tombstone):
        """Records `tombstone` for `service`, replacing the one it had."""
        var at = _find(self._tombstone_keys, service)
        if at >= 0:
            self._tombstones[at] = tombstone^
            return
        at = _place(self._tombstone_keys, service)
        self._tombstone_keys.insert(at, service.copy())
        self._tombstones.insert(at, tombstone^)

    def remove_tombstone(mut self, service: String) -> Bool:
        """Takes out the tombstone of `service`, the others kept as they were: `True` when it had one, `False` (the record
        unchanged) when it had none."""
        var at = _find(self._tombstone_keys, service)
        if at < 0:
            return False
        _ = self._tombstone_keys.pop(at)
        _ = self._tombstones.pop(at)
        return True

    def installed_entry(self, service: String) -> Optional[InstalledEntry]:
        """A copy of the entry of `service`, `None` for a service with none."""
        var at = _find(self._installed_keys, service)
        if at < 0:
            return None
        return Optional[InstalledEntry](self._installed[at].copy())

    def tombstone(self, service: String) -> Optional[Tombstone]:
        """A copy of the tombstone of `service`, `None` for a service with none."""
        var at = _find(self._tombstone_keys, service)
        if at < 0:
            return None
        return Optional[Tombstone](self._tombstones[at].copy())

    def installed_services(self) -> List[String]:
        """The services with an entry, in the byte order of their names."""
        return self._installed_keys.copy()

    def tombstone_services(self) -> List[String]:
        """The services with a tombstone, in the byte order of their names."""
        return self._tombstone_keys.copy()

    def installer_of(self, service: String) -> Optional[String]:
        """The installer recorded for `service`; `None` for a service with none."""
        var at = _find(self._installed_keys, service)
        if at < 0:
            return None
        return Optional[String](self._installed[at].installer.copy())

    def extra_keys(self) -> List[String]:
        """The keys of a newer or an earlier writer this daemon does not know, as read, in the byte order of their names."""
        return self._extra.keys()

    def extra_json(self, key: String) -> Optional[String]:
        """The compact text of the value of the key `key` this daemon does not know."""
        return self._extra.json(key)

    def extra_value(self, key: String) -> Optional[JsonValue]:
        """A copy of the value of the key `key` this daemon does not know, with its objects in the byte order of their keys."""
        return self._extra.get(key)

    def set_extra(mut self, key: String, value: JsonValue):
        """Makes the key `key` this daemon does not know hold `value`, to change before the record is written again."""
        self._extra.set(key, value)

    @staticmethod
    def _from_json(value: JsonValue) raises JsonShape -> Self:
        expect_object(value, "struct PlacedRecord")
        var out = Self()
        var schema = member(value, "schema")
        if not schema:
            raise JsonShape("missing field `schema`")
        out.schema = u64_of(schema.value())
        var tombstones = member(value, "uninstalling")
        if tombstones:
            if not tombstones.value().is_object():
                raise invalid_type(tombstones.value(), "a map")
            var seen = tombstones.value().copy()
            for i in range(len(seen.obj_keys)):
                out.put_tombstone(seen.obj_keys[i], Tombstone._from_json(seen.children[i]))
        var installed = member(value, "installed")
        if installed:
            if not installed.value().is_object():
                raise invalid_type(installed.value(), "a map")
            var seen = installed.value().copy()
            for i in range(len(seen.obj_keys)):
                out.put_installed(seen.obj_keys[i], InstalledEntry._from_json(seen.children[i]))
        var known = List[String]()
        known.append("schema")
        known.append("uninstalling")
        known.append("installed")
        out._extra = Extras.unknown(value, known)
        return out^

    def _to_json(self) raises -> JsonValue:
        var out = JsonValue.empty_object()
        out.set_member("schema", JsonValue.from_u64(self.schema))
        var tombstones = JsonValue.empty_object()
        for i in range(len(self._tombstone_keys)):
            tombstones.set_member(self._tombstone_keys[i], self._tombstones[i]._to_json())
        out.set_member("uninstalling", tombstones^)
        if len(self._installed_keys) > 0:
            var installed = JsonValue.empty_object()
            for i in range(len(self._installed_keys)):
                installed.set_member(self._installed_keys[i], self._installed[i]._to_json())
            out.set_member("installed", installed^)
        self._extra.append_to(out)
        return out^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.schema == other.schema
            and self._tombstone_keys == other._tombstone_keys
            and self._tombstones == other._tombstones
            and self._installed_keys == other._installed_keys
            and self._installed == other._installed
            and self._extra == other._extra
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _validate(record: PlacedRecord) -> Optional[String]:
    """The rules on the known fields of a record that parsed: schema 1 and every service a service name. A record that breaks
    one is never used to name a service. The text of the rule it breaks, `None` when it breaks none."""
    if record.schema != SCHEMA:
        return Optional[String]("its schema is " + String(record.schema) + ", not " + String(SCHEMA))
    for service in record._tombstone_keys:
        if not is_service_name(service):
            return Optional[String]("the tombstone " + debug_str(service) + " is not a service name")
    for service in record._installed_keys:
        if not is_service_name(service):
            return Optional[String]("the installed service " + debug_str(service) + " is not a service name")
    return None


def _newer_schema(value: JsonValue) -> Optional[UInt64]:
    """The schema of a record, when it is a number this daemon does not read (`Value::get("schema").and_then(as_u64)` above
    `SCHEMA`)."""
    var found = member(value, "schema")
    if not found:
        return None
    var number = found.value().copy()
    if not number.is_number() or not number.is_integral_number() or number.text.startswith("-"):
        return None
    try:
        var schema = parse_uint64_text(number.text)
        if schema > SCHEMA:
            return Optional[UInt64](schema)
    except:
        pass
    return None


struct Store[F: Fs](Copyable, Movable):
    """`placed.json` in a state directory, read and written through an `Fs`."""

    var _fs: Self.F
    var _dir: String

    def __init__(out self, fs: Self.F, dir: String):
        """The record in the state directory `dir`."""
        self._fs = fs.copy()
        self._dir = dir.copy()

    def path(self) -> String:
        """`<dir>/placed.json`."""
        return join(self._dir, PLACED_FILE)

    def load(self) raises PlacedError -> PlacedRecord:
        """Reads the record; a missing file is an empty record."""
        var path = self.path()
        var bytes: List[UInt8]
        try:
            bytes = self._fs.read(path)
        except e:
            if e.kind == IoError.NOT_FOUND:
                return PlacedRecord()
            raise PlacedError.io("read", path, e)
        var value: JsonValue
        try:
            value = parse(bytes)
        except e:
            raise PlacedError.corrupt(path, e.message)
        var schema = _newer_schema(value)
        if schema:
            raise PlacedError.newer_schema(path, schema.value())
        var record: PlacedRecord
        try:
            record = PlacedRecord._from_json(value)
        except e:
            raise PlacedError.corrupt(path, e.message)
        var why = _validate(record)
        if why:
            raise PlacedError.corrupt(path, why.value())
        return record^

    def save(self, record: PlacedRecord, lock: PlacedLock) raises PlacedError:
        """Writes the record: the temporary file, its `fsync`, the rename, the directory's `fsync`. The caller holds the lock
        of `placed.json` (`Placer.lock`), which the signature asks for, so that two writers never interleave a read and a
        write. A lock of another state directory, or of another root, is `PlacedError.foreign_lock`, and a record whose known
        fields break their rules is `PlacedError.corrupt`, each before anything is written."""
        var path = self.path()
        var own = self._fs.host_path(join(self._dir, LOCK_FILE))
        if lock.path() != own:
            raise PlacedError.foreign_lock(lock.path(), path)
        var why = _validate(record)
        if why:
            raise PlacedError.corrupt(path, why.value())
        var tmp = join(self._dir, TEMPORARY_FILE)
        var bytes: List[UInt8]
        try:
            bytes = to_pretty(record._to_json())
        except e:
            raise PlacedError.corrupt(path, String(e))
        bytes.append(UInt8(0x0A))
        try:
            self._fs.write(tmp, bytes)
        except e:
            raise PlacedError.io("write", tmp, e)
        try:
            self._fs.sync_file(tmp)
        except e:
            raise PlacedError.io("fsync", tmp, e)
        try:
            self._fs.rename(tmp, path)
        except e:
            raise PlacedError.io("rename", tmp, e)
        try:
            self._fs.sync_dir(self._dir)
        except e:
            raise PlacedError.io("fsync", self._dir, e)
