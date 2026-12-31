# =============================================================================
# version.mojo -- the version a roll installs, validated once, here, with the
# rules the host-side wrapper applies to the same string.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/version.rs.
#
# The wrapper is the last check before `apt-get` runs as root, and the version
# is the only caller-chosen text that reaches it, so the rule is narrow: a
# Debian upstream version and revision (`[0-9]` first, then letters, digits and
# `. + ~ -`), no epoch (`:`), at most `MAX_LEN` bytes. That excludes, without
# naming them, a leading `-` (an option), a newline or NUL (a second command, a
# truncated string), whitespace, quotes and every shell metacharacter. `ERE` is
# the same rule as a POSIX extended regular expression; the wrapper matches the
# whole string against it, and `ACCEPTED` and `REJECTED` are the corpus both
# sides are tested with.
#
# In JSON a version is a string, validated on read (`Version.from_json`) and
# written as a plain string (`Version.to_json`), as serde reads and writes the
# Rust type (`#[serde(try_from = "String", into = "String")]`).
# =============================================================================

from json import JsonValue

from hostkeeper_wire._json_read import WireError, invalid_type

comptime MAX_LEN: Int = 128
"""The longest version accepted, in bytes."""

comptime ERE: StaticString = "^[0-9][A-Za-z0-9.+~-]{0,127}$"
"""The rule as a POSIX extended regular expression, anchored at both ends."""

# The kinds of `VersionError`, in the order `Version.parse` checks them.
comptime _EMPTY: Int = 0
comptime _TOO_LONG: Int = 1
comptime _FIRST_NOT_DIGIT: Int = 2
comptime _CHARACTER: Int = 3

comptime _DOT: Int = 46
comptime _PLUS: Int = 43
comptime _TILDE: Int = 126
comptime _HYPHEN: Int = 45
comptime _DIGIT_0: Int = 48
comptime _DIGIT_9: Int = 57
comptime _UPPER_A: Int = 65
comptime _UPPER_F: Int = 70
comptime _UPPER_Z: Int = 90
comptime _LOWER_A: Int = 97
comptime _LOWER_F: Int = 102
comptime _LOWER_G: Int = 103
comptime _LOWER_Z: Int = 122


def ACCEPTED() -> List[String]:
    """Versions every implementation of the rule must accept."""
    var out = List[String]()
    out.append("1")
    out.append("0.1.0")
    out.append("1.2.3-1")
    out.append("1.2.3~rc1-1")
    out.append("20261021.1+git9ba38c2-2")
    out.append("7.0.0-1~deb12u1")
    return out^


def REJECTED() -> List[String]:
    """Strings every implementation of the rule must refuse, each a way the rule could be loosened by mistake."""
    var out = List[String]()
    out.append("")
    out.append("-1.0")
    out.append("--version")
    out.append("-o Dpkg::Options::=--force-all")
    out.append("1.0\n")
    out.append("\n1.0")
    out.append("1.0\nfoo")
    out.append("1.0\r")
    out.append(String("1.0") + chr(0))
    out.append(String("1.0") + chr(0) + "foo")
    out.append("1:2.0")
    out.append("0:1.0")
    out.append(" 1.0")
    out.append("1.0 ")
    out.append("1.0 2.0")
    out.append("1.0\t")
    out.append("a1.0")
    out.append(".1")
    out.append("1.0;id")
    out.append("1.0&&id")
    out.append("1.0|id")
    out.append("$(id)")
    out.append("1.0`id`")
    out.append("1.0'")
    out.append('1.0"')
    out.append("1.0\\")
    out.append("1.0/2")
    out.append("1.0_2")
    out.append("1.0=2")
    out.append(String(chr(0xFF11)) + ".0")
    out.append(String("1.0") + chr(0xE9))
    out.append(String("1.0") + chr(0x2028))
    return out^


def _is_digit(byte: Int) -> Bool:
    return byte >= _DIGIT_0 and byte <= _DIGIT_9


def _is_hex_digit(byte: Int) -> Bool:
    return _is_digit(byte) or (byte >= _LOWER_A and byte <= _LOWER_F) or (byte >= _UPPER_A and byte <= _UPPER_F)


def _allowed(byte: Int) -> Bool:
    """Whether `byte` may be in a version: a letter, a digit, or one of `. + ~ -`."""
    return (
        _is_digit(byte)
        or (byte >= _LOWER_A and byte <= _LOWER_Z)
        or (byte >= _UPPER_A and byte <= _UPPER_Z)
        or byte == _DOT
        or byte == _PLUS
        or byte == _TILDE
        or byte == _HYPHEN
    )


@fieldwise_init
struct VersionError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a string is not a version: one of `EMPTY`, `TOO_LONG`, `FIRST_NOT_DIGIT` and `CHARACTER`."""

    var _kind: Int

    # The version is empty.
    comptime EMPTY = VersionError(_EMPTY)
    # The version is longer than 128 bytes.
    comptime TOO_LONG = VersionError(_TOO_LONG)
    # The version does not start with a digit.
    comptime FIRST_NOT_DIGIT = VersionError(_FIRST_NOT_DIGIT)
    # The version has a character outside letters, digits and `. + ~ -`.
    comptime CHARACTER = VersionError(_CHARACTER)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind

    def __ne__(self, other: Self) -> Bool:
        return self._kind != other._kind

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == _EMPTY:
            writer.write("the version is empty")
        elif self._kind == _TOO_LONG:
            writer.write("the version is longer than ", MAX_LEN, " bytes")
        elif self._kind == _FIRST_NOT_DIGIT:
            writer.write("the version must start with a digit")
        else:
            writer.write("the version has a character outside letters, digits and . + ~ -")


def _release_numbers_of(text: String) -> List[UInt64]:
    """The leading digits and dots of `text` split at the dots, an empty part dropped, a number over `UInt64`'s
    largest saturating to it, trailing zeros removed.
    """
    var bytes = text.as_bytes()
    var end = 0
    while end < len(bytes):
        var byte = Int(bytes[end])
        if not _is_digit(byte) and byte != _DOT:
            break
        end += 1
    var largest = UInt64.max
    var numbers = List[UInt64]()
    var current = UInt64(0)
    var started = False
    var saturated = False
    for i in range(end + 1):
        if i < end and Int(bytes[i]) != _DOT:
            var digit = UInt64(Int(bytes[i]) - _DIGIT_0)
            started = True
            if not saturated:
                if current > (largest - digit) // 10:
                    saturated = True
                    current = largest
                else:
                    current = current * 10 + digit
        else:
            if started:
                numbers.append(current)
            current = UInt64(0)
            started = False
            saturated = False
    while len(numbers) > 0 and numbers[len(numbers) - 1] == 0:
        _ = numbers.pop()
    return numbers^


def _compare_numbers(a: List[UInt64], b: List[UInt64]) -> Int:
    """The order of two lists of numbers as `Vec<u64>` orders: element by element, a prefix below the longer list."""
    var common = len(a) if len(a) < len(b) else len(b)
    for i in range(common):
        if a[i] < b[i]:
            return -1
        if a[i] > b[i]:
            return 1
    if len(a) < len(b):
        return -1
    if len(a) > len(b):
        return 1
    return 0


struct Version(Copyable, Equatable, Movable, Writable):
    """A validated version. Only `parse` and `from_json` make one; the keyword-only initializer is theirs alone."""

    var _text: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a text that keeps the rule."""
        self._text = _checked.copy()

    @staticmethod
    def parse(text: String) raises VersionError -> Self:
        """The version `text` is, or the first rule it breaks: empty, too long, a first byte that is no digit, a
        character outside the alphabet. The length is checked before the content is walked.
        """
        var bytes = text.as_bytes()
        var count = len(bytes)
        if count == 0:
            raise VersionError(_EMPTY)
        if count > MAX_LEN:
            raise VersionError(_TOO_LONG)
        if not _is_digit(Int(bytes[0])):
            raise VersionError(_FIRST_NOT_DIGIT)
        for i in range(count):
            if not _allowed(Int(bytes[i])):
                raise VersionError(_CHARACTER)
        return Self(_checked=text)

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The version a JSON value names: a JSON string that keeps the rule. Another value is refused as serde
        refuses it (`invalid type ..., expected a string`), a string that breaks the rule with the `VersionError` text.
        """
        if not value.is_string():
            raise invalid_type(value, "a string")
        try:
            return Self.parse(value.text)
        except e:
            raise WireError(String(e))

    def to_json(self) -> JsonValue:
        """The version as a JSON string."""
        return JsonValue.from_string(self._text.copy())

    def as_str(self) -> String:
        """The version as text."""
        return self._text.copy()

    def commit(self) -> Optional[String]:
        """The commit this version names, as the hex digits it carries: those after the last `+`, without the `g` of
        a build of `main` (`0.1.<seq>+g<sha12>-<run>`) or bare (`0.1.0+<sha12>`). 12 to 40 digits, then the end or a
        `-`. A version that names none (`2.0`, `1.2.3-1`) has no commit to verify a host against.
        """
        var bytes = self._text.as_bytes()
        var plus = -1
        for i in range(len(bytes)):
            if Int(bytes[i]) == _PLUS:
                plus = i
        if plus < 0:
            return Optional[String]()
        var start = plus + 1
        if start < len(bytes) and Int(bytes[start]) == _LOWER_G:
            start += 1
        var end = start
        while end < len(bytes) and _is_hex_digit(Int(bytes[end])):
            end += 1
        var digits = end - start
        if digits < 12 or digits > 40:
            return Optional[String]()
        if end < len(bytes) and Int(bytes[end]) != _HYPHEN:
            return Optional[String]()
        var out = String()
        for i in range(start, end):
            out += chr(Int(bytes[i]))
        return Optional[String](out^)

    def release_numbers(self) -> List[UInt64]:
        """The numbers the version starts with: its leading digits and dots, split at the dots, without trailing
        zeros (`0.1.10+g0123456789ab-8` is 0, 1, 10 and `2.0.0` is 2). Whatever follows them is no part of the
        numbers and does not order. A number over `UInt64`'s largest saturates to it.
        """
        return _release_numbers_of(self._text)

    def at_least(self, floor: Version) -> Bool:
        """Whether the version is `floor` or a later release, by `release_numbers`."""
        return _compare_numbers(self.release_numbers(), floor.release_numbers()) >= 0

    def same_release(self, other: Version) -> Bool:
        """Whether the two versions are the same release, by `release_numbers`: the numbers are equal, whatever
        their suffixes.
        """
        return _compare_numbers(self.release_numbers(), other.release_numbers()) == 0

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


def _split_dots(text: String) -> List[List[UInt8]]:
    """`text` split at every `.`, as `str::split('.')` does (an empty part is kept), each part as bytes."""
    var bytes = text.as_bytes()
    var parts = List[List[UInt8]]()
    var current = List[UInt8]()
    for i in range(len(bytes)):
        if Int(bytes[i]) == _DOT:
            parts.append(current^)
            current = List[UInt8]()
        else:
            current.append(bytes[i])
    parts.append(current^)
    return parts^


def _all_digits(part: List[UInt8]) -> Bool:
    if len(part) == 0:
        return False
    for i in range(len(part)):
        if not _is_digit(Int(part[i])):
            return False
    return True


def _compare_bytes(x: List[UInt8], y: List[UInt8]) -> Int:
    var common = len(x) if len(x) < len(y) else len(y)
    for i in range(common):
        if x[i] < y[i]:
            return -1
        if x[i] > y[i]:
            return 1
    if len(x) < len(y):
        return -1
    if len(x) > len(y):
        return 1
    return 0


def _trim_zeros(part: List[UInt8]) -> List[UInt8]:
    var skip = 0
    while skip < len(part) and Int(part[skip]) == _DIGIT_0:
        skip += 1
    var out = List[UInt8]()
    for i in range(skip, len(part)):
        out.append(part[i])
    return out^


def _compare_parts(x: List[UInt8], y: List[UInt8]) -> Int:
    """Two parts of digits only as whole numbers (leading zeros do not count), any other two as bytes."""
    if _all_digits(x) and _all_digits(y):
        var left = _trim_zeros(x)
        var right = _trim_zeros(y)
        if len(left) < len(right):
            return -1
        if len(left) > len(right):
            return 1
        return _compare_bytes(left, right)
    return _compare_bytes(x, y)


def host_order(a: String, b: String) -> Int:
    """The order a host's daemon compares an order's version with the version it runs by: -1, 0 or 1 for less,
    equal and greater. The `.`-separated parts in turn, two parts of digits only as whole numbers (`10` above `9`),
    any other two parts as bytes (`0-rc1` above `0`, `55+b2` above `55+b1`); when every part is equal, the version
    with fewer parts is the lower (`1.0` below `1.0.0`). Unlike `Version.release_numbers`, it tells apart two builds
    of one release.
    """
    var left = _split_dots(a)
    var right = _split_dots(b)
    var common = len(left) if len(left) < len(right) else len(right)
    for i in range(common):
        var order = _compare_parts(left[i], right[i])
        if order != 0:
            return order
    if len(left) < len(right):
        return -1
    if len(left) > len(right):
        return 1
    return 0
