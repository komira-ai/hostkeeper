# =============================================================================
# _text.mojo -- the byte-level helpers the modules of this package share: what Rust's `str` has (slicing, splitting at a
# byte, ASCII classes) that Mojo's `String` has not. Every length is in bytes, as Rust's `str::len` is.
# =============================================================================


def slice(text: String, start: Int, end: Int) -> String:
    """The bytes of `text` from `start` up to `end`; both are on character boundaries."""
    return String(text[byte=start:end])


def tail(text: String, start: Int) -> String:
    """The bytes of `text` from `start` to its end."""
    return String(text[byte=start:text.byte_length()])


def is_digit(byte: Int) -> Bool:
    """Whether `byte` is an ASCII digit."""
    return byte >= 48 and byte <= 57


def is_lower_hex(byte: Int) -> Bool:
    """Whether `byte` is `0` to `9` or `a` to `f`."""
    return is_digit(byte) or (byte >= 97 and byte <= 102)


def is_ascii_graphic(byte: Int) -> Bool:
    """Whether `byte` is a visible ASCII character: `u8::is_ascii_graphic`."""
    return byte >= 0x21 and byte <= 0x7E


def split(text: String, separator: Int) -> List[String]:
    """The parts of `text` between the bytes equal to `separator`, empty parts kept: `a//b` is `a`, empty, `b`."""
    var parts = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if Int(bytes[i]) == separator:
            parts.append(slice(text, start, i))
            start = i + 1
    parts.append(tail(text, start))
    return parts^


def has_byte(text: String, byte: Int) -> Bool:
    """Whether some byte of `text` is `byte`."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if Int(bytes[i]) == byte:
            return True
    return False
