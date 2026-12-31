# =============================================================================
# _text.mojo -- the byte-level helpers the grammars of this package share.
# =============================================================================
#
# Not a port of one Rust file: it holds the string operations the Rust modules
# get from `str` (slicing, splitting, number reading) and the comparison of two
# `Optional` values. Every length is in bytes, as Rust's `str::len` is.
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


def is_alpha(byte: Int) -> Bool:
    """Whether `byte` is an ASCII letter."""
    return (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122)


def is_alnum(byte: Int) -> Bool:
    """Whether `byte` is an ASCII letter or digit."""
    return is_alpha(byte) or is_digit(byte)


def is_hex_digit(byte: Int) -> Bool:
    """Whether `byte` is an ASCII hexadecimal digit of either case."""
    return is_digit(byte) or (byte >= 65 and byte <= 70) or (byte >= 97 and byte <= 102)


def hex_value(byte: Int) -> Int:
    """The value of the hexadecimal digit `byte` (either case)."""
    if is_digit(byte):
        return byte - 48
    if byte >= 97:
        return byte - 97 + 10
    return byte - 65 + 10


comptime _HEX_DIGITS = "0123456789abcdef"


def hex_lower(value: Int) -> String:
    """`value` (not negative) in lower-case hexadecimal, with no leading zero."""
    if value == 0:
        return String("0")
    var digits = String(_HEX_DIGITS)
    var out = String()
    var rest = value
    while rest > 0:
        var digit = rest % 16
        var prefixed = String(digits[byte=digit : digit + 1]) + out
        out = prefixed^
        rest = rest // 16
    return out^


def all_digits(text: String) -> Bool:
    """Whether every byte of `text` is an ASCII digit (an empty text is)."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if not is_digit(Int(bytes[i])):
            return False
    return True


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


def find_byte(text: String, byte: Int) -> Int:
    """The index of the first byte of `text` equal to `byte`, or -1."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if Int(bytes[i]) == byte:
            return i
    return -1


def rfind_byte(text: String, byte: Int) -> Int:
    """The index of the last byte of `text` equal to `byte`, or -1."""
    var bytes = text.as_bytes()
    var i = len(bytes) - 1
    while i >= 0:
        if Int(bytes[i]) == byte:
            return i
        i -= 1
    return -1


def parse_u64(digits: String) -> Optional[UInt64]:
    """The number `digits` writes, or nothing for an empty text, a byte that is no digit, or a number past 64 bits."""
    var bytes = digits.as_bytes()
    if len(bytes) == 0:
        return Optional[UInt64]()
    var value = UInt64(0)
    for i in range(len(bytes)):
        var byte = Int(bytes[i])
        if not is_digit(byte):
            return Optional[UInt64]()
        var digit = UInt64(byte - 48)
        if value > (UInt64.max - digit) // 10:
            return Optional[UInt64]()
        value = value * 10 + digit
    return Optional[UInt64](value)


def sorted_strings(items: List[String]) -> List[String]:
    """`items` in byte order, which is the order of Rust's `BTreeSet<String>` and `BTreeMap<String, _>` keys."""
    var out = items.copy()
    for i in range(1, len(out)):
        var current = out[i].copy()
        var j = i - 1
        while j >= 0 and current < out[j]:
            out[j + 1] = out[j].copy()
            j -= 1
        out[j + 1] = current^
    return out^


def same_optional[T: Equatable & Copyable & Movable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether `a` and `b` are both empty or both hold equal values."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()
