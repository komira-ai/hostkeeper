# =============================================================================
# serve_text.mojo -- the byte-level helpers the modules of `serve` share: what Rust's `str` and `Option` have that Mojo's
# `String` and `Optional` have not. Every length is in bytes, as Rust's `str::len` is.
# =============================================================================


def slice(text: String, start: Int, end: Int) -> String:
    """The bytes of `text` from `start` up to `end`; both are on character boundaries."""
    return String(text[byte=start:end])


def tail(text: String, start: Int) -> String:
    """The bytes of `text` from `start` to its end."""
    return String(text[byte=start : text.byte_length()])


def find_byte(text: String, byte: Int) -> Int:
    """The index of the first `byte` in `text`; -1 when it is not there."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if Int(bytes[i]) == byte:
            return i
    return -1


def split(text: String, separator: Int) -> List[String]:
    """`text.split(separator)`: the parts between each `separator` byte, empty parts kept."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if Int(bytes[i]) == separator:
            out.append(slice(text, start, i))
            start = i + 1
    out.append(tail(text, start))
    return out^


def same_optional[T: Equatable & Copyable & Movable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether `a` and `b` are both empty or both hold equal values."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()


def join(parts: List[String], separator: String) -> String:
    """The parts, each after the first preceded by `separator`."""
    var out = String()
    for i in range(len(parts)):
        if i > 0:
            out += separator
        out += parts[i]
    return out^


def is_digit(byte: Int) -> Bool:
    """Whether `byte` is an ASCII digit."""
    return byte >= 48 and byte <= 57


struct Why(Copyable, Movable, Writable):
    """The reason a job of the run did not end well, as the line it is logged with says it."""

    var text: String

    def __init__(out self, text: String):
        self.text = text.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def find_last_byte(text: String, byte: Int) -> Int:
    """The index of the last `byte` in `text`; -1 when there is none."""
    var bytes = text.as_bytes()
    var i = len(bytes) - 1
    while i >= 0:
        if Int(bytes[i]) == byte:
            return i
        i -= 1
    return -1


def is_utf8(bytes: List[UInt8]) -> Bool:
    """Whether `bytes` are well-formed UTF-8: no stray continuation byte, no overlong form, no surrogate, nothing above
    U+10FFFF. What Rust's `String::from_utf8` checks."""
    var i = 0
    var n = len(bytes)
    while i < n:
        var b = Int(bytes[i])
        if b < 0x80:
            i += 1
            continue
        var need = 0
        var low = 0x80
        var high = 0xBF
        if b >= 0xC2 and b <= 0xDF:
            need = 1
        elif b == 0xE0:
            need = 2
            low = 0xA0
        elif (b >= 0xE1 and b <= 0xEC) or b == 0xEE or b == 0xEF:
            need = 2
        elif b == 0xED:
            need = 2
            high = 0x9F
        elif b == 0xF0:
            need = 3
            low = 0x90
        elif b >= 0xF1 and b <= 0xF3:
            need = 3
        elif b == 0xF4:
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
