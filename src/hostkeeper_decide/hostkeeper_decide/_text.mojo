# =============================================================================
# _text.mojo -- Rust's `{:?}` of a string, and the grammar of the short names
# the rollout file uses, for this package alone.
# =============================================================================
#
# The refusal texts of crates/hostkeeper-coordinator/src/services.rs that quote a name
# print it with `{:?}`; `debug_str` writes it as Rust does for ASCII and the C0 and C1
# controls and for the ranges `_unprintable` lists (the other spaces, the format characters,
# the private use area, the combining marks of the Latin, Cyrillic and symbol blocks and the
# variation selectors). Rust's own table is Unicode's whole set of not-printable and
# Grapheme_Extend characters; a character of one that is not in the ranges here (an unassigned
# code point, the combining marks of another script) is written as itself. `is_name` is the rule
# of hostkeeper-release's `is_name` and of the coordinator's `label`: 1 to `max` bytes of
# `[a-z0-9-]`.
# =============================================================================


def _hex_lower(value: Int) -> String:
    """`value` (at least 1) in lower-case hex, without leading zeros."""
    var out = String()
    var rest = value
    while rest > 0:
        var digit = rest % 16
        if digit < 10:
            var prefixed = chr(48 + digit) + out
            out = prefixed^
        else:
            var prefixed = chr(87 + digit) + out
            out = prefixed^
        rest = rest // 16
    return out^


def _within(codepoint: Int, first: Int, last: Int) -> Bool:
    return codepoint >= first and codepoint <= last


def _unprintable(c: Int) -> Bool:
    """Whether `c` (above U+009F) is one Rust's `{:?}` writes as `\\u{..}`, among the ranges this package knows: the
    spaces other than U+0020 and the format, line and paragraph separator, private use and noncharacter code points
    (Rust's `is_printable`), and the combining marks and variation selectors of `Grapheme_Extend`."""
    return (
        c == 0xA0
        or c == 0xAD
        or _within(c, 0x300, 0x36F)
        or _within(c, 0x483, 0x489)
        or _within(c, 0x600, 0x605)
        or c == 0x61C
        or c == 0x6DD
        or c == 0x70F
        or c == 0x8E2
        or c == 0x1680
        or c == 0x180E
        or _within(c, 0x1DC0, 0x1DFF)
        or _within(c, 0x2000, 0x200F)
        or _within(c, 0x2028, 0x202F)
        or _within(c, 0x205F, 0x206F)
        or _within(c, 0x20D0, 0x20F0)
        or c == 0x3000
        or _within(c, 0xE000, 0xF8FF)
        or _within(c, 0xFE00, 0xFE0F)
        or _within(c, 0xFE20, 0xFE2F)
        or c == 0xFEFF
        or _within(c, 0xFFF9, 0xFFFB)
        or c == 0xFFFE
        or c == 0xFFFF
        or _within(c, 0xE0000, 0xE0FFF)
        or c >= 0xF0000
    )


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
    if codepoint < 0x20 or (codepoint >= 0x7F and codepoint <= 0x9F) or _unprintable(codepoint):
        return String("\\u{") + _hex_lower(codepoint) + "}"
    return chr(codepoint)


def debug_str(text: String) -> String:
    """`text` as Rust's `{:?}` writes a `str`: in double quotes, with `\\t`, `\\r`, `\\n`, `\\\\`, `\\\"`, `\\0` and the
    other controls (U+0001 to U+001F, U+007F to U+009F) and the characters of `_unprintable` as `\\u{hex}`.
    """
    var out = String('"')
    for c in text.codepoints():
        out += _escape(Int(c.to_u32()))
    out += '"'
    return out^


def is_name(text: String, max: Int) -> Bool:
    """Whether `text` is 1 to `max` bytes of `[a-z0-9-]`."""
    var bytes = text.as_bytes()
    var count = len(bytes)
    if count == 0 or count > max:
        return False
    for i in range(count):
        var byte = Int(bytes[i])
        var lower = byte >= 97 and byte <= 122
        var digit = byte >= 48 and byte <= 57
        if not (lower or digit or byte == 45):
            return False
    return True
