# =============================================================================
# encode.mojo -- text as the JSON the gateway reads.
# =============================================================================
#
# The port of crates/hostkeeper-hk/src/encode.rs: a flag's value by the kind of
# its field, a string, the whole seconds of a timeout. All of it is on bytes: a
# value is copied into the request as it came.
# =============================================================================

from hostkeeper_hk.command import Field
from hostkeeper_hk.table import Enc, enc_of
from hostkeeper_hk.text import is_digit, join, slice_text, strip_prefix
from hostkeeper_hk.world import Stop


comptime _HEX = "0123456789abcdef"


def json_string(text: String) -> String:
    """`text` as a JSON string: `"` and `\\` escaped, bytes 0x20 to 0x7E as
    they are, the controls below 0x20 as `\\u00xx` in lower case, and every
    other byte as it is."""
    var out = List[UInt8](capacity=text.byte_length() + 2)
    out.append(UInt8(ord('"')))
    var hex = _HEX.as_bytes()
    for b in text.as_bytes():
        if b == UInt8(ord('"')):
            out.append(UInt8(ord("\\")))
            out.append(UInt8(ord('"')))
        elif b == UInt8(ord("\\")):
            out.append(UInt8(ord("\\")))
            out.append(UInt8(ord("\\")))
        elif b < 0x20:
            for c in "\\u00".as_bytes():
                out.append(c)
            out.append(hex[Int(b >> 4)])
            out.append(hex[Int(b & 0xF)])
        else:
            out.append(b)
    out.append(UInt8(ord('"')))
    return String(unsafe_from_utf8=Span(out))


def seconds(text: String) -> Int:
    """`text` as a whole number of seconds a timeout or a hold takes: 1 to
    999999, no sign, no leading zero; 0 when it is not one."""
    var b = text.as_bytes()
    if len(b) == 0 or len(b) > 6 or b[0] < UInt8(ord("1")) or b[0] > UInt8(ord("9")):
        return 0
    var n = 0
    for c in b:
        if not is_digit(c):
            return 0
        n = n * 10 + (Int(c) - ord("0"))
    return n


def _digits_end(b: Span[UInt8, _], start: Int) -> Int:
    """The index after the run of digits from `start`."""
    var at = start
    while at < len(b) and is_digit(b[at]):
        at += 1
    return at


def is_number(text: String) -> Bool:
    """Whether `text` is a number as `strtod` writes one, that is
    `-?([0-9]+(\\.[0-9]*)?|\\.[0-9]+)([eE][+-]?[0-9]+)?`."""
    var b = text.as_bytes()
    var at = 0
    if at < len(b) and b[at] == UInt8(ord("-")):
        at += 1
    var int_end = _digits_end(b, at)
    if int_end > at:
        at = int_end
        if at < len(b) and b[at] == UInt8(ord(".")):
            at = _digits_end(b, at + 1)
    else:
        if at >= len(b) or b[at] != UInt8(ord(".")):
            return False
        var frac_end = _digits_end(b, at + 1)
        if frac_end == at + 1:
            return False
        at = frac_end
    if at == len(b):
        return True
    if b[at] != UInt8(ord("e")) and b[at] != UInt8(ord("E")):
        return False
    at += 1
    if at < len(b) and (b[at] == UInt8(ord("+")) or b[at] == UInt8(ord("-"))):
        at += 1
    var exp_end = _digits_end(b, at)
    return exp_end > at and exp_end == len(b)


def _less_or_equal(digits: String, limit: String) -> Bool:
    """Whether the decimal `digits` (no leading zero) is at most `limit`."""
    if digits.byte_length() != limit.byte_length():
        return digits.byte_length() < limit.byte_length()
    return digits <= limit


def _integer(field: Field, enc: Enc, text: String) raises Stop -> String:
    """An integer flag's text as a JSON value: a number for 32 bits and a
    string for 64, as proto3 JSON writes them; the digits only, with an
    optional `-`, leading zeros dropped, `-0` as `0`."""
    var what: String
    var signed: Bool
    # The largest magnitude above zero, and below it for a signed type.
    var above: String
    var below: String
    if enc == Enc.I32:
        what = "a 32-bit signed integer"
        signed = True
        above = "2147483647"
        below = "2147483648"
    elif enc == Enc.U32:
        what = "a 32-bit unsigned integer"
        signed = False
        above = "4294967295"
        below = "0"
    elif enc == Enc.I64:
        what = "a 64-bit signed integer"
        signed = True
        above = "9223372036854775807"
        below = "9223372036854775808"
    else:
        what = "a 64-bit unsigned integer"
        signed = False
        above = "18446744073709551615"
        below = "0"
    var refusal = "--" + field.flag + " takes " + what
    var negative = text.byte_length() > 0 and text.as_bytes()[0] == UInt8(ord("-"))
    var digits = strip_prefix(text, "-") if negative else text
    var b = digits.as_bytes()
    if len(b) == 0:
        raise Stop.usage(refusal)
    for c in b:
        if not is_digit(c):
            raise Stop.usage(refusal)
    var significant = 0
    while significant < len(b) - 1 and b[significant] == UInt8(ord("0")):
        significant += 1
    digits = slice_text(digits, significant, len(b))
    negative = negative and digits != "0"
    if negative and not signed:
        raise Stop.usage(refusal)
    if not _less_or_equal(digits, below if negative else above):
        raise Stop.usage(refusal)
    var out = String()
    var quoted = enc == Enc.I64 or enc == Enc.U64
    if quoted:
        out += '"'
    if negative:
        out += "-"
    out += digits
    if quoted:
        out += '"'
    return out^


def encode(field: Field, text: String) raises Stop -> String:
    """`text` as one value of `field`, as JSON."""
    var enc = enc_of(field.kind)
    if enc == Enc.STRING:
        return json_string(text)
    if enc == Enc.BOOL:
        if text == "true" or text == "false":
            return text
        raise Stop.usage("--" + field.flag + " takes true or false")
    if enc == Enc.ENUM:
        var names = List[String]()
        for v in field.enum_values:
            if v.flag == text:
                return '"' + v.name + '"'
            names.append(v.flag)
        raise Stop.usage(
            "--" + field.flag + " takes one of: " + join(names, ", ")
        )
    if enc == Enc.FLOAT:
        if not (
            text == "NaN"
            or text == "Infinity"
            or text == "-Infinity"
            or is_number(text)
        ):
            raise Stop.usage("--" + field.flag + " takes a number")
        return '"' + text + '"'
    return _integer(field, enc, text)
