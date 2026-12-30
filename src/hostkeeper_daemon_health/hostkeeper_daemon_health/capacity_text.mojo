# =============================================================================
# capacity_text.mojo -- the small text readers the capacity and filesystem readers share.
# =============================================================================
#
# What `capacity` and `filesystems` do with Rust's `str` methods: `lines`, `split(char)`, `split_ascii_whitespace` and the
# `parse::<uN>()` of an unsigned number. Each is written as Rust defines it, so a file reads the same in both builds.
#
# Deviations from the Rust:
#   * `parse_unsigned` is one function over a bound (`u32` or `u64` as the caller says), where Rust has one `parse` per
#     type; it accepts a leading `+` as `u64::from_str` does, and nothing else but digits.
# =============================================================================

comptime U32_MAX: UInt64 = 4294967295
"""The largest `u32`, the bound of a count read as `u32`."""
comptime U64_MAX: UInt64 = 18446744073709551615
"""The largest `u64`."""


def lines(text: String) -> List[String]:
    """The lines of `text`, as Rust's `str::lines`: cut at each `\\n`, a `\\r` before it dropped, no empty last line after a
    final `\\n`."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord("\n")):
            var end = i
            if end > start and bytes[end - 1] == UInt8(ord("\r")):
                end -= 1
            out.append(String(text[byte=start:end]))
            start = i + 1
    if start < len(bytes):
        out.append(String(text[byte=start : len(bytes)]))
    return out^


def split_char(text: String, sep: UInt8) -> List[String]:
    """The parts of `text` between each `sep`, as Rust's `str::split(char)`: always at least one part, empty ones included."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == sep:
            out.append(String(text[byte=start:i]))
            start = i + 1
    out.append(String(text[byte=start : len(bytes)]))
    return out^


def _is_ascii_whitespace(b: UInt8) -> Bool:
    """Whether `b` is ASCII white space as Rust's `u8::is_ascii_whitespace` has it: space, tab, line feed, form feed, return."""
    return b == 32 or b == 9 or b == 10 or b == 12 or b == 13


def split_ascii_whitespace(text: String) -> List[String]:
    """The words of `text`, split at ASCII white space with no empty word (`str::split_ascii_whitespace`)."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = -1
    for i in range(len(bytes)):
        if _is_ascii_whitespace(bytes[i]):
            if start >= 0:
                out.append(String(text[byte=start:i]))
                start = -1
        elif start < 0:
            start = i
    if start >= 0:
        out.append(String(text[byte=start : len(bytes)]))
    return out^


def parse_unsigned(text: String, max: UInt64) -> Optional[UInt64]:
    """`text` as an unsigned number that is at most `max` (Rust's `parse::<u32>()` or `parse::<u64>()`): digits only, one `+` in
    front allowed, nothing for an empty text, a lone `+`, a sign of minus, a space or a number past `max`."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
        at = 1
    if at >= len(bytes):
        return None
    var value = UInt64(0)
    for i in range(at, len(bytes)):
        var c = bytes[i]
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            return None
        var digit = UInt64(c - UInt8(ord("0")))
        if value > (max - digit) // 10:
            return None
        value = value * 10 + digit
    return Optional[UInt64](value)
