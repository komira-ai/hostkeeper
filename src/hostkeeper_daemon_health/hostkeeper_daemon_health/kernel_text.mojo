# =============================================================================
# kernel_text.mojo -- the text helpers the kernel readers share: what Rust's `str` methods do that Mojo's `String` does not.
# =============================================================================
#
# Not a port of one Rust file: the kernel's log lines, files and marks (kernel_log.rs, kernel_files.rs, kernel_sources.rs) are
# read with `str::split_once`, `find`, `split_whitespace`, `lines`, `parse::<u64>`, `u64::from_str_radix` and `trim_matches`;
# each is written here once, over bytes, with the answers Rust gives for the inputs the readers meet.
#
# Deviations from the Rust:
#   * `words` and `lines` split at ASCII white space and at `\n` (kernel text is ASCII); Rust's `split_whitespace` also
#     splits at Unicode white space.
#   * Indexes are byte offsets, as in Rust; every cut is made at an ASCII delimiter, so it falls on a character boundary.
# =============================================================================

from hostkeeper_steps._text import is_ascii_hexdigit


@fieldwise_init
struct Pair(Copyable, Movable):
    """The two sides of `str::split_once`."""

    var before: String
    """The text before the first delimiter."""
    var after: String
    """The text after it."""


def find_from(hay: String, needle: String, start: Int) -> Int:
    """The byte offset of the first `needle` of `hay` at or after `start`; -1 when there is none."""
    var h = hay.as_bytes()
    var n = needle.as_bytes()
    var last = len(h) - len(n)
    var i = start
    while i <= last:
        var j = 0
        while j < len(n) and h[i + j] == n[j]:
            j += 1
        if j == len(n):
            return i
        i += 1
    return -1


def contains(hay: String, needle: String) -> Bool:
    """Whether `needle` is in `hay`: `str::contains`."""
    return find_from(hay, needle, 0) >= 0


def part(text: String, start: Int, end: Int) -> String:
    """The bytes of `text` from `start` up to `end`."""
    return String(text[byte=start:end])


def tail_from(text: String, start: Int) -> String:
    """The bytes of `text` from `start` on."""
    return String(text[byte=start : text.byte_length()])


def split_once(text: String, delimiter: String) -> Optional[Pair]:
    """`text` cut at its first `delimiter`: `str::split_once`; none when it has none."""
    var at = find_from(text, delimiter, 0)
    if at < 0:
        return Optional[Pair]()
    return Optional[Pair](Pair(part(text, 0, at), tail_from(text, at + delimiter.byte_length())))


def strip_prefix(text: String, prefix: String) -> Optional[String]:
    """`text` without `prefix`: `str::strip_prefix`; none when it does not begin with it."""
    if not text.startswith(prefix):
        return Optional[String]()
    return Optional[String](tail_from(text, prefix.byte_length()))


def rfind_byte(text: String, byte: UInt8) -> Int:
    """The offset of the last `byte` of `text`; -1 when there is none."""
    var b = text.as_bytes()
    var i = len(b) - 1
    while i >= 0:
        if b[i] == byte:
            return i
        i -= 1
    return -1


def parse_u64(text: String) -> Optional[UInt64]:
    """`text.parse::<u64>()`: decimal digits with an optional `+`; none for anything else, and for a number past `u64::MAX`."""
    var b = text.as_bytes()
    var i = 0
    if len(b) > 0 and b[0] == UInt8(ord("+")):
        i = 1
    if i == len(b):
        return Optional[UInt64]()
    var value: UInt64 = 0
    while i < len(b):
        if b[i] < UInt8(ord("0")) or b[i] > UInt8(ord("9")):
            return Optional[UInt64]()
        var digit = UInt64(b[i] - UInt8(ord("0")))
        if value > (UInt64.max - digit) // 10:
            return Optional[UInt64]()
        value = value * 10 + digit
        i += 1
    return Optional[UInt64](value)


def _hex_value(b: UInt8) -> UInt64:
    """The value of the hexadecimal digit `b`."""
    if b <= UInt8(ord("9")):
        return UInt64(b - UInt8(ord("0")))
    if b >= UInt8(ord("a")):
        return UInt64(b - UInt8(ord("a"))) + 10
    return UInt64(b - UInt8(ord("A"))) + 10


def parse_hex_u64(text: String) -> Optional[UInt64]:
    """`u64::from_str_radix(text, 16)`: hexadecimal digits of either case with an optional `+`; none for anything else, and
    for a number past `u64::MAX`."""
    var b = text.as_bytes()
    var i = 0
    if len(b) > 0 and b[0] == UInt8(ord("+")):
        i = 1
    if i == len(b):
        return Optional[UInt64]()
    var value: UInt64 = 0
    while i < len(b):
        if not is_ascii_hexdigit(b[i]):
            return Optional[UInt64]()
        var digit = _hex_value(b[i])
        if value > (UInt64.max - digit) // 16:
            return Optional[UInt64]()
        value = value * 16 + digit
        i += 1
    return Optional[UInt64](value)


def is_blank(byte: UInt8) -> Bool:
    """Whether `byte` is ASCII white space."""
    return byte == 32 or (byte >= 9 and byte <= 13)


def words(text: String) -> List[String]:
    """The words of `text`, split at ASCII white space: `split_whitespace`."""
    var out = List[String]()
    var b = text.as_bytes()
    var start = -1
    for i in range(len(b)):
        if is_blank(b[i]):
            if start >= 0:
                out.append(part(text, start, i))
                start = -1
        elif start < 0:
            start = i
    if start >= 0:
        out.append(part(text, start, len(b)))
    return out^


def lines(text: String) -> List[String]:
    """The lines of `text`, as `str::lines`: cut at each `\\n`, a `\\r` before it dropped, no empty last line after a final
    `\\n`."""
    var out = List[String]()
    var b = text.as_bytes()
    var start = 0
    for i in range(len(b)):
        if b[i] == UInt8(ord("\n")):
            var end = i
            if end > start and b[end - 1] == UInt8(ord("\r")):
                end -= 1
            out.append(part(text, start, end))
            start = i + 1
    if start < len(b):
        out.append(part(text, start, len(b)))
    return out^


def lower_ascii(text: String) -> String:
    """`text` with its ASCII capitals made small: `to_ascii_lowercase`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        if b >= UInt8(ord("A")) and b <= UInt8(ord("Z")):
            out.append(b + 32)
        else:
            out.append(b)
    return String(unsafe_from_utf8=Span(out))


def trim_matches(text: String, byte: UInt8) -> String:
    """`text` without the ASCII `byte` at its start and at its end, however many: `str::trim_matches`."""
    var b = text.as_bytes()
    var start = 0
    var end = len(b)
    while start < end and b[start] == byte:
        start += 1
    while end > start and b[end - 1] == byte:
        end -= 1
    return part(text, start, end)


def trim_end_matches(text: String, byte: UInt8) -> String:
    """`text` without the ASCII `byte` at its end, however many: `str::trim_end_matches`."""
    var b = text.as_bytes()
    var end = len(b)
    while end > 0 and b[end - 1] == byte:
        end -= 1
    return part(text, 0, end)


def trim_start_matches(text: String, prefix: String) -> String:
    """`text` without `prefix` (not empty) at its start, however many times: `str::trim_start_matches`."""
    var out = text.copy()
    while out.startswith(prefix):
        out = tail_from(out, prefix.byte_length())
    return out^
