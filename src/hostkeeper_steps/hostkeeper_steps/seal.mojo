# =============================================================================
# seal.mojo -- the seal of a package version.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/seal.rs. The seal is
# `packages/<service>/<version>.seal`, written when the version was staged and
# verified, read before the version is used (docs/tree-digest.md):
#
#   {"schema":1,"tree_digest":"<64 hex>","package_digest":"<64 hex>"}
#
# `tree_digest` is the `tree_digest` of the version directory (artifact.mojo);
# `package_digest` is the SHA-256 of the package it was staged from. The format
# changes additively only (AGENTS.md B8): a reader ignores fields it does not
# know, and a change that an older reader must not take for schema 1 gets a new
# `schema`, which that reader refuses (`SealError.schema`) rather than misreads.
#
# Deviations from the Rust: serde_json's message of a text that is not JSON is
# komira's (`Seal.parse` says `not a JSON object: ` and then the parser's own
# text; bytes that are not UTF-8 say `invalid UTF-8`); of two members of one
# name the last is read, as a serde `Value` does.
# =============================================================================

from json import JSON_NUMBER, JSON_OBJECT, JSON_STRING, JsonValue, parse_uint64_text
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind

from hostkeeper_steps._json import JsonShape, parse as _parse_json
from hostkeeper_steps._sys import IoError, fstat_fd, open_nofollow, read_some
from hostkeeper_steps._text import is_utf8

comptime SEAL_SCHEMA: UInt64 = 1
"""The one schema of seal this release reads and writes."""

comptime MAX_SEAL_BYTES: UInt64 = 4096
"""The largest seal read: a schema-1 seal is 177 bytes, so a larger one is not a seal. Read from a path that may be a
link or a FIFO, so it is read with a bound."""


def _open_seal(path: String) raises IoError -> OwnedFd:
    """Opens the seal at `path` without following a link and without waiting on a FIFO."""
    try:
        return open_nofollow(path, True)
    except e:
        if e.is_link_loop():
            raise IoError.own(IoError.INVALID_DATA, "the seal is a link")
        raise e.copy()


def read_seal(path: String) raises IoError -> List[UInt8]:
    """The bytes of the seal at `path`, which must be a regular file of at most `MAX_SEAL_BYTES`.

    The path is opened without following a link and without waiting for a writer (a FIFO there must not hang the
    daemon), then looked at through the descriptor it opened: a link, a FIFO, a directory or a file that is too large
    is an `IoError` of kind `INVALID_DATA`, not a seal. One that is not there is `NOT_FOUND`, as `fs::read` says.
    """
    var fd = _open_seal(path)
    if fstat_fd(fd).kind != FileKind.REGULAR:
        raise IoError.own(IoError.INVALID_DATA, "the seal is not a regular file")
    var limit = Int(MAX_SEAL_BYTES) + 1
    var bytes = List[UInt8]()
    var chunk = List[UInt8]()
    while len(bytes) < limit:
        if read_some(fd, chunk, limit - len(bytes)) == 0:
            break
        bytes.extend(Span(chunk))
    if len(bytes) > Int(MAX_SEAL_BYTES):
        raise IoError.own(IoError.INVALID_DATA, "the seal is larger than " + String(MAX_SEAL_BYTES) + " bytes")
    return bytes^


struct SealError(Copyable, Equatable, Movable, Writable):
    """Why a seal is not usable."""

    comptime UNREADABLE: Int = 0
    """The seal cannot be read as a schema-1 seal (`text` says why)."""
    comptime SCHEMA: Int = 1
    """The seal is of a schema this release does not read (`found`)."""
    comptime BAD_DIGEST: Int = 2
    """A digest is not a SHA-256 of 64 lower-case hex digits (`text` is the digest given)."""
    var kind: Int
    """Which refusal this is."""
    var text: String
    """Why the seal is unreadable, or the digest that is refused."""
    var found: UInt64
    """The schema of the seal, for `SCHEMA`."""

    def __init__(out self, kind: Int, text: String, found: UInt64):
        self.kind = kind
        self.text = text.copy()
        self.found = found

    @staticmethod
    def unreadable(why: String) -> Self:
        """The seal cannot be read: `why`."""
        return Self(Self.UNREADABLE, why, UInt64(0))

    @staticmethod
    def schema(found: UInt64) -> Self:
        """The seal has the schema `found`."""
        return Self(Self.SCHEMA, String(), found)

    @staticmethod
    def bad_digest(digest: String) -> Self:
        """`digest` is not a SHA-256 of 64 lower-case hex digits."""
        return Self(Self.BAD_DIGEST, digest, UInt64(0))

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text and self.found == other.found

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNREADABLE:
            writer.write("the seal cannot be read: ", self.text)
        elif self.kind == Self.SCHEMA:
            writer.write("the seal has schema ", self.found, "; this release reads schema ", SEAL_SCHEMA, " only")
        else:
            writer.write(self.text, " is not a SHA-256 of 64 lower-case hex digits")


def _is_digest(text: String) -> Bool:
    """Whether `text` is 64 lower-case hex digits."""
    if text.byte_length() != 64:
        return False
    for b in text.as_bytes():
        if not ((b >= UInt8(ord("0")) and b <= UInt8(ord("9"))) or (b >= UInt8(ord("a")) and b <= UInt8(ord("f")))):
            return False
    return True


def _last(obj: JsonValue, key: String) -> Optional[JsonValue]:
    """A copy of the last member `key` of `obj`, none when `obj` is not an object or has none (`Value::get`)."""
    if obj.kind != JSON_OBJECT:
        return None
    var i = len(obj.obj_keys)
    while i > 0:
        i -= 1
        if obj.obj_keys[i] == key:
            return Optional[JsonValue](obj.children[i].copy())
    return None


def _whole_number(member: Optional[JsonValue]) -> Optional[UInt64]:
    """The member as a whole number that is not negative and fits 64 bits (`Value::as_u64`), none when it is not one."""
    if not member:
        return None
    var value = member.value().copy()
    if value.kind != JSON_NUMBER or not value.is_integral_number() or value.text.startswith("-"):
        return None
    try:
        return Optional[UInt64](parse_uint64_text(value.text))
    except:
        return None


def _digest_of(value: JsonValue, key: String) raises SealError -> String:
    """The member `key` of the seal: a string of 64 lower-case hex digits."""
    var member = _last(value, key)
    if member and member.value().kind == JSON_STRING and _is_digest(member.value().text):
        return member.value().text.copy()
    raise SealError.unreadable("no " + key + " of 64 lower-case hex digits")


struct Seal(Copyable, Equatable, Movable):
    """The seal of a package version: the digest of its tree and of the package it was staged from."""

    var _tree_digest: String
    var _package_digest: String

    def __init__(out self, *, var _tree: String, var _package: String):
        self._tree_digest = _tree^
        self._package_digest = _package^

    @staticmethod
    def new(tree_digest: String, package_digest: String) raises SealError -> Seal:
        """A seal of the two digests, each of which must be 64 lower-case hex digits (`SealError.bad_digest` names the
        first that is not, the tree's first)."""
        if not _is_digest(tree_digest):
            raise SealError.bad_digest(tree_digest)
        if not _is_digest(package_digest):
            raise SealError.bad_digest(package_digest)
        return Seal(_tree=tree_digest.copy(), _package=package_digest.copy())

    def tree_digest(self) -> String:
        """The digest of the version directory, lower-case hex."""
        return self._tree_digest.copy()

    def package_digest(self) -> String:
        """The SHA-256 of the package the version was staged from, lower-case hex."""
        return self._package_digest.copy()

    def to_json(self) -> String:
        """The seal as it is written to `<version>.seal`: no space, no line feed, the keys in this order."""
        return (
            '{"schema":'
            + String(SEAL_SCHEMA)
            + ',"tree_digest":"'
            + self._tree_digest
            + '","package_digest":"'
            + self._package_digest
            + '"}'
        )

    @staticmethod
    def parse(bytes: Span[UInt8, _]) raises SealError -> Seal:
        """Reads a seal of schema 1. A field it does not know is ignored; a schema it does not read is
        `SealError.schema` (looked at before the digests, so a newer seal is never taken for a damaged one); anything
        else wrong is `SealError.unreadable`."""
        if not is_utf8(bytes):
            raise SealError.unreadable("not a JSON object: invalid UTF-8")
        var value: JsonValue
        try:
            value = _parse_json(String(unsafe_from_utf8=bytes))
        except e:
            raise SealError.unreadable("not a JSON object: " + e.message)
        var schema = _whole_number(_last(value, "schema"))
        if not schema:
            raise SealError.unreadable("no whole-number schema")
        if schema.value() != SEAL_SCHEMA:
            raise SealError.schema(schema.value())
        var tree = _digest_of(value, "tree_digest")
        var package = _digest_of(value, "package_digest")
        return Seal.new(tree, package)

    def __eq__(self, other: Self) -> Bool:
        return self._tree_digest == other._tree_digest and self._package_digest == other._package_digest

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
