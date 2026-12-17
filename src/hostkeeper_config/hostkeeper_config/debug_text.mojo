# =============================================================================
# debug_text.mojo -- Rust's `{:?}` of a string and of a character.
# =============================================================================
#
# Every refusal text of the Rust crates that quotes its input prints it with
# `{:?}`; `debug_str` and `debug_char` write it as Rust does for ASCII and the
# C0 and C1 controls: a control character is written as an escape, every other
# character as itself. Rust also escapes the other characters it deems
# unprintable (format characters, line and paragraph separators, combining
# marks); these write them as themselves.
# =============================================================================

from hostkeeper_config._text import hex_lower

comptime _QUOTE = 0x22
comptime _APOSTROPHE = 0x27


def _escape(codepoint: Int, quote: Int) -> String:
    """The text of one character inside quotes: the escape Rust writes for it, or the character itself."""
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
    if codepoint == quote:
        return String("\\") + chr(quote)
    if codepoint < 0x20 or (codepoint >= 0x7F and codepoint <= 0x9F):
        return String("\\u{") + hex_lower(codepoint) + "}"
    return chr(codepoint)


def debug_str(text: String) -> String:
    """`text` as Rust's `{:?}` writes a `str`: in double quotes, with `\\t`, `\\r`, `\\n`, `\\\\`, `\\\"`, `\\0` and the other controls (U+0001 to U+001F, U+007F to U+009F) as `\\u{hex}`."""
    var out = String('"')
    for c in text.codepoints():
        out += _escape(Int(c.to_u32()), _QUOTE)
    out += '"'
    return out^


def debug_char(c: String) -> String:
    """The character `c` as Rust's `{:?}` writes a `char`: in single quotes, escaped as `debug_str` does, with `'` escaped and `"` not."""
    var out = String("'")
    for cp in c.codepoints():
        out += _escape(Int(cp.to_u32()), _APOSTROPHE)
    out += "'"
    return out^
