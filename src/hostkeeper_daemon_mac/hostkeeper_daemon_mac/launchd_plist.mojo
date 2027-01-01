# =============================================================================
# launchd_plist.mojo -- the executable a launchd plist starts, read as text (the first `<key>Program</key>` or
# `ProgramArguments`), which the observer hashes for a `.pkg` service's `run` entry.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/launchd_plist.rs.
#
# Deviations from the Rust: the text is trimmed at both ends where Rust trims its start (what follows a `</string>` is not
# read, so the answer is the same); a reference to a character that is not one is kept as it is, as in the Rust.
# Not ported: nothing.
# =============================================================================

from hostkeeper_install._text import trim

from hostkeeper_daemon_mac._numbers import parse_u32


def _slice(text: String, start: Int, end: Int) -> String:
    """The bytes of `text` from `start` up to `end`."""
    return String(text[byte=start:end])


def _without_comments(text: String) -> String:
    """`text` without its XML comments (`<!-- ... -->`); an unclosed comment runs to the end."""
    var out = String()
    var rest = text.copy()
    while True:
        var at = rest.find("<!--").or_else(-1)
        if at < 0:
            break
        out += _slice(rest, 0, at)
        var after = _slice(rest, at + 4, rest.byte_length())
        var end = after.find("-->").or_else(-1)
        if end < 0:
            rest = String()
        else:
            rest = _slice(after, end + 3, after.byte_length())
    out += rest
    return out^


def _is_char(value: Int) -> Bool:
    """Whether `value` is a Unicode scalar value (`char::from_u32`)."""
    return value >= 0 and value <= 0x10FFFF and not (value >= 0xD800 and value <= 0xDFFF)


def _reference(name: String) -> Int:
    """The character the reference `&name;` stands for, or -1."""
    var number = -1
    if name.startswith("#x") or name.startswith("#X"):
        number = parse_u32(_slice(name, 2, name.byte_length()), 16)
    elif name.startswith("#"):
        number = parse_u32(_slice(name, 1, name.byte_length()), 10)
    if _is_char(number):
        return number
    if name == "amp":
        return ord("&")
    if name == "lt":
        return ord("<")
    if name == "gt":
        return ord(">")
    if name == "quot":
        return ord('"')
    if name == "apos":
        return ord("'")
    return -1


def _decode_xml(text: String) -> String:
    """`text` with its XML character and entity references decoded (`&#47;`, `&#x2f;`, `&amp;`, `&lt;`, `&gt;`, `&quot;`,
    `&apos;`); an unknown reference is kept as it is."""
    var out = String()
    var rest = text.copy()
    while True:
        var amp = rest.find("&").or_else(-1)
        if amp < 0:
            break
        out += _slice(rest, 0, amp)
        var after = _slice(rest, amp + 1, rest.byte_length())
        var semi = after.find(";").or_else(-1)
        var decoded = False
        if semi >= 0:
            var found = _reference(_slice(after, 0, semi))
            if found >= 0:
                out += chr(found)
                rest = _slice(after, semi + 1, after.byte_length())
                decoded = True
        if not decoded:
            out += "&"
            rest = after^
    out += rest
    return out^


def _leading_string(text: String) -> Optional[String]:
    """The `<string>` that begins `text` (after white space), decoded; none when `text` does not begin with one or it is not
    closed."""
    var trimmed = trim(text)
    if not trimmed.startswith("<string>"):
        return Optional[String]()
    var rest = _slice(trimmed, 8, trimmed.byte_length())
    var end = rest.find("</string>").or_else(-1)
    if end < 0:
        return Optional[String]()
    return Optional[String](_decode_xml(trim(_slice(rest, 0, end))))


def _first_argument(text: String) -> Optional[String]:
    """The first `<string>` of the `ProgramArguments` array of the plist `text`, whose comments are already removed."""
    var key = "<key>ProgramArguments</key>"
    var at = text.find(key).or_else(-1)
    if at < 0:
        return Optional[String]()
    var after = trim(_slice(text, at + key.byte_length(), text.byte_length()))
    if not after.startswith("<array>"):
        return Optional[String]()
    return _leading_string(_slice(after, 7, after.byte_length()))


def plist_program(text: String) -> Optional[String]:
    """The executable a launchd plist starts, as launchd chooses it: the `<string>` of its `Program` key when it has that key,
    else the first `<string>` of its `ProgramArguments` array; decoded, with its XML comments skipped. None when it has neither,
    or its `Program` key is not followed by a string (launchd does not load such a job, so nothing is guessed in its place). The
    keys are found as text: the first `<key>Program</key>` anywhere counts, a nested dictionary's included."""
    var plain = _without_comments(text)
    var key = "<key>Program</key>"
    var at = plain.find(key).or_else(-1)
    if at >= 0:
        return _leading_string(_slice(plain, at + key.byte_length(), plain.byte_length()))
    return _first_argument(plain)
