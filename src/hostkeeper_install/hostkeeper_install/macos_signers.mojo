# =============================================================================
# macos_signers.mojo -- the signers file, `/etc/hostkeeper/macos-pkg.toml` (packages-repositories.md section 4.7): the SHA-256
# fingerprints of the leaf certificates a service's `.pkg` may be signed by.
#
#     # root:wheel 0644
#     signers = ["<64 hex>"]   # 1 to 4: two during a rotation's overlap
#
# The daemon reads it once at start and refuses to start on a file that is not its owner's (root's), one a group or others can
# write, one that is a link or no regular file, an unknown key, no signer, more than four, or a signer that is not 64 hex
# digits. A missing file is no error: that Mac does not announce `macos-pkg`.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/signers.rs.
#
# Deviations from the Rust: the file is opened with `open_nofollow` (`O_NOFOLLOW | O_NONBLOCK`) and read through its descriptor
# as the Rust does; the serde `deny_unknown_fields` is a check of the table's keys, which words its refusals as serde does
# (`unknown field`, `missing field`, `invalid type`); the text of a TOML syntax error is komira's, not the Rust crate's; an
# error is one struct with a kind and the Rust `Display` text; `Signers.fingerprints` answers a copy.
# =============================================================================

from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat
from toml import TomlError, TomlKind, parse_toml

from hostkeeper_steps._sys import IoError

from hostkeeper_install._sys import fstat_fd, open_nofollow, read_up_to
from hostkeeper_install._text import is_utf8

comptime SIGNERS_FILE = "/etc/hostkeeper/macos-pkg.toml"
"""Where the daemon reads the signers."""
comptime MAX_SIGNERS: Int = 4
"""The most signers a file names."""
comptime MAX_SIGNERS_BYTES: UInt64 = 16 * 1024
"""The largest file read."""


struct Fingerprint(Copyable, Equatable, Movable, Writable):
    """A leaf certificate's SHA-256 fingerprint: 64 lower-case hex digits."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked.copy()

    @staticmethod
    def parse(text: String) -> Optional[Fingerprint]:
        """`text` as a fingerprint, when it is 64 hex digits of either case."""
        var bytes = text.as_bytes()
        if len(bytes) != 64:
            return None
        var out = String()
        for b in bytes:
            if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
                out += chr(Int(b))
            elif b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
                out += chr(Int(b))
            elif b >= UInt8(ord("A")) and b <= UInt8(ord("F")):
                out += chr(Int(b) + 32)
            else:
                return None
        return Optional[Fingerprint](Fingerprint(_checked=out))

    def as_str(self) -> String:
        """The 64 lower-case hex digits."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


struct SignersError(Copyable, Equatable, Movable, Writable):
    """Why the signers file was refused."""

    comptime LINK: Int = 0
    comptime NOT_REGULAR: Int = 1
    comptime WRONG_OWNER: Int = 2
    comptime WRITABLE_BY_OTHERS: Int = 3
    comptime TOO_LARGE: Int = 4
    comptime UNREADABLE: Int = 5
    comptime SYNTAX: Int = 6
    comptime NO_SIGNER: Int = 7
    comptime TOO_MANY: Int = 8
    comptime BAD_SIGNER: Int = 9
    var kind: Int
    """Which refusal this is."""
    var text: String
    """`UNREADABLE`, `SYNTAX`: what was said; `BAD_SIGNER`: the value."""
    var found: Int
    """`WRONG_OWNER`: the file's owner; `WRITABLE_BY_OTHERS`: its mode; `TOO_MANY`: the count."""
    var expected: Int
    """`WRONG_OWNER`: the owner the file must have."""

    def __init__(out self, kind: Int, text: String, found: Int, expected: Int):
        self.kind = kind
        self.text = text.copy()
        self.found = found
        self.expected = expected

    @staticmethod
    def link() -> Self:
        return Self(Self.LINK, String(), 0, 0)

    @staticmethod
    def not_regular() -> Self:
        return Self(Self.NOT_REGULAR, String(), 0, 0)

    @staticmethod
    def wrong_owner(found: Int, expected: Int) -> Self:
        return Self(Self.WRONG_OWNER, String(), found, expected)

    @staticmethod
    def writable_by_others(found: Int) -> Self:
        return Self(Self.WRITABLE_BY_OTHERS, String(), found, 0)

    @staticmethod
    def too_large() -> Self:
        return Self(Self.TOO_LARGE, String(), 0, 0)

    @staticmethod
    def unreadable(text: String) -> Self:
        return Self(Self.UNREADABLE, text, 0, 0)

    @staticmethod
    def syntax(text: String) -> Self:
        return Self(Self.SYNTAX, text, 0, 0)

    @staticmethod
    def no_signer() -> Self:
        return Self(Self.NO_SIGNER, String(), 0, 0)

    @staticmethod
    def too_many(count: Int) -> Self:
        return Self(Self.TOO_MANY, String(), count, 0)

    @staticmethod
    def bad_signer(text: String) -> Self:
        return Self(Self.BAD_SIGNER, text, 0, 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.text == other.text
            and self.found == other.found
            and self.expected == other.expected
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.LINK:
            writer.write("is a link")
        elif self.kind == Self.NOT_REGULAR:
            writer.write("is not a regular file")
        elif self.kind == Self.WRONG_OWNER:
            writer.write("is owned by uid ", self.found, ", not ", self.expected)
        elif self.kind == Self.WRITABLE_BY_OTHERS:
            writer.write("has mode ", _octal(self.found), ", which a group or others can write")
        elif self.kind == Self.TOO_LARGE:
            writer.write("is larger than ", MAX_SIGNERS_BYTES, " bytes")
        elif self.kind == Self.UNREADABLE:
            writer.write("cannot be read: ", self.text)
        elif self.kind == Self.SYNTAX:
            writer.write("is not TOML of the signers file: ", self.text)
        elif self.kind == Self.NO_SIGNER:
            writer.write("names no signer")
        elif self.kind == Self.TOO_MANY:
            writer.write("names ", self.found, " signers, more than ", MAX_SIGNERS)
        else:
            writer.write('names "', self.text, '", which is not 64 hex digits')


def _octal(value: Int) -> String:
    if value == 0:
        return "0"
    var digits = String()
    var rest = value
    while rest > 0:
        var prefixed = chr(ord("0") + rest % 8) + digits
        digits = prefixed^
        rest //= 8
    return digits^


struct Signers(Copyable, Movable):
    """The host's signers: 1 to `MAX_SIGNERS` fingerprints."""

    var _list: List[Fingerprint]

    def __init__(out self, var list: List[Fingerprint]):
        self._list = list^

    @staticmethod
    def new(var fingerprints: List[Fingerprint]) raises SignersError -> Signers:
        """`fingerprints` as the host's signers, when there are 1 to `MAX_SIGNERS`."""
        var n = len(fingerprints)
        if n == 0:
            raise SignersError.no_signer()
        if n > MAX_SIGNERS:
            raise SignersError.too_many(n)
        return Signers(fingerprints^)

    def names(self, leaf: Fingerprint) -> Bool:
        """Whether `leaf` is one of them."""
        for known in self._list:
            if known == leaf:
                return True
        return False

    def fingerprints(self) -> List[Fingerprint]:
        """The fingerprints, in the file's order."""
        return self._list.copy()


def load(path: String, owner_uid: UInt32) raises SignersError -> Optional[Signers]:
    """Reads the signers file at `path`, which `owner_uid` (0 on a host) must own. `None`: no file there."""
    var file: OwnedFd
    var stat: FileStat
    try:
        file = open_nofollow(path)
        stat = fstat_fd(file)
    except e:
        if e.kind == IoError.NOT_FOUND:
            return None
        if e.is_link_loop():
            raise SignersError.link()
        raise SignersError.unreadable(String(e))
    if stat.kind != FileKind.REGULAR:
        raise SignersError.not_regular()
    if stat.uid != owner_uid:
        raise SignersError.wrong_owner(Int(stat.uid), Int(owner_uid))
    var mode = stat.mode & 0o7777
    if mode & 0o022 != 0:
        raise SignersError.writable_by_others(mode)
    var bytes: List[UInt8]
    try:
        bytes = read_up_to(file, MAX_SIGNERS_BYTES + 1)
    except e:
        raise SignersError.unreadable(String(e))
    if UInt64(len(bytes)) > MAX_SIGNERS_BYTES:
        raise SignersError.too_large()
    return Optional[Signers](parse(Span(bytes)))


struct _Read(Movable):
    """What the signers file's table holds: the texts of its `signers`, or the problem with it."""

    var found: List[String]
    var problem: String

    def __init__(out self):
        self.found = List[String]()
        self.problem = String()


def _read_table(bytes: Span[UInt8, _]) raises TomlError -> _Read:
    var out = _Read()
    var table = parse_toml(bytes)
    var keys = table.keys()
    for key in keys:
        if key != "signers":
            out.problem = "unknown field `" + key + "`, expected `signers`"
            return out^
    if not table.has("signers"):
        out.problem = "missing field `signers`"
        return out^
    ref list = table.get("signers")
    if list.kind() != TomlKind.ARRAY:
        out.problem = "invalid type: signers is not a sequence, expected a sequence"
        return out^
    for i in range(len(list)):
        ref item = list.at(i)
        if item.kind() != TomlKind.STRING:
            out.problem = "invalid type: a signer is not a string, expected a string"
            return out^
        out.found.append(item.as_string())
    return out^


def parse(bytes: Span[UInt8, _]) raises SignersError -> Signers:
    """The signers of a file's bytes."""
    if not is_utf8(bytes):
        raise SignersError.syntax("not UTF-8 text")
    var read: _Read
    try:
        read = _read_table(bytes)
    except e:
        raise SignersError.syntax(e.message)
    if read.problem.byte_length() > 0:
        raise SignersError.syntax(read.problem)
    var fingerprints = List[Fingerprint]()
    for text in read.found:
        var one = Fingerprint.parse(text)
        if not one:
            raise SignersError.bad_signer(text)
        fingerprints.append(one.take())
    return Signers.new(fingerprints^)
