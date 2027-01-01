# =============================================================================
# utf8.mojo -- the check that bytes are UTF-8, as Rust's `std::str::from_utf8` makes it.
# =============================================================================
#
# Mojo's `String` does not check the bytes it is made of, and the PROXY protocol reader (a version 1 line is text or it is refused) and the file
# server (a name that decodes to bytes that are not UTF-8 is not found) must. The rule is the Rust one: no overlong form, no surrogate, nothing above
# U+10FFFF, no truncated or stray continuation byte.
# =============================================================================


def is_utf8(bytes: Span[UInt8, _]) -> Bool:
    """Whether `bytes` are well-formed UTF-8."""
    var i = 0
    var n = len(bytes)
    while i < n:
        var lead = Int(bytes[i])
        if lead < 0x80:
            i += 1
            continue
        var need = 0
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


def text_of(bytes: Span[UInt8, _]) -> String:
    """The text of well-formed UTF-8 `bytes` (check them with `is_utf8` first)."""
    var copy = List[UInt8](capacity=len(bytes))
    for i in range(len(bytes)):
        copy.append(bytes[i])
    return String(unsafe_from_utf8=Span(copy))
