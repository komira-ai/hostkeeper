# =============================================================================
# texts.mojo -- the `str` and integer helpers the look parsers and the stage take from Rust's standard library.
# =============================================================================
#
# String helpers the look parsers and the stage need and Mojo's `String` does not give: the Rust `str` methods
# `split_whitespace` (Unicode White_Space), `split_once`, `rsplit_once`, `strip_prefix`, `strip_suffix`, `rsplitn(3, sep)`,
# `starts_with(char::is_whitespace)`, `trim_end`, `u64::from_str` / `u8::from_str`, the saturating arithmetic of `u64` / `u32`, and
# sorted unique name sets (`BTreeSet<String>`). No Rust file ports here; each function says the Rust method it equals. Separators
# are ASCII (or whole texts), so every cut is at a UTF-8 boundary.
#
# Deviations from the Rust:
#   * `rsplitn3` returns nothing unless there are three pieces (every caller needs all three).
#   * `name_set` is a byte-sorted unique `List[String]`, not a `BTreeSet`.
# =============================================================================

from hostkeeper_install._text import is_white_space


def _cp_len(lead: UInt8) -> Int:
    """How many bytes the character with the lead byte `lead` takes."""
    var c = Int(lead)
    if c < 0xC0:
        return 1
    if c < 0xE0:
        return 2
    if c < 0xF0:
        return 3
    return 4


def _cp_value(bytes: Span[UInt8, _], at: Int, length: Int) -> Int:
    """The code point of the `length` bytes at `at`."""
    var c = Int(bytes[at])
    if length == 1:
        return c
    var value = c & (0x7F >> length)
    for k in range(1, length):
        value = (value << 6) | (Int(bytes[at + k]) & 0x3F)
    return value


def _first_code_point(text: String) -> Int:
    """The code point at the start of `text`, or -1 for the empty text."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return -1
    var length = min(_cp_len(bytes[0]), len(bytes))
    return _cp_value(bytes, 0, length)


def _find_from(text: String, sep: String, start: Int) -> Int:
    """The byte index of the first `sep` at or after `start`, or -1."""
    var bytes = text.as_bytes()
    var pat = sep.as_bytes()
    var n = len(bytes)
    var m = len(pat)
    var i = start
    while i + m <= n:
        var same = True
        for k in range(m):
            if bytes[i + k] != pat[k]:
                same = False
                break
        if same:
            return i
        i += 1
    return -1


def _rfind(text: String, sep: String) -> Int:
    """The byte index of the last `sep`, or -1."""
    var bytes = text.as_bytes()
    var pat = sep.as_bytes()
    var m = len(pat)
    var i = len(bytes) - m
    while i >= 0:
        var same = True
        for k in range(m):
            if bytes[i + k] != pat[k]:
                same = False
                break
        if same:
            return i
        i -= 1
    return -1


def split_whitespace(text: String) -> List[String]:
    """`str::split_whitespace`: the words of `text`, split on Unicode White_Space, no empty piece."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var n = len(bytes)
    var i = 0
    var start = -1
    while i < n:
        var length = min(_cp_len(bytes[i]), n - i)
        var space = is_white_space(_cp_value(bytes, i, length))
        if space:
            if start >= 0:
                out.append(String(text[byte=start:i]))
                start = -1
        elif start < 0:
            start = i
        i += length
    if start >= 0:
        out.append(String(text[byte=start:n]))
    return out^


def split_once(text: String, sep: String) -> Optional[Tuple[String, String]]:
    """`str::split_once`: the text before and after the first `sep` (non-empty), or none."""
    var at = _find_from(text, sep, 0)
    if at < 0:
        return None
    return Optional[Tuple[String, String]]((String(text[byte=:at]), String(text[byte = at + sep.byte_length() :])))


def rsplit_once(text: String, sep: String) -> Optional[Tuple[String, String]]:
    """`str::rsplit_once`: the text before and after the last `sep`, or none."""
    var at = _rfind(text, sep)
    if at < 0:
        return None
    return Optional[Tuple[String, String]]((String(text[byte=:at]), String(text[byte = at + sep.byte_length() :])))


def strip_prefix(text: String, prefix: String) -> Optional[String]:
    """`str::strip_prefix`: `text` without `prefix`, or none when it does not start with it."""
    if not text.startswith(prefix):
        return None
    return Optional[String](String(text[byte = prefix.byte_length() :]))


def strip_suffix(text: String, suffix: String) -> Optional[String]:
    """`str::strip_suffix`: `text` without `suffix`, or none when it does not end with it."""
    if not text.endswith(suffix):
        return None
    return Optional[String](String(text[byte = 0 : text.byte_length() - suffix.byte_length()]))


def rsplitn3(text: String, sep: String) -> Optional[Tuple[String, String, String]]:
    """`rsplitn(3, sep)`: the last piece, the one before it and the rest; none unless `text` has three pieces."""
    var last = rsplit_once(text, sep)
    if not last:
        return None
    var rest = last.value()[0]
    var second = rsplit_once(rest, sep)
    if not second:
        return None
    return Optional[Tuple[String, String, String]]((last.value()[1], second.value()[1], second.value()[0]))


def starts_with_whitespace(text: String) -> Bool:
    """`text.starts_with(char::is_whitespace)`: the first code point is Unicode White_Space."""
    var cp = _first_code_point(text)
    return cp >= 0 and is_white_space(cp)


def trim_end(text: String) -> String:
    """`str::trim_end`: `text` without the Unicode White_Space at its end."""
    var bytes = text.as_bytes()
    var end = len(bytes)
    while end > 0:
        var at = end - 1
        while at > 0 and (Int(bytes[at]) & 0xC0) == 0x80:
            at -= 1
        if not is_white_space(_cp_value(bytes, at, end - at)):
            break
        end = at
    return String(text[byte=:end])


def _is_digit(b: UInt8) -> Bool:
    return b >= UInt8(ord("0")) and b <= UInt8(ord("9"))


def _parse_unsigned(text: String, max: UInt64) -> Optional[UInt64]:
    """The digits of `text` (one leading `+` allowed) as a number no larger than `max`, or none."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    var i = 0
    if n > 0 and bytes[0] == UInt8(ord("+")):
        i = 1
    if i >= n:
        return None
    var value: UInt64 = 0
    while i < n:
        if not _is_digit(bytes[i]):
            return None
        var digit = UInt64(Int(bytes[i]) - ord("0"))
        if value > (max - digit) // 10:
            return None
        value = value * 10 + digit
        i += 1
    return Optional[UInt64](value)


def parse_u64(text: String) -> Optional[UInt64]:
    """`u64::from_str`: an optional `+`, digits only, overflow refused."""
    return _parse_unsigned(text, UInt64.MAX)


def parse_u8(text: String) -> Optional[UInt8]:
    """`u8::from_str`: as `parse_u64`, 0 to 255."""
    var found = _parse_unsigned(text, 255)
    if not found:
        return None
    return Optional[UInt8](UInt8(found.value()))


def sat_add_u64(a: UInt64, b: UInt64) -> UInt64:
    """`u64::saturating_add`."""
    if a > UInt64.MAX - b:
        return UInt64.MAX
    return a + b


def sat_add_u32(a: UInt32, b: UInt32) -> UInt32:
    """`u32::saturating_add`."""
    if a > UInt32.MAX - b:
        return UInt32.MAX
    return a + b


def sat_sub_u64(a: UInt64, b: UInt64) -> UInt64:
    """`u64::saturating_sub`."""
    if b >= a:
        return 0
    return a - b


def _bytes_less(a: String, b: String) -> Bool:
    """Whether `a` comes before `b` in byte order."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = min(len(x), len(y))
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def name_set(names: List[String]) -> List[String]:
    """A `BTreeSet<String>`: `names` byte-sorted, each once."""
    var out = List[String]()
    for i in range(len(names)):
        var name = names[i]
        var at = 0
        var present = False
        while at < len(out):
            if out[at] == name:
                present = True
                break
            if not _bytes_less(out[at], name):
                break
            at += 1
        if not present:
            out.insert(at, name.copy())
    return out^


def contains_name(names: List[String], name: String) -> Bool:
    """Linear membership: compares each element, never assumes `names` is sorted."""
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False
