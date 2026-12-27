# =============================================================================
# _text.mojo -- what Rust's `str` and `String::from_utf8_lossy` have that
# Mojo's `String` has not.
# =============================================================================
#
# The Rust crate trims with `str::trim` and `str::trim_end` (every character
# with the Unicode `White_Space` property), asks `[u8]::trim_ascii` whether a
# run of bytes is only ASCII white space, and reads a hook's bytes with
# `String::from_utf8_lossy` (each maximal ill-formed run is one U+FFFD). Mojo's
# `String.strip` does not say which characters it strips, so these are written
# out, over bytes.
# =============================================================================


def is_white_space(cp: Int) -> Bool:
    """Whether the code point `cp` has the Unicode `White_Space` property, as
    Rust's `char::is_whitespace`."""
    if cp >= 0x09 and cp <= 0x0D:
        return True
    if cp == 0x20 or cp == 0x85 or cp == 0xA0 or cp == 0x1680:
        return True
    if cp >= 0x2000 and cp <= 0x200A:
        return True
    return cp == 0x2028 or cp == 0x2029 or cp == 0x202F or cp == 0x205F or cp == 0x3000


def _cp_len(lead: UInt8) -> Int:
    """How many bytes the character with the lead byte `lead` takes (a well-formed
    string has no other byte first)."""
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


def trim(text: String) -> String:
    """`text` without the white space at its start and its end, as Rust's `str::trim`."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    var start = 0
    while start < n:
        var length = _cp_len(bytes[start])
        if not is_white_space(_cp_value(bytes, start, length)):
            break
        start += length
    var end = n
    while end > start:
        var at = end - 1
        while at > start and (Int(bytes[at]) & 0xC0) == 0x80:
            at -= 1
        if not is_white_space(_cp_value(bytes, at, end - at)):
            break
        end = at
    return String(text[byte=start:end])


def trim_end(text: String) -> String:
    """`text` without the white space at its end, as Rust's `str::trim_end`."""
    var bytes = text.as_bytes()
    var end = len(bytes)
    while end > 0:
        var at = end - 1
        while at > 0 and (Int(bytes[at]) & 0xC0) == 0x80:
            at -= 1
        if not is_white_space(_cp_value(bytes, at, end - at)):
            break
        end = at
    return String(text[byte=0:end])


def is_ascii_blank(bytes: Span[UInt8, _]) -> Bool:
    """Whether `bytes` hold nothing but ASCII white space (space, tab, line feed,
    form feed, carriage return), as Rust's `trim_ascii().is_empty()`."""
    for b in bytes:
        var c = Int(b)
        if c != 0x20 and c != 0x09 and c != 0x0A and c != 0x0C and c != 0x0D:
            return False
    return True


def is_ascii_hexdigit(b: UInt8) -> Bool:
    """Whether `b` is an ASCII hexadecimal digit, either case."""
    var c = Int(b)
    return (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x46) or (c >= 0x61 and c <= 0x66)


def _decode(bytes: Span[UInt8, _], mut out: List[UInt8], mut ill_formed: Bool):
    """Appends `bytes` to `out`, each maximal ill-formed run as U+FFFD, and sets
    `ill_formed` when there was one (the decoder of the Unicode standard, which
    Rust's `from_utf8_lossy` is)."""
    var n = len(bytes)
    var i = 0
    while i < n:
        var c = Int(bytes[i])
        if c < 0x80:
            out.append(bytes[i])
            i += 1
            continue
        var need = 0
        var lo = 0x80
        var hi = 0xBF
        if c >= 0xC2 and c <= 0xDF:
            need = 1
        elif c == 0xE0:
            need = 2
            lo = 0xA0
        elif c == 0xED:
            need = 2
            hi = 0x9F
        elif c >= 0xE1 and c <= 0xEF:
            need = 2
        elif c == 0xF0:
            need = 3
            lo = 0x90
        elif c == 0xF4:
            need = 3
            hi = 0x8F
        elif c >= 0xF1 and c <= 0xF3:
            need = 3
        if need == 0:
            ill_formed = True
            out.append(UInt8(0xEF))
            out.append(UInt8(0xBF))
            out.append(UInt8(0xBD))
            i += 1
            continue
        var taken = 0
        while taken < need and i + 1 + taken < n:
            var next = Int(bytes[i + 1 + taken])
            var low = lo if taken == 0 else 0x80
            var high = hi if taken == 0 else 0xBF
            if next < low or next > high:
                break
            taken += 1
        if taken == need:
            for k in range(need + 1):
                out.append(bytes[i + k])
        else:
            ill_formed = True
            out.append(UInt8(0xEF))
            out.append(UInt8(0xBF))
            out.append(UInt8(0xBD))
        i += 1 + taken


def utf8_lossy(bytes: Span[UInt8, _]) -> String:
    """`bytes` as text, each ill-formed run replaced by one U+FFFD, as Rust's
    `String::from_utf8_lossy`."""
    var out = List[UInt8]()
    var ill_formed = False
    _decode(bytes, out, ill_formed)
    return String(unsafe_from_utf8=Span(out))


def is_utf8(bytes: Span[UInt8, _]) -> Bool:
    """Whether `bytes` are well-formed UTF-8."""
    var out = List[UInt8]()
    var ill_formed = False
    _decode(bytes, out, ill_formed)
    return not ill_formed
