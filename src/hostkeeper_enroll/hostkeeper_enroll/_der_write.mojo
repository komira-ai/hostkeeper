# =============================================================================
# _der_write.mojo -- the few more elements of DER the test certificates are written from (`tlv`, `integer` and `length`
# are in `_der`).
# =============================================================================
#
# komira reads DER and has no writer, and its certificate template cannot say what several tests need said (a critical
# extension nobody knows, a subjectAltName that is not GeneralNames, an extension twice, an issuer that is not the
# signer's), so the package writes the bytes itself. This is encoding, not cryptography: a signature is made by
# `testcerts` with komira's `ecdsa_p256_sign_deterministic`.
# =============================================================================

from hostkeeper_enroll._der import integer, tlv

comptime TAG_BOOLEAN = UInt8(0x01)
comptime TAG_INTEGER = UInt8(0x02)
comptime TAG_BIT_STRING = UInt8(0x03)
comptime TAG_OCTET_STRING = UInt8(0x04)
comptime TAG_OID = UInt8(0x06)
comptime TAG_UTF8_STRING = UInt8(0x0C)
comptime TAG_UTC_TIME = UInt8(0x17)
comptime TAG_GENERALIZED_TIME = UInt8(0x18)
comptime TAG_IA5_STRING = UInt8(0x16)
comptime TAG_SEQUENCE = UInt8(0x30)
comptime TAG_SET = UInt8(0x31)


def sequence(body: Span[UInt8, _]) -> List[UInt8]:
    """A SEQUENCE of the elements `body`."""
    return tlv(TAG_SEQUENCE, body)


def integer_of(value: UInt64) -> List[UInt8]:
    """The INTEGER of the number `value`."""
    var bytes = List[UInt8]()
    for i in range(8):
        bytes.append(UInt8((value >> UInt64(8 * (7 - i))) & UInt64(0xFF)))
    return integer(Span(bytes))


def boolean(value: Bool) -> List[UInt8]:
    """A BOOLEAN."""
    var body = List[UInt8]()
    if value:
        body.append(UInt8(0xFF))
    else:
        body.append(UInt8(0))
    return tlv(TAG_BOOLEAN, Span(body))


def oid(arcs: List[UInt32]) -> List[UInt8]:
    """The OBJECT IDENTIFIER of `arcs` (at least two)."""
    var body = List[UInt8]()
    body.append(UInt8(arcs[0] * 40 + arcs[1]))
    for i in range(2, len(arcs)):
        var arc = arcs[i]
        var digits = List[UInt8]()
        digits.append(UInt8(arc & 0x7F))
        arc = arc >> 7
        while arc > 0:
            digits.append(UInt8((arc & 0x7F) | 0x80))
            arc = arc >> 7
        for j in range(len(digits)):
            body.append(digits[len(digits) - 1 - j])
    return tlv(TAG_OID, Span(body))


def text_element(tag: UInt8, text: String) -> List[UInt8]:
    """A string element of `tag` (UTF8String or IA5String) holding `text`."""
    var bytes = text.as_bytes()
    return tlv(tag, bytes)


def octet_string(body: Span[UInt8, _]) -> List[UInt8]:
    """An OCTET STRING of `body`."""
    return tlv(TAG_OCTET_STRING, body)


def bit_string(unused_bits: UInt8, body: Span[UInt8, _]) -> List[UInt8]:
    """A BIT STRING of `body` whose last byte leaves `unused_bits` bits unused."""
    var content = List[UInt8]()
    content.append(unused_bits)
    for i in range(len(body)):
        content.append(body[i])
    return tlv(TAG_BIT_STRING, Span(content))


def _civil(days: Int) -> Tuple[Int, Int, Int]:
    """The year, month and day of `days` after the epoch (days from civil, inverted)."""
    var z = days + 719468
    var era = z // 146097
    var doe = z - era * 146097
    var yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    var y = yoe + era * 400
    var doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    var mp = (5 * doy + 2) // 153
    var d = doy - (153 * mp + 2) // 5 + 1
    var m = mp + 3
    if m > 12:
        m -= 12
    if m <= 2:
        y += 1
    return (y, m, d)


def _two(n: Int) -> String:
    if n < 10:
        return "0" + String(n)
    return String(n)


def time_element(unix_secs: UInt64) -> List[UInt8]:
    """A certificate time: a UTCTime for a year before 2050, a GeneralizedTime from 2050 (and before 1950)."""
    var secs = Int(unix_secs)
    var day = _civil(secs // 86400)
    var rest = secs % 86400
    var year = day[0]
    var tail = (
        _two(day[1]) + _two(day[2]) + _two(rest // 3600) + _two((rest % 3600) // 60) + _two(rest % 60) + "Z"
    )
    if year >= 1950 and year < 2050:
        return text_element(TAG_UTC_TIME, _two(year % 100) + tail)
    return text_element(TAG_GENERALIZED_TIME, String(year) + tail)
