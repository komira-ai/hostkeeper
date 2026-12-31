# =============================================================================
# _fmt.mojo -- the small text helpers of this package: two hex digits, Rust's `{:?}` of a string and the ASCII case
# of a name.
# =============================================================================
#
# The Rust crate formats with `format!` and compares with `str::eq_ignore_ascii_case`. Mojo has neither, so the three
# things the crate's texts need are written here: a byte as two lower-case hex digits (a MAC), a string as `{:?}` writes
# it (the TFTP refusals quote the name, the mode and the option they refuse), and the ASCII case of a name.
#
# Where this differs from the Rust: `debug_str` escapes what Rust's `{:?}` escapes among ASCII and the C0 and C1
# controls (`\0`, `\t`, `\r`, `\n`, `\\`, `\"` and `\u{hex}`); a character above U+009F is written as itself, where Rust
# also escapes the Unicode characters that are not printable. Every string the TFTP reader quotes is printable ASCII
# (anything else is refused as `NotText` first), and the one string that can hold more is the name a `FileSet` refuses.
# =============================================================================


def _digit(value: Int) -> String:
    """The lower-case hex digit of `value` (0 to 15)."""
    if value < 10:
        return chr(48 + value)
    return chr(87 + value)


def hex2(value: Int) -> String:
    """`value` (0 to 255) as two lower-case hex digits."""
    return _digit(value // 16) + _digit(value % 16)


def _hex_lower(value: Int) -> String:
    """`value` (at least 1) in lower-case hex, without leading zeros."""
    var out = String()
    var rest = value
    while rest > 0:
        var prefixed = _digit(rest % 16) + out
        out = prefixed^
        rest = rest // 16
    return out^


def _escape(codepoint: Int) -> String:
    """The text of one character inside double quotes: the escape Rust writes for it, or the character itself."""
    if codepoint == 0:
        return String("\\0")
    if codepoint == 9:
        return String("\\t")
    if codepoint == 13:
        return String("\\r")
    if codepoint == 10:
        return String("\\n")
    if codepoint == 92:
        return String("\\\\")
    if codepoint == 34:
        return String('\\"')
    if codepoint < 0x20 or (codepoint >= 0x7F and codepoint <= 0x9F):
        return String("\\u{") + _hex_lower(codepoint) + "}"
    return chr(codepoint)


def debug_str(text: String) -> String:
    """`text` as Rust's `{:?}` writes a `str`: in double quotes, with `\\0`, `\\t`, `\\r`, `\\n`, `\\\\` and `\\\"`, and
    the other controls (U+0001 to U+001F, U+007F to U+009F) as `\\u{hex}`."""
    var out = String('"')
    for c in text.codepoints():
        out += _escape(Int(c.to_u32()))
    out += '"'
    return out^


def lower_ascii(text: String) -> String:
    """`text` with the ASCII capitals made lower case, as `str::to_ascii_lowercase` does."""
    var out = String()
    for c in text.codepoints():
        var value = Int(c.to_u32())
        if value >= 65 and value <= 90:
            out += chr(value + 32)
        else:
            out += chr(value)
    return out^


def eq_ignore_ascii_case(first: String, second: String) -> Bool:
    """Whether the two texts are the same but for the case of their ASCII letters, as `str::eq_ignore_ascii_case`."""
    return lower_ascii(first) == lower_ascii(second)
