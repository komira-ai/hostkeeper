# =============================================================================
# grammar.mojo -- the small grammars of a release.
# =============================================================================
#
# The port of crates/hostkeeper-release/src/grammar.rs: a SHA-256 digest, an
# installer's, a store's and a repository's name, a locator, and a repository
# entry's package name and version. Lengths are bytes.
# =============================================================================

from hostkeeper_config import debug_char

comptime MAX_RELEASE_NAME: Int = 32
"""The most bytes of an installer's name, of a store's and of a repository's."""
comptime MAX_LOCATOR: Int = 1024
"""The most bytes of a locator."""
comptime MAX_PACKAGE: Int = 128
"""The most bytes of a repository entry's package name, and of its package version."""

comptime _SLASH: Int = 47
comptime _PERCENT: Int = 37
comptime _QUESTION: Int = 63
comptime _HASH: Int = 35
comptime _COLON: Int = 58
comptime _DOT: Int = 46


def _is_digit(b: Int) -> Bool:
    return b >= 48 and b <= 57


def _is_lower(b: Int) -> Bool:
    return b >= 97 and b <= 122


def _is_alpha(b: Int) -> Bool:
    return _is_lower(b) or (b >= 65 and b <= 90)


def _is_alnum(b: Int) -> Bool:
    return _is_alpha(b) or _is_digit(b)


def _in(b: Int, chars: String) -> Bool:
    var bytes = chars.as_bytes()
    for i in range(len(bytes)):
        if Int(bytes[i]) == b:
            return True
    return False


def is_sha256(text: String) -> Bool:
    """Whether `text` is a SHA-256 digest as 64 lower-case hex characters."""
    var bytes = text.as_bytes()
    if len(bytes) != 64:
        return False
    for i in range(64):
        var b = Int(bytes[i])
        if not (_is_digit(b) or (b >= 97 and b <= 102)):
            return False
    return True


def _is_name(text: String) -> Bool:
    var bytes = text.as_bytes()
    var count = len(bytes)
    if count < 1 or count > MAX_RELEASE_NAME:
        return False
    for i in range(count):
        var b = Int(bytes[i])
        if not (_is_lower(b) or _is_digit(b) or b == 45):
            return False
    return True


def is_installer_name(text: String) -> Bool:
    """Whether `text` may name an installer: 1 to 32 bytes of `[a-z0-9-]`."""
    return _is_name(text)


def is_store_name(text: String) -> Bool:
    """Whether `text` may name a store of a host's `stores.toml`: 1 to 32 bytes of `[a-z0-9-]`."""
    return _is_name(text)


def is_repository_name(text: String) -> Bool:
    """Whether `text` may name an entry of a host's repository configuration: 1 to 32 bytes of `[a-z0-9-]`."""
    return _is_name(text)


def is_package_version(text: String) -> Bool:
    """Whether `text` may be a repository entry's `package_version`: 1 to 128 bytes of `[A-Za-z0-9.+~:_-]`, a digit first.
    """
    var bytes = text.as_bytes()
    var count = len(bytes)
    if count < 1 or count > MAX_PACKAGE:
        return False
    if not _is_digit(Int(bytes[0])):
        return False
    for i in range(count):
        var b = Int(bytes[i])
        if not (_is_alnum(b) or _in(b, ".+~:_-")):
            return False
    return True


def is_package_name(text: String) -> Bool:
    """Whether `text` may be a repository entry's `manifest.package`: 1 to 128 bytes of `[A-Za-z0-9+._@-]`, a letter or digit first.
    """
    var bytes = text.as_bytes()
    var count = len(bytes)
    if count < 1 or count > MAX_PACKAGE:
        return False
    if not _is_alnum(Int(bytes[0])):
        return False
    for i in range(count):
        var b = Int(bytes[i])
        if not (_is_alnum(b) or _in(b, "+._@-")):
            return False
    return True


struct LocatorError(Copyable, ImplicitlyCopyable, Equatable, Movable, Writable):
    """Why a locator is refused, in the order the checks run."""

    comptime EMPTY: Int = 0
    """No byte at all."""
    comptime TOO_LONG: Int = 1
    """Over 1024 bytes."""
    comptime PERCENT: Int = 2
    """A `%`."""
    comptime QUERY: Int = 3
    """A `?`."""
    comptime FRAGMENT: Int = 4
    """A `#`."""
    comptime CHAR: Int = 5
    """A character outside the characters of a URL path."""
    comptime EMPTY_SEGMENT: Int = 6
    """A leading, trailing or doubled `/`."""
    comptime DOT_SEGMENT: Int = 7
    """A `.` or `..` segment."""
    comptime SCHEME: Int = 8
    """A `:` in the first segment."""

    var kind: Int
    """One of the kinds above."""
    var length: Int
    """The byte length, for `TOO_LONG`."""
    var char: String
    """The character, for `CHAR`."""

    def __init__(out self, kind: Int, length: Int, char: String):
        self.kind = kind
        self.length = length
        self.char = char.copy()

    @staticmethod
    def empty() -> Self:
        """The locator is empty."""
        return Self(Self.EMPTY, 0, "")

    @staticmethod
    def too_long(length: Int) -> Self:
        """The locator is `length` bytes."""
        return Self(Self.TOO_LONG, length, "")

    @staticmethod
    def percent() -> Self:
        """The locator holds `%`."""
        return Self(Self.PERCENT, 0, "")

    @staticmethod
    def query() -> Self:
        """The locator holds `?`."""
        return Self(Self.QUERY, 0, "")

    @staticmethod
    def fragment() -> Self:
        """The locator holds `#`."""
        return Self(Self.FRAGMENT, 0, "")

    @staticmethod
    def char_(c: String) -> Self:
        """The locator holds the character `c`, outside a URL path's."""
        return Self(Self.CHAR, 0, c)

    @staticmethod
    def empty_segment() -> Self:
        """The locator has an empty segment."""
        return Self(Self.EMPTY_SEGMENT, 0, "")

    @staticmethod
    def dot_segment() -> Self:
        """The locator has a `.` or `..` segment."""
        return Self(Self.DOT_SEGMENT, 0, "")

    @staticmethod
    def scheme() -> Self:
        """The locator reads as a scheme."""
        return Self(Self.SCHEME, 0, "")

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.EMPTY:
            writer.write("is empty")
        elif self.kind == Self.TOO_LONG:
            writer.write("is ", self.length, " bytes, more than 1024")
        elif self.kind == Self.PERCENT:
            writer.write("holds `%`; a locator takes no escape")
        elif self.kind == Self.QUERY:
            writer.write("holds `?`; a locator has no query")
        elif self.kind == Self.FRAGMENT:
            writer.write("holds `#`; a locator has no fragment")
        elif self.kind == Self.CHAR:
            writer.write(
                "holds ", debug_char(self.char), ", which is outside the characters of a URL path"
            )
        elif self.kind == Self.EMPTY_SEGMENT:
            writer.write("has an empty segment (a leading, trailing or doubled `/`)")
        elif self.kind == Self.DOT_SEGMENT:
            writer.write("has a `.` or `..` segment")
        else:
            writer.write("has a `:` in its first segment, which reads as a scheme")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _is_path_byte(b: Int) -> Bool:
    """Whether `b` is a byte of a URL path segment other than `%`: unreserved, sub-delimiter, `:` and `@`."""
    return _is_alnum(b) or _in(b, "-._~!$&'()*+,;=:@")


def check_locator(text: String) raises LocatorError:
    """Checks a locator: 1 to 1024 bytes of URL path characters, segments joined by `/`, with no scheme, no empty
    segment, no query, no fragment, no `%` and no `.` or `..` segment.
    """
    var bytes = text.as_bytes()
    var count = len(bytes)
    if count == 0:
        raise LocatorError.empty()
    if count > MAX_LOCATOR:
        raise LocatorError.too_long(count)
    var has_percent = False
    var has_query = False
    var has_fragment = False
    for i in range(count):
        var b = Int(bytes[i])
        if b == _PERCENT:
            has_percent = True
        elif b == _QUESTION:
            has_query = True
        elif b == _HASH:
            has_fragment = True
    if has_percent:
        raise LocatorError.percent()
    if has_query:
        raise LocatorError.query()
    if has_fragment:
        raise LocatorError.fragment()
    for c in text.codepoints():
        var value = Int(c.to_u32())
        if value >= 128 or not (_is_path_byte(value) or value == _SLASH):
            raise LocatorError.char_(String(c))
    # Past the character check the text is ASCII, so a byte offset is a character offset.
    var starts = List[Int]()
    var ends = List[Int]()
    var start = 0
    for i in range(count):
        if Int(bytes[i]) == _SLASH:
            starts.append(start)
            ends.append(i)
            start = i + 1
    starts.append(start)
    ends.append(count)
    for i in range(len(starts)):
        if starts[i] == ends[i]:
            raise LocatorError.empty_segment()
    for i in range(len(starts)):
        var length = ends[i] - starts[i]
        if Int(bytes[starts[i]]) == _DOT:
            if length == 1 or (length == 2 and Int(bytes[starts[i] + 1]) == _DOT):
                raise LocatorError.dot_segment()
    for at in range(starts[0], ends[0]):
        if Int(bytes[at]) == _COLON:
            raise LocatorError.scheme()
