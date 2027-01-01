# =============================================================================
# text_bytes.mojo -- bytes read as UTF-8 text, as Rust's `String::from_utf8` takes them.
# =============================================================================
#
# `from_utf8` of the job server's answer in crates/hostkeeper-coordinator/src/job_server.rs: the whole answer is text, or it is
# no text at all (`ReadError::NotText`). Mojo's `String` does not check the bytes it is made from, so `is_utf8` does: a
# character is 1 to 4 bytes, the shortest form of its code point, not a surrogate and not past U+10FFFF.
# =============================================================================


def is_utf8(bytes: List[UInt8]) -> Bool:
    """Whether `bytes` are well-formed UTF-8."""
    var n = len(bytes)
    var i = 0
    while i < n:
        var c = Int(bytes[i])
        if c < 0x80:
            i += 1
            continue
        var extra = 0
        var low = 0x80
        var high = 0xBF
        if c >= 0xC2 and c <= 0xDF:
            extra = 1
        elif c >= 0xE0 and c <= 0xEF:
            extra = 2
            if c == 0xE0:
                low = 0xA0
            elif c == 0xED:
                high = 0x9F
        elif c >= 0xF0 and c <= 0xF4:
            extra = 3
            if c == 0xF0:
                low = 0x90
            elif c == 0xF4:
                high = 0x8F
        else:
            return False
        if i + extra >= n:
            return False
        var first = Int(bytes[i + 1])
        if first < low or first > high:
            return False
        for k in range(2, extra + 1):
            var b = Int(bytes[i + k])
            if b < 0x80 or b > 0xBF:
                return False
        i += extra + 1
    return True


def text_of(bytes: List[UInt8]) -> String:
    """The text `bytes` are; they are well-formed UTF-8 (`is_utf8`)."""
    return String(unsafe_from_utf8=Span(bytes))
