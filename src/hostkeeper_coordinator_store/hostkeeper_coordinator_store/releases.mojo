# =============================================================================
# releases.mojo -- the release a version was set with, as the store keeps and reads it.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/releases.rs: `Release` (a set's targets, each platform's list of
# artifacts in CI's order of preference, and the digest of the release index set with them), its stored JSON
# (`to_json`: `{"targets": {...}, "release_index_digest": "..."}`, the digest only when there is one) and its reader
# (`read`), and `Book` and `Books` (the releases of a service by version, and of every service by name).
#
# The targets are proto3 canonical JSON in Rust (prost-reflect writes and reads a `TargetList`). The Mojo proto
# package has no proto3 JSON codec, so a release here keeps the canonical JSON verbatim: `targets` is the object
# `{platform: list}` with every object's members in key order (as serde_json's `Map` writes them), and nothing is
# decoded into a `TargetList`. `read` judges each platform's list against the schema of `TargetList` (`_reads`, below:
# the field names in both spellings, the scalar types, a field it does not know skipped and kept), which is what Rust's
# `DynamicMessage::deserialize` with `deny_unknown_fields(false)` refuses. Two releases are one when their canonical
# targets are the same text and they name the same index digest (Rust compares the protobuf encoding of the decoded
# lists, so a field a build does not know is ignored there and compared here).
#
# `record` is `record_release` (the cap `MAX_REGISTRY` and the eviction past it, as the registry's, with a `Keep`).
# Not ported (service logic the store does not call, or the files backend, which is not ported): `checked`,
# `audit_reason`, `releases_path`, `encode_file`, `parse_file`, `parse_file_by`, `target_list`, and the typed
# `Targets` map with `Release::targets()`.
# =============================================================================

from json import JsonValue, parse_int64_text, parse_uint64_text
from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import JsonError, ObjectWriter, member, write_text
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.registry import Digest, Keep, MAX_REGISTRY, oldest_droppable


# =============================================================================
# The canonical form: every object's members in key order.
# =============================================================================


def _key_at(obj: JsonValue, i: Int) -> String:
    """The name of member `i` of the object `obj` (komira raises only for an index out of range)."""
    try:
        return obj.key_at(i)
    except:
        return String()


def _value_at(obj: JsonValue, i: Int) -> JsonValue:
    """The value of member `i` of the object `obj` (komira raises only for an index out of range)."""
    try:
        return obj.value_at(i)
    except:
        return JsonValue.null()


def _element_at(array: JsonValue, i: Int) -> JsonValue:
    """Element `i` of the array `array` (komira raises only for an index out of range)."""
    try:
        return array.element_at(i)
    except:
        return JsonValue.null()


def _push(mut array: JsonValue, var value: JsonValue):
    """Appends `value` to `array`, an array from `empty_array()` (komira refuses only a non-array)."""
    try:
        array.push(value^)
    except:
        pass


def canonical_json(value: JsonValue) -> JsonValue:
    """`value` with the members of every object in the order of the bytes of their names, a name written twice its
    last value, as `serde_json::Value` holds and writes it; arrays keep their order."""
    if value.is_object():
        var out = ObjectWriter(True)
        for i in range(value.num_members()):
            out.put(_key_at(value, i), canonical_json(_value_at(value, i)))
        return out^.build()
    if value.is_array():
        var out = JsonValue.empty_array()
        for i in range(value.array_len()):
            _push(out, canonical_json(_element_at(value, i)))
        return out^
    return value.copy()


# =============================================================================
# The schema of `TargetList` (hostkeeper/release/v1/release.proto), as a table of text.
# =============================================================================

comptime _STRING: Int = 115  # `s`
comptime _UINT64: Int = 117  # `u`
comptime _INT64: Int = 105  # `i`
comptime _UINT32: Int = 119  # `w`
comptime _DOUBLE: Int = 100  # `d`
comptime _BOOL: Int = 98  # `b`
comptime _MESSAGE: Int = 109  # `m`

comptime _SINGLE: Int = 0
comptime _REPEATED: Int = 1
comptime _MAP: Int = 2


struct _Field(Copyable, Movable):
    """One field of a message: both names proto3 JSON reads it by, its type and its shape."""

    var proto_name: String
    var json_name: String
    var kind: Int
    var message: Int
    var shape: Int
    var oneof: Bool

    def __init__(out self, var proto_name: String, var json_name: String, kind: Int, message: Int, shape: Int, oneof: Bool):
        self.proto_name = proto_name^
        self.json_name = json_name^
        self.kind = kind
        self.message = message
        self.shape = shape
        self.oneof = oneof


def _spec(message: Int) -> String:
    """The fields of message `message`: `name:kind` with kind `s` string, `u` uint64, `i` int64, `w` uint32, `d`
    double, `b` bool or `m<n>` message n, then `*` for repeated, `%` for a map of string to the message, `^` for a
    member of a oneof. Messages: 0 TargetList, 1 Target, 2 Blob, 3 Location, 4 Manifest, 5 Readiness, 6 Hook,
    7 StepBounds, 8 InstallerBounds, 9 Place, 10 Param, 11 Container, 12 Port, 13 Volume."""
    if message == 0:
        return "entries:m1*"
    if message == 1:
        return "installer:s locations:m3* digest:s bytes:u attestation:m2 manifest:m4 repository:s package_version:s"
    if message == 2:
        return "digest:s bytes:u locations:m3*"
    if message == 3:
        return "store:s locator:s"
    if message == 4:
        return (
            "package:s hook:m6 run:s* health_url:s place:m9* params:m10% min_hostkeeper:s containers:m11*"
            " installer_bounds:m8 readiness:m5"
        )
    if message == 5:
        return "restart_after_secs:u max_restarts_per_hour:w"
    if message == 6:
        return (
            "command:s* boot:s timeout_secs:m7 verify_deadline_secs:u promotion_ceiling_secs:u cleanup_retries:w"
            " drain:s resume:s rollback_defer_secs:u"
        )
    if message == 7:
        return "prepare:u cutover:u verify:u rollback:u cleanup:u uninstall:u"
    if message == 8:
        return "stage_secs:u activate_secs:u remove_secs:u"
    if message == 9:
        return "kind:s source:s path:s"
    if message == 10:
        return "text:s^ integer:i^ float:d^ flag:b^"
    if message == 11:
        return "unit:s args:s* ports:m12* volumes:m13*"
    if message == 12:
        return "host:w container:w loopback_only:b"
    return "host_path:s container_path:s read_only:b"


def _camel(name: String) -> String:
    """The proto3 JSON name of the field `name`: its underscores gone, the letter after each upper case."""
    var out = String()
    var upper = False
    var bytes = name.as_bytes()
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if b == 95:
            upper = True
        elif upper:
            out += chr(b - 32)
            upper = False
        else:
            out += chr(b)
    return out^


def _field_of(token: String) -> _Field:
    """The field `token` of a spec spells (`name:kind` and its marks)."""
    var bytes = token.as_bytes()
    var colon = 0
    while Int(bytes[colon]) != 58:
        colon += 1
    var name = String(token[byte=0:colon])
    var kind = Int(bytes[colon + 1])
    var message = 0
    var shape = _SINGLE
    var oneof = False
    for i in range(colon + 2, len(bytes)):
        var b = Int(bytes[i])
        if b >= 48 and b <= 57:
            message = message * 10 + (b - 48)
        elif b == 42:
            shape = _REPEATED
        elif b == 37:
            shape = _MAP
        else:
            oneof = True
    return _Field(name.copy(), _camel(name), kind, message, shape, oneof)


def _fields(message: Int) -> List[_Field]:
    """The fields of message `message`."""
    var out = List[_Field]()
    var tokens = _spec(message).split(" ")
    for i in range(len(tokens)):
        out.append(_field_of(String(tokens[i])))
    return out^


# =============================================================================
# Reading a list as proto3 JSON.
# =============================================================================


def _integer_reads(value: JsonValue, kind: Int) -> Bool:
    """Whether `value` is a 64 or 32 bit integer as proto3 JSON writes one (a number, or a string of the digits)."""
    if not (value.is_string() or value.is_number()):
        return False
    try:
        if kind == _INT64:
            _ = parse_int64_text(value.text)
        else:
            var wide = parse_uint64_text(value.text)
            if kind == _UINT32 and wide > UInt64(4294967295):
                return False
        return True
    except:
        return False


def _scalar_reads(value: JsonValue, kind: Int) -> Bool:
    """Whether `value` is a value of the scalar type `kind`."""
    if kind == _STRING:
        return value.is_string()
    if kind == _BOOL:
        return value.is_bool()
    if kind == _DOUBLE:
        if value.is_string():
            return value.text == "NaN" or value.text == "Infinity" or value.text == "-Infinity"
        return value.is_number()
    return _integer_reads(value, kind)


def _reads(value: JsonValue, kind: Int, message: Int, shape: Int) -> Bool:
    """Whether `value` reads as proto3 JSON of the type: a scalar `kind`, or message number `message`, once
    (`_SINGLE`), as a list of them (`_REPEATED`) or as a map of string to them (`_MAP`). A member a message does not
    know is skipped, a field of a message given as `null` is its default, a field named in both spellings or a oneof
    with two members set is refused."""
    if shape == _REPEATED:
        if not value.is_array():
            return False
        for i in range(value.array_len()):
            if not _reads(_element_at(value, i), kind, message, _SINGLE):
                return False
        return True
    if shape == _MAP:
        if not value.is_object():
            return False
        for i in range(value.num_members()):
            if not _reads(_value_at(value, i), kind, message, _SINGLE):
                return False
        return True
    if kind != _MESSAGE:
        return _scalar_reads(value, kind)
    if not value.is_object():
        return False
    var fields = _fields(message)
    var seen = List[Int]()
    var oneofs = 0
    for i in range(value.num_members()):
        var name = _key_at(value, i)
        for f in range(len(fields)):
            if fields[f].proto_name != name and fields[f].json_name != name:
                continue
            var given = _value_at(value, i)
            if given.is_null():
                break
            if f in seen:
                return False
            seen.append(f)
            if fields[f].oneof:
                oneofs += 1
            if not _reads(given, fields[f].kind, fields[f].message, fields[f].shape):
                return False
            break
    return oneofs <= 1


def _list_reads(list: JsonValue) -> Bool:
    """Whether `list` is a `TargetList` as proto3 JSON."""
    return _reads(list, _MESSAGE, 0, _SINGLE)


# =============================================================================
# Release.
# =============================================================================


def _digest_equal(a: Optional[Digest], b: Optional[Digest]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not Bool(a) and not Bool(b)


struct Release(Copyable, Equatable, Movable):
    """The release a version was set with: for each platform (by the platform's spelling) its list of artifacts in
    CI's order of preference, as proto3 canonical JSON, and the digest of the release index set with them, if any.
    The JSON is kept as it was made or read, a field this build does not know included, and written back as it was."""

    var targets: JsonValue
    """The targets: `{platform: {"entries": [...]}}`, every object's members in key order."""
    var index_digest: Optional[Digest]
    """The digest of the release index set with the targets."""

    def __init__(out self, var targets: JsonValue, var index_digest: Optional[Digest]):
        """A release of `targets` already canonical (`canonical_json`) and judged (`read` and `new` do both)."""
        self.targets = targets^
        self.index_digest = index_digest^

    @staticmethod
    def new(targets: JsonValue, var index_digest: Optional[Digest]) raises JsonError -> Self:
        """The release of `targets`, the object `{platform: list}` in proto3 canonical JSON, set with the index of
        SHA-256 `index_digest`, if any. A platform's list that does not read is refused as `read` refuses it."""
        var canonical = canonical_json(targets)
        if not canonical.is_object():
            raise JsonError("no targets")
        _check_targets(canonical)
        return Self(canonical^, index_digest^)

    def to_json(self) -> JsonValue:
        """The release as it is stored: `{"release_index_digest": "...", "targets": {...}}` (members in key order),
        the digest only when there is one."""
        var out = ObjectWriter(True)
        out.put("targets", self.targets.copy())
        if self.index_digest:
            out.put("release_index_digest", self.index_digest.value().to_json())
        return out^.build()

    @staticmethod
    def read(value: JsonValue) raises JsonError -> Self:
        """The release stored as `value`. A key or a field this build's schema does not know is kept as read.
        The error is Rust's text: `no targets` (no `targets` object), `the list of <platform> does not read`, or
        `a release_index_digest that is no digest`."""
        var canonical = canonical_json(value)
        var targets = Optional[JsonValue]()
        if canonical.is_object():
            targets = member(canonical, "targets", False)
        if not targets or not targets.value().is_object():
            raise JsonError("no targets")
        var json = targets.take()
        _check_targets(json)
        var index_digest = Optional[Digest]()
        var stored = member(canonical, "release_index_digest", False)
        if stored:
            var digest = stored.take()
            if not digest.is_string():
                raise JsonError("a release_index_digest that is no digest")
            try:
                index_digest = Optional[Digest](Digest.parse(digest.text))
            except:
                raise JsonError("a release_index_digest that is no digest")
        return Self(json^, index_digest^)

    def __eq__(self, other: Self) -> Bool:
        return _digest_equal(self.index_digest, other.index_digest) and write_text(self.targets) == write_text(
            other.targets
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _check_targets(targets: JsonValue) raises JsonError:
    """Raises `the list of <platform> does not read` for the first platform, in key order, whose list is no
    `TargetList`."""
    for i in range(targets.num_members()):
        if not _list_reads(_value_at(targets, i)):
            raise JsonError(String("the list of ") + _key_at(targets, i) + " does not read")


comptime Book = OrderedMap[Release]
"""The releases of one service, by version (`releases::Book`)."""

comptime Books = OrderedMap[OrderedMap[Release]]
"""The releases of every service that has one, by service (`releases::Books`)."""


def record_release[K: Keep](mut book: Book, version: Version, var release: Release, keep: K):
    """Keeps `release` as the release of `version` in `book`. Past `MAX_REGISTRY` releases, the oldest that is not
    `version` and that `keep` does not keep is dropped, as the registry drops a version; when `keep` keeps them all, none
    is."""
    _ = book.insert(version.as_str(), release^)
    while len(book) > MAX_REGISTRY:
        var oldest = oldest_droppable(book.keys(), version, keep)
        if not oldest:
            return
        _ = book.remove(oldest.value().as_str())
