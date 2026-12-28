# =============================================================================
# _text.mojo -- what Rust's `str` has that Mojo's `String` has not: the check that bytes are UTF-8, and Rust's
# `char::is_control`.
# =============================================================================


def is_utf8(bytes: Span[UInt8, _]) -> Bool:
    """Whether `bytes` are UTF-8 as Rust's `str::from_utf8` takes them: no overlong form, no surrogate, nothing above
    U+10FFFF, no truncated or stray continuation byte."""
    var i = 0
    var n = len(bytes)
    while i < n:
        var lead = Int(bytes[i])
        if lead < 0x80:
            i += 1
            continue
        var need: Int
        var low = 0x80
        var high = 0xBF
        if lead >= 0xC2 and lead <= 0xDF:
            need = 1
        elif lead == 0xE0:
            need = 2
            low = 0xA0
        elif lead >= 0xE1 and lead <= 0xEC:
            need = 2
        elif lead == 0xED:
            need = 2
            high = 0x9F
        elif lead >= 0xEE and lead <= 0xEF:
            need = 2
        elif lead == 0xF0:
            need = 3
            low = 0x90
        elif lead >= 0xF1 and lead <= 0xF3:
            need = 3
        elif lead == 0xF4:
            need = 3
            high = 0x8F
        else:
            return False
        if i + need >= n:
            return False
        var first = Int(bytes[i + 1])
        if first < low or first > high:
            return False
        for k in range(2, need + 1):
            var next = Int(bytes[i + k])
            if next < 0x80 or next > 0xBF:
                return False
        i += need + 1
    return True


def has_control(text: String) -> Bool:
    """Whether `text` holds a control character (Unicode category Cc: U+0000 to U+001F and U+007F to U+009F), as
    `char::is_control`. `text` is well-formed UTF-8."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    for i in range(n):
        var b = Int(bytes[i])
        if b < 0x20 or b == 0x7F:
            return True
        # U+0080 to U+009F are 0xC2 0x80 to 0xC2 0x9F.
        if b == 0xC2 and i + 1 < n and Int(bytes[i + 1]) < 0xA0:
            return True
    return False
