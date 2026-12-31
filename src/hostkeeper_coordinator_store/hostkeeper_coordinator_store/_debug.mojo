# =============================================================================
# _debug.mojo -- Rust's `{:?}` of a string and of a list of strings.
# =============================================================================
#
# The refusal texts of the Rust crate that quote their input print it with
# `{:?}` (`LayoutError::NameTaken`, `RegistryError::Version`, the `{:?}` of a
# name in the audit and the row texts). These write it as Rust does for ASCII
# and the C0 and C1 controls: a control character is written as an escape,
# every other character as itself. Rust also escapes the other characters it
# deems unprintable (format characters, line and paragraph separators,
# combining marks); these write them as themselves, as the `debug_str` of
# `hostkeeper_config` and of `hostkeeper_wire` do. It is a copy of
# `hostkeeper_wire`'s private `_debug.mojo`, which another package may not
# import.
# =============================================================================

comptime _QUOTE = 0x22


def _hex_lower(value: Int) -> String:
    """`value` (at least 1: a NUL is written `\\0`) in lower-case hex, without leading zeros."""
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
    if codepoint == _QUOTE:
        return String('\\"')
    if codepoint < 0x20 or (codepoint >= 0x7F and codepoint <= 0x9F):
        return String("\\u{") + _hex_lower(codepoint) + "}"
    return chr(codepoint)


def debug_str(text: String) -> String:
    """`text` as Rust's `{:?}` writes a `str`: in double quotes, with `\\t`, `\\r`, `\\n`, `\\\\`, `\\\"`, `\\0` and the
    other controls (U+0001 to U+001F, U+007F to U+009F) as `\\u{hex}`.
    """
    var out = String('"')
    for c in text.codepoints():
        out += _escape(Int(c.to_u32()))
    out += '"'
    return out^


def debug_list(items: List[String]) -> String:
    """`items` as Rust's `{:?}` writes a `Vec<String>`: `[` and `]` around each item's `debug_str`, joined by `, `."""
    var out = String("[")
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += debug_str(items[i])
    out += "]"
    return out^
