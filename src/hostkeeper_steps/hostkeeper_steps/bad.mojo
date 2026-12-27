# =============================================================================
# bad.mojo -- the local list of bad versions of the updater itself.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/bad.rs (design section 6.6): a version
# whose new binary could not start, and that the fallback put the previous binary
# back from, is kept here so that the daemon never runs an order for it again,
# whatever order replaced its step record since.
#
# The file is `<state-dir>/<service>/bad-versions`, a JSON object, mode 0600,
# written durably (temporary file, fsync, rename, directory fsync):
#
#     {"schema":1,"versions":["1.5.0"]}
#
# The format is additive (AGENTS.md B8): a key this reader does not know is kept as
# it is when the file is written again, and a newer `schema` is read for its
# `versions` all the same. A file that is not such an object is an error naming the
# file, never read as an empty list. A version is never removed here but by the cap:
# the list keeps the last `MAX_BAD_VERSIONS` versions added, the oldest dropped
# first.
#
# Deviations from the Rust:
#   * The text of a file that is not a list is komira's parse message, or serde's
#     message for a derive (`missing field \`versions\``, `invalid type: ...`), as
#     `_json` words them; only the file's path is part of what the tests pin.
#   * the `rest` of `Shape` (serde's flattened `Map<String, Value>`) is two lists, the keys
#     in the order the file had them and their values; the write puts every key
#     in byte order, as a `BTreeMap` writes it, and the object is written by hand
#     (the text of `serde_json::Value::to_string`: compact, `write_json_string`
#     for every string).
#   * `write_private` is `_sys.write_private`.
# =============================================================================

from json import JSON_STRING, JsonValue, write_json_string

from hostkeeper_steps._json import JsonShape, expect_object, parse, req_array
from hostkeeper_steps._sys import IoError, join, read_file, write_private
from hostkeeper_steps._text import is_utf8

comptime BAD_VERSIONS_FILE = "bad-versions"
"""The file's name in the state directory."""
comptime BAD_VERSIONS_SCHEMA: UInt32 = 1
"""The schema this binary writes."""
comptime MAX_BAD_VERSIONS: Int = 64
"""The most versions the list keeps."""


struct BadVersionsError(Copyable, Equatable, Movable, Writable):
    """Why the list could not be read or written."""

    comptime IO: Int = 0
    """The file could not be read or written (`path`, `io`)."""
    comptime GARBAGE: Int = 1
    """The file is there and is not a list of bad versions (`path`, `why`)."""
    var kind: Int
    """Which: `IO` or `GARBAGE`."""
    var path: String
    """The file."""
    var io: IoError
    """`IO`: the cause."""
    var why: String
    """`GARBAGE`: what is wrong with the file."""

    def __init__(out self, kind: Int, path: String, io: IoError, why: String):
        self.kind = kind
        self.path = path.copy()
        self.io = io.copy()
        self.why = why.copy()

    @staticmethod
    def from_io(path: String, io: IoError) -> Self:
        """The file `path` could not be used, for the reason `io`."""
        return Self(Self.IO, path, io, String())

    @staticmethod
    def garbage(path: String, why: String) -> Self:
        """The file `path` is not a list of bad versions: `why`."""
        return Self(Self.GARBAGE, path, IoError.other(String()), why)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write("cannot use the list of bad versions ", self.path, ": ", self.io)
        else:
            writer.write(self.path, " is not a list of bad versions: ", self.why)


def _quoted(text: String) -> String:
    """`text` as a JSON string, quotes included."""
    var out = List[UInt8]()
    write_json_string(out, text)
    return String(unsafe_from_utf8=Span(out))


def _less(a: String, b: String) -> Bool:
    """Whether `a` sorts before `b` by their bytes."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    for i in range(min(len(x), len(y))):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


struct BadVersions(Copyable, Movable):
    """The local list of bad versions in one state directory."""

    var _path: String
    var _versions: List[String]
    var _rest_keys: List[String]
    var _rest_values: List[JsonValue]

    def __init__(
        out self,
        var path: String,
        var versions: List[String],
        var rest_keys: List[String],
        var rest_values: List[JsonValue],
    ):
        self._path = path^
        self._versions = versions^
        self._rest_keys = rest_keys^
        self._rest_values = rest_values^

    @staticmethod
    def load(dir: String) raises BadVersionsError -> BadVersions:
        """The list in the state directory `dir`; empty when the file is not there."""
        var path = join(dir, String(BAD_VERSIONS_FILE))
        var bytes: List[UInt8]
        try:
            bytes = read_file(path)
        except e:
            if e.kind == IoError.NOT_FOUND:
                return BadVersions(path^, List[String](), List[String](), List[JsonValue]())
            raise BadVersionsError.from_io(path, e)
        if not is_utf8(Span(bytes)):
            raise BadVersionsError.garbage(path, "invalid unicode code point")
        var value: JsonValue
        var versions = List[String]()
        try:
            value = parse(String(unsafe_from_utf8=Span(bytes)))
            expect_object(value, "struct Shape")
            var listed = req_array(value, "versions")
            for i in range(len(listed.children)):
                if listed.children[i].kind != JSON_STRING:
                    raise JsonShape.invalid_type(listed.children[i], "a string")
                versions.append(listed.children[i].text.copy())
        except e:
            raise BadVersionsError.garbage(path, String(e))
        var keys = List[String]()
        var values = List[JsonValue]()
        for i in range(len(value.obj_keys)):
            var key = value.obj_keys[i].copy()
            var seen = key == "versions"
            for k in keys:
                if k == key:
                    seen = True
            if not seen:
                keys.append(key^)
                values.append(value.children[i].copy())
        return BadVersions(path^, versions^, keys^, values^)

    def path(self) -> String:
        """The file."""
        return self._path.copy()

    def versions(self) -> List[String]:
        """The versions, oldest first."""
        return self._versions.copy()

    def contains(self, version: String) -> Bool:
        """Whether `version` is bad here."""
        for bad in self._versions:
            if bad == version:
                return True
        return False

    def _text(self) -> String:
        """The list as the file holds it: one compact object, every key in byte order."""
        var keys = List[String]()
        var values = List[String]()
        var has_schema = False
        for i in range(len(self._rest_keys)):
            keys.append(self._rest_keys[i].copy())
            values.append(self._rest_values[i].serialize())
            if self._rest_keys[i] == "schema":
                has_schema = True
        if not has_schema:
            # A newer file keeps its schema: this binary changed only `versions` in it.
            keys.append("schema")
            values.append(String(BAD_VERSIONS_SCHEMA))
        var listed = String("[")
        for i in range(len(self._versions)):
            if i > 0:
                listed += ","
            listed += _quoted(self._versions[i])
        listed += "]"
        keys.append("versions")
        values.append(listed^)
        # An insertion sort: a handful of keys.
        for i in range(1, len(keys)):
            var j = i
            while j > 0 and _less(keys[j], keys[j - 1]):
                var key = keys[j].copy()
                keys[j] = keys[j - 1].copy()
                keys[j - 1] = key^
                var value = values[j].copy()
                values[j] = values[j - 1].copy()
                values[j - 1] = value^
                j -= 1
        var out = String("{")
        for i in range(len(keys)):
            if i > 0:
                out += ","
            out += _quoted(keys[i]) + ":" + values[i]
        out += "}"
        return out^

    def add(mut self, version: String) raises BadVersionsError -> Bool:
        """Adds `version` and writes the list, durably: `False`, and nothing written, when it is already there. Past
        `MAX_BAD_VERSIONS`, the oldest versions are dropped. The list in memory has the version even when the write
        fails, as the Rust's has."""
        if self.contains(version):
            return False
        self._versions.append(version.copy())
        var excess = len(self._versions) - MAX_BAD_VERSIONS
        if excess > 0:
            var kept = List[String]()
            for i in range(excess, len(self._versions)):
                kept.append(self._versions[i].copy())
            self._versions = kept^
        var text = self._text()
        try:
            write_private(self._path, text.as_bytes())
        except e:
            raise BadVersionsError.from_io(self._path, e)
        return True
