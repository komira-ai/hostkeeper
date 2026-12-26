# =============================================================================
# text.mojo -- byte-level text helpers.
# =============================================================================
#
# `hk` works on bytes, as the Rust `hk` does: an argument, a file and stdin are
# bytes, and a value is copied into the request as it came. A Mojo `String` is
# the bytes here; these helpers look at them byte by byte.
# =============================================================================


def text_of(bytes: Span[UInt8, _]) -> String:
    """The bytes as a `String`, as they are."""
    return String(unsafe_from_utf8=bytes)


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8](capacity=text.byte_length())
    for b in text.as_bytes():
        out.append(b)
    return out^


def append_text(mut out: List[UInt8], text: String):
    """Appends the bytes of `text` to `out`."""
    for b in text.as_bytes():
        out.append(b)


def append_bytes(mut out: List[UInt8], bytes: Span[UInt8, _]):
    """Appends `bytes` to `out`."""
    for b in bytes:
        out.append(b)


def slice_text(text: String, start: Int, end: Int) -> String:
    """The bytes `start` to `end` of `text`, clamped to it."""
    var b = text.as_bytes()
    var s = max(0, min(start, len(b)))
    var e = max(s, min(end, len(b)))
    return String(unsafe_from_utf8=b[s:e])


def find_byte(text: String, byte: UInt8) -> Int:
    """The index of the first `byte` in `text`, or -1."""
    var b = text.as_bytes()
    for i in range(len(b)):
        if b[i] == byte:
            return i
    return -1


def find_bytes(hay: Span[UInt8, _], needle: String) -> Int:
    """The index of the first `needle` in `hay`, or -1."""
    var n = needle.as_bytes()
    if len(n) > len(hay):
        return -1
    for i in range(len(hay) - len(n) + 1):
        var same = True
        for j in range(len(n)):
            if hay[i + j] != n[j]:
                same = False
                break
        if same:
            return i
    return -1


def starts_with(text: String, prefix: String) -> Bool:
    """Whether the bytes of `text` start with those of `prefix`."""
    return text.as_bytes()[: min(prefix.byte_length(), text.byte_length())] == prefix.as_bytes()


def ends_with(text: String, suffix: String) -> Bool:
    """Whether the bytes of `text` end with those of `suffix`."""
    var n = text.byte_length()
    var m = suffix.byte_length()
    return m <= n and text.as_bytes()[n - m :] == suffix.as_bytes()


def strip_prefix(text: String, prefix: String) -> String:
    """`text` without `prefix` when it starts with it, else `text`."""
    if starts_with(text, prefix):
        return slice_text(text, prefix.byte_length(), text.byte_length())
    return text


def strip_suffix(text: String, suffix: String) -> String:
    """`text` without `suffix` when it ends with it, else `text`."""
    if ends_with(text, suffix):
        return slice_text(text, 0, text.byte_length() - suffix.byte_length())
    return text


def flag_of(arg: String) -> String:
    """The bytes of `arg` up to the first `=`: the flag of `--flag=value`."""
    var at = find_byte(arg, UInt8(ord("=")))
    if at < 0:
        return arg
    return slice_text(arg, 0, at)


def is_space(b: UInt8) -> Bool:
    """Space, tab, newline or carriage return."""
    return b == UInt8(ord(" ")) or b == UInt8(ord("\t")) or b == UInt8(ord("\n")) or b == UInt8(ord("\r"))


def trim(text: String) -> String:
    """`text` without leading and trailing space, tab, newline and carriage
    return."""
    var b = text.as_bytes()
    var start = 0
    while start < len(b) and is_space(b[start]):
        start += 1
    var end = len(b)
    while end > start and is_space(b[end - 1]):
        end -= 1
    return slice_text(text, start, end)


def without_newline(text: String) -> String:
    """`text` without one trailing newline."""
    return strip_suffix(text, "\n")


def is_digit(b: UInt8) -> Bool:
    return b >= UInt8(ord("0")) and b <= UInt8(ord("9"))


def is_lower(b: UInt8) -> Bool:
    return b >= UInt8(ord("a")) and b <= UInt8(ord("z"))


def is_upper(b: UInt8) -> Bool:
    return b >= UInt8(ord("A")) and b <= UInt8(ord("Z"))


def is_alnum(b: UInt8) -> Bool:
    return is_digit(b) or is_lower(b) or is_upper(b)


def is_hex(b: UInt8) -> Bool:
    return is_digit(b) or (b >= UInt8(ord("a")) and b <= UInt8(ord("f"))) or (
        b >= UInt8(ord("A")) and b <= UInt8(ord("F"))
    )


def visible(text: String) -> Bool:
    """Whether `text` is non-empty visible ASCII with no backslash."""
    if text.byte_length() == 0:
        return False
    for b in text.as_bytes():
        if b < 0x21 or b > 0x7E or b == UInt8(ord("\\")):
            return False
    return True


def one_line(text: String) -> String:
    """`text` on one line: its words, split at ASCII whitespace, joined by one
    space."""
    var out = String()
    var word = List[UInt8]()
    for b in text.as_bytes():
        if b == UInt8(ord(" ")) or b == UInt8(ord("\t")) or b == UInt8(ord("\n")) or b == ord(
            "\r"
        ) or b == 0x0B or b == 0x0C:
            if len(word) > 0:
                if out.byte_length() > 0:
                    out += " "
                out += text_of(Span(word))
                word.clear()
        else:
            word.append(b)
    if len(word) > 0:
        if out.byte_length() > 0:
            out += " "
        out += text_of(Span(word))
    return out^


def join(parts: List[String], sep: String) -> String:
    """`parts` joined by `sep`."""
    var out = String()
    for i in range(len(parts)):
        if i > 0:
            out += sep
        out += parts[i]
    return out^
