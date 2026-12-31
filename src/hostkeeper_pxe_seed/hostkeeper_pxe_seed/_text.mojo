# =============================================================================
# _text.mojo -- the byte-level helpers the modules of this package share.
# =============================================================================
#
# Not a port of one Rust file: it holds the operations the Rust modules get from
# `str` (slicing, splitting at a byte, `lines`, `trim`, number reading, sorting
# by name) and the comparison of two `Optional` values. Every length is in
# bytes, as Rust's `str::len` is.
# =============================================================================


def slice(text: String, start: Int, end: Int) -> String:
    """The bytes of `text` from `start` up to `end`; both are on character boundaries."""
    return String(text[byte=start:end])


def tail(text: String, start: Int) -> String:
    """The bytes of `text` from `start` to its end."""
    return String(text[byte=start:text.byte_length()])


def is_digit(byte: Int) -> Bool:
    """Whether `byte` is an ASCII digit."""
    return byte >= 48 and byte <= 57


def is_alnum(byte: Int) -> Bool:
    """Whether `byte` is an ASCII letter or digit."""
    return is_digit(byte) or (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122)


def is_word_byte(byte: Int, extra: String) -> Bool:
    """Whether `byte` is an ASCII letter or digit, or one of the bytes of `extra`."""
    if is_alnum(byte):
        return True
    var bytes = extra.as_bytes()
    for i in range(len(bytes)):
        if Int(bytes[i]) == byte:
            return True
    return False


def all_word_bytes(text: String, extra: String) -> Bool:
    """Whether every byte of `text` is an ASCII letter or digit, or one of the bytes of `extra`."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if not is_word_byte(Int(bytes[i]), extra):
            return False
    return True


def split(text: String, separator: Int) -> List[String]:
    """The parts of `text` between the bytes equal to `separator`, empty parts kept: `a//b` is `a`, empty, `b`."""
    var parts = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if Int(bytes[i]) == separator:
            parts.append(slice(text, start, i))
            start = i + 1
    parts.append(tail(text, start))
    return parts^


def find_byte(text: String, byte: Int) -> Int:
    """The index of the first byte of `text` equal to `byte`, or -1."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if Int(bytes[i]) == byte:
            return i
    return -1


def rsplit(text: String, separator: Int) -> List[String]:
    """The parts of `text` between the bytes equal to `separator`, last part first: Rust's `str::rsplit`."""
    var parts = split(text, separator)
    var out = List[String]()
    var i = len(parts) - 1
    while i >= 0:
        out.append(parts[i].copy())
        i -= 1
    return out^


def lines(text: String) -> List[String]:
    """The lines of `text` as Rust's `str::lines` reads them: split after each `\\n`, the `\\n` and a `\\r` before it taken
    off, and no empty line after the last `\\n`. A `\\r` that no `\\n` follows stays in its line."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if Int(bytes[i]) == 10:
            var end = i
            if end > start and Int(bytes[end - 1]) == 13:
                end -= 1
            out.append(slice(text, start, end))
            start = i + 1
    if start < len(bytes):
        out.append(tail(text, start))
    return out^


def _space_at(bytes: Span[UInt8, _], i: Int) -> Int:
    """The width in bytes of the white-space character that starts at `i` (Unicode's `White_Space`), or 0."""
    var n = len(bytes)
    var c = Int(bytes[i])
    if c == 32 or (c >= 9 and c <= 13):
        return 1
    if c == 0xC2 and i + 1 < n:
        var second = Int(bytes[i + 1])
        if second == 0x85 or second == 0xA0:
            return 2
        return 0
    if i + 2 >= n:
        return 0
    var d = Int(bytes[i + 1])
    var e = Int(bytes[i + 2])
    if c == 0xE1 and d == 0x9A and e == 0x80:
        return 3
    if c == 0xE2 and d == 0x80 and ((e >= 0x80 and e <= 0x8A) or e == 0xA8 or e == 0xA9 or e == 0xAF):
        return 3
    if c == 0xE2 and d == 0x81 and e == 0x9F:
        return 3
    if c == 0xE3 and d == 0x80 and e == 0x80:
        return 3
    return 0


def _space_before(bytes: Span[UInt8, _], end: Int) -> Int:
    """The width in bytes of the white-space character that ends at `end`, or 0."""
    for width in range(1, 4):
        if end - width >= 0 and _space_at(bytes, end - width) == width:
            return width
    return 0


def trim(text: String) -> String:
    """`text` without the white space (Unicode's `White_Space`) at either end: Rust's `str::trim`."""
    var bytes = text.as_bytes()
    var start = 0
    var end = len(bytes)
    while start < end:
        var width = _space_at(bytes, start)
        if width == 0:
            break
        start += width
    while end > start:
        var width = _space_before(bytes, end)
        if width == 0:
            break
        end -= width
    return slice(text, start, end)


def parse_u64(digits: String) -> Optional[UInt64]:
    """The number `digits` writes, or nothing for an empty text, a byte that is no digit, or a number past 64 bits."""
    var bytes = digits.as_bytes()
    if len(bytes) == 0:
        return Optional[UInt64]()
    var value = UInt64(0)
    for i in range(len(bytes)):
        var byte = Int(bytes[i])
        if not is_digit(byte):
            return Optional[UInt64]()
        var digit = UInt64(byte - 48)
        if value > (UInt64.MAX - digit) // 10:
            return Optional[UInt64]()
        value = value * 10 + digit
    return Optional[UInt64](value)


def same_optional[T: Equatable & Copyable & Movable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether `a` and `b` are both empty or both hold equal values."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()
