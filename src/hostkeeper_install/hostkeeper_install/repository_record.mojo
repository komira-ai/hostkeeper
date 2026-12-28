# =============================================================================
# repository_record.mojo -- what the repository installer records of a service: its `installed` entry of `placed.json`
# (packages-lifecycle.md section 6.5, packages-repositories.md section 4.3), behind a port the daemon gives it.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/record.rs.
#
# Deviations from the Rust: the Rust derive of `Serialize` and `Deserialize` is `to_json` (the compact text serde_json
# writes, the fields in declaration order, an empty link set and a false `pending` left out) and `from_json` (which reads
# the links as a set: sorted, each once, and an absent `links` or `pending` as none); the `BTreeSet<String>` of links is a
# `List[String]` sorted by bytes; `Records` is a trait of handles (a port is a type parameter, and its copies share what
# the records keep).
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


struct RecordError(Copyable, Equatable, Movable, Writable):
    """Why the record could not be read or written."""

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


struct PackageRecord(Copyable, Equatable, Movable):
    """A service's `installed` entry for a repository package."""

    var installer: String
    """The installer's name, the backend's (`apt`)."""
    var package: String
    """The package, as the package manager knows it."""
    var version: String
    """The version installed, or being installed while `pending`."""
    var repository: String
    """The repository the version came from."""
    var links: List[String]
    """The enablement links of the `run` units hostkeeper wrote, each `<link>` path the service manager reads, absolute;
    sorted by bytes, each once."""
    var pending: Bool
    """Written before the install, cleared once the package manager shows the version: a crash between the two runs
    `activate` again."""

    def __init__(
        out self,
        installer: String,
        package: String,
        version: String,
        repository: String,
        links: List[String],
        pending: Bool,
    ):
        self.installer = installer.copy()
        self.package = package.copy()
        self.version = version.copy()
        self.repository = repository.copy()
        self.links = List[String]()
        for link in links:
            insert_sorted(self.links, link)
        self.pending = pending

    def to_json(self) -> String:
        """The record as serde_json writes it, compactly: `links` only when there is one, `pending` only when true."""
        var out = List[UInt8]()
        _put(out, '{"installer":')
        write_json_string(out, self.installer)
        _put(out, ',"package":')
        write_json_string(out, self.package)
        _put(out, ',"version":')
        write_json_string(out, self.version)
        _put(out, ',"repository":')
        write_json_string(out, self.repository)
        if len(self.links) > 0:
            _put(out, ',"links":[')
            for i in range(len(self.links)):
                if i > 0:
                    _put(out, ",")
                write_json_string(out, self.links[i])
            _put(out, "]")
        if self.pending:
            _put(out, ',"pending":true')
        _put(out, "}")
        return String(unsafe_from_utf8=Span(out))

    @staticmethod
    def from_json(text: String) raises RecordError -> PackageRecord:
        """The record `text` holds; refused when it is not JSON, not an object, or lacks `installer`, `package`, `version`
        or `repository`."""
        var value: JsonValue
        try:
            value = parse_json_value(text)
        except e:
            raise RecordError(String(e))
        if value.kind != JSON_OBJECT:
            raise RecordError("invalid type: the record is not a map, expected struct PackageRecord")
        var links = List[String]()
        var linked = _member(value, "links")
        if linked and linked.value().kind != JSON_NULL:
            if linked.value().kind != JSON_ARRAY:
                raise RecordError("invalid type: `links` is not a sequence")
            for item in linked.value().children:
                if item.kind != JSON_STRING:
                    raise RecordError("invalid type: a link is not a string")
                insert_sorted(links, item.text)
        var pending = False
        var pended = _member(value, "pending")
        if pended and pended.value().kind != JSON_NULL:
            if pended.value().kind != JSON_BOOL:
                raise RecordError("invalid type: `pending` is not a boolean")
            pending = pended.value().bool_val
        return PackageRecord(
            _required(value, "installer"),
            _required(value, "package"),
            _required(value, "version"),
            _required(value, "repository"),
            links,
            pending,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.installer == other.installer
            and self.package == other.package
            and self.version == other.version
            and self.repository == other.repository
            and self.links == other.links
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


def _required(obj: JsonValue, key: String) raises RecordError -> String:
    """The string member `key`; absent is `missing field`."""
    var member = _member(obj, key)
    if not member:
        raise RecordError("missing field `" + key + "`")
    if member.value().kind != JSON_STRING:
        raise RecordError("invalid type: `" + key + "` is not a string, expected a string")
    return member.value().text.copy()


trait Records(Copyable, Deinitable, Movable):
    """The services' records, as `placed.json` keeps them."""

    def load(self, service: ServiceName) raises RecordError -> Optional[PackageRecord]:
        """The record of `service`, if any."""
        ...

    def save(self, service: ServiceName, record: PackageRecord) raises RecordError:
        """Writes the record of `service`, durably before it returns."""
        ...

    def clear(self, service: ServiceName) raises RecordError:
        """Drops the record of `service`, durably before it returns."""
        ...

    def holder(self, package: String, service: ServiceName) raises RecordError -> Optional[ServiceName]:
        """The service other than `service` whose record names `package`, if any."""
        ...
