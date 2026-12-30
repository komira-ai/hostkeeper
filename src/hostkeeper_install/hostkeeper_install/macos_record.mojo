# =============================================================================
# macos_record.mojo -- what `macos-pkg` records of a service it installed (packages-lifecycle.md section 6.5): the identifier,
# the version, and `created_dirs`, the directories its installs created, which `remove` may delete once they are empty. The
# daemon keeps it as the service's `installed` entry of `placed.json`, written before `installer` runs (marked pending) and
# again once the install is proved; the `PkgRecords` port is that store.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/record.rs.
#
# Deviations from the Rust: the derive of `Serialize` and `Deserialize` is `to_json` (the compact text serde_json writes, the
# fields in declaration order, `created_dirs` always, `pending` only when true) and `from_json` (which reads an absent
# `created_dirs` or `pending` as none, and the directories as a set); the `BTreeSet<String>` is a `List[String]` sorted by bytes
# (`add_dir`, `remove_dir`); `Records` is the trait `PkgRecords` of handles, whose copies share what the records keep (the
# repository installer's `Records` is another trait, of `PackageRecord`s).
# =============================================================================

from json import (
    JSON_ARRAY,
    JSON_BOOL,
    JSON_NULL,
    JSON_OBJECT,
    JSON_STRING,
    JsonValue,
    parse_json_value,
    write_json_string,
)

from hostkeeper_config.names import ServiceName

from hostkeeper_install._path import insert_sorted

comptime INSTALLER = "macos-pkg"
"""The installer's name in a record."""


struct PkgRecordError(Copyable, Equatable, Movable, Writable):
    """Why the record store failed."""

    var message: String
    """What went wrong; the error writes `the installed record: ` before it."""

    def __init__(out self, message: String):
        self.message = message.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return self.message != other.message

    def write_to(self, mut writer: Some[Writer]):
        writer.write("the installed record: ", self.message)


struct PkgRecord(Copyable, Equatable, Movable):
    """A service's record."""

    var installer: String
    """Always `INSTALLER`."""
    var identifier: String
    """The package identifier `pkgutil` knows the receipt by."""
    var version: String
    """The version last installed (or, while `pending`, being installed)."""
    var created_dirs: List[String]
    """Logical paths of the directories hostkeeper's installs created, which were not on the host before; sorted by bytes,
    each once."""
    var pending: Bool
    """Set while an `activate` runs: the version is not proved installed."""

    def __init__(out self, identifier: String, version: String):
        """A record of `identifier` at `version`, created no directory yet."""
        self.installer = INSTALLER
        self.identifier = identifier.copy()
        self.version = version.copy()
        self.created_dirs = List[String]()
        self.pending = False

    @staticmethod
    def new(identifier: String, version: String) -> PkgRecord:
        """A record of `identifier` at `version`, created no directory yet."""
        return PkgRecord(identifier, version)

    def add_dir(mut self, path: String):
        """Records the directory `path`, unless it is."""
        insert_sorted(self.created_dirs, path)

    def remove_dir(mut self, path: String):
        """Drops the directory `path` from the record."""
        var kept = List[String]()
        for dir in self.created_dirs:
            if dir != path:
                kept.append(dir.copy())
        self.created_dirs = kept^

    def to_json(self) -> String:
        """The record as serde_json writes it, compactly."""
        var out = List[UInt8]()
        _put(out, '{"installer":')
        write_json_string(out, self.installer)
        _put(out, ',"identifier":')
        write_json_string(out, self.identifier)
        _put(out, ',"version":')
        write_json_string(out, self.version)
        _put(out, ',"created_dirs":[')
        for i in range(len(self.created_dirs)):
            if i > 0:
                _put(out, ",")
            write_json_string(out, self.created_dirs[i])
        _put(out, "]")
        if self.pending:
            _put(out, ',"pending":true')
        _put(out, "}")
        return String(unsafe_from_utf8=Span(out))

    @staticmethod
    def from_json(text: String) raises PkgRecordError -> PkgRecord:
        """The record `text` holds; refused when it is not JSON, not an object, or lacks `installer`, `identifier` or
        `version`."""
        var value: JsonValue
        try:
            value = parse_json_value(text)
        except e:
            raise PkgRecordError(String(e))
        if value.kind != JSON_OBJECT:
            raise PkgRecordError("invalid type: the record is not a map, expected struct PkgRecord")
        var installer = _required(value, "installer")
        var record = PkgRecord(_required(value, "identifier"), _required(value, "version"))
        record.installer = installer^
        var dirs = _member(value, "created_dirs")
        if dirs and dirs.value().kind != JSON_NULL:
            if dirs.value().kind != JSON_ARRAY:
                raise PkgRecordError("invalid type: `created_dirs` is not a sequence")
            for item in dirs.value().children:
                if item.kind != JSON_STRING:
                    raise PkgRecordError("invalid type: a directory is not a string")
                record.add_dir(item.text)
        var pended = _member(value, "pending")
        if pended and pended.value().kind != JSON_NULL:
            if pended.value().kind != JSON_BOOL:
                raise PkgRecordError("invalid type: `pending` is not a boolean")
            record.pending = pended.value().bool_val
        return record^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.installer == other.installer
            and self.identifier == other.identifier
            and self.version == other.version
            and self.created_dirs == other.created_dirs
            and self.pending == other.pending
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _put(mut out: List[UInt8], text: String):
    out.extend(text.as_bytes())


def _member(obj: JsonValue, key: String) -> Optional[JsonValue]:
    """A copy of the member `key` of `obj`, `None` when it has none."""
    for i in range(len(obj.obj_keys)):
        if obj.obj_keys[i] == key:
            return Optional[JsonValue](obj.children[i].copy())
    return None


def _required(obj: JsonValue, key: String) raises PkgRecordError -> String:
    """The string member `key`; absent is `missing field`."""
    var member = _member(obj, key)
    if not member:
        raise PkgRecordError("missing field `" + key + "`")
    if member.value().kind != JSON_STRING:
        raise PkgRecordError("invalid type: `" + key + "` is not a string, expected a string")
    return member.value().text.copy()


trait PkgRecords(Copyable, Deinitable, Movable):
    """The store of every service's record, durable when `save` returns."""

    def load(self, service: ServiceName) raises PkgRecordError -> Optional[PkgRecord]:
        """`service`'s record, if it has one."""
        ...

    def save(self, service: ServiceName, record: PkgRecord) raises PkgRecordError:
        """Replaces `service`'s record."""
        ...

    def holder(self, identifier: String, service: ServiceName) raises PkgRecordError -> Optional[ServiceName]:
        """The service, other than `service`, whose record names `identifier`."""
        ...
