# =============================================================================
# _der.mojo -- the DER the host key needs and komira does not write.
# =============================================================================
#
# komira's `crypto.cert` reads DER and builds requests and certificates, but it
# gives no way to write a signature as DER, to read the scalar out of a PKCS#8
# key, or to write the SEC1 form of a scalar. This is encoding, not
# cryptography: every primitive (the signature, the key checks) stays komira's.
#
#   * `ecdsa_der`: the 64 bytes `r || s` of komira's signature as the
#     `SEQUENCE { INTEGER r, INTEGER s }` of RFC 3279, each integer minimal
#     (leading zeros stripped, one zero kept in front of a high bit), as
#     RustCrypto's `DerSignature` writes it;
#   * `pkcs8_scalar`: the 32-byte private scalar of a PKCS#8 P-256 key;
#   * `sec1_der`: the SEC1 `ECPrivateKey` of a scalar naming prime256v1, which
#     komira's `P256PrivateKey.from_pem` turns into the key;
#   * `scalar_is_valid`: whether 32 bytes are a P-256 scalar (1 through n - 1);
#   * `tlv`, `integer`, `length`: the writer the tests of this package use.
# =============================================================================

from crypto.cert import (
    ASN1_CLASS_UNIVERSAL,
    ASN1_TAG_INTEGER,
    ASN1_TAG_OCTET_STRING,
    ASN1_TAG_SEQUENCE,
    DerTlv,
    der_parse_tlv,
)

def bytes_of(*values: UInt8) -> List[UInt8]:
    """The bytes `values` as a list (a list literal of the writer's constants)."""
    var out = List[UInt8]()
    for value in values:
        out.append(value)
    return out^


comptime SEQUENCE_TAG = UInt8(0x30)
"""The identifier octet of a SEQUENCE."""
comptime INTEGER_TAG = UInt8(0x02)
"""The identifier octet of an INTEGER."""

def _order() -> List[UInt8]:
    """The order n of the P-256 group, big-endian."""
    return bytes_of(
        0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00,
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xBC, 0xE6, 0xFA, 0xAD, 0xA7, 0x17, 0x9E, 0x84,
        0xF3, 0xB9, 0xCA, 0xC2, 0xFC, 0x63, 0x25, 0x51,
    )


def length(n: Int) -> List[UInt8]:
    """The DER length octets of a value of `n` bytes: the short form below 128, else the long form."""
    var out = List[UInt8]()
    if n < 128:
        out.append(UInt8(n))
    elif n < 256:
        out.append(0x81)
        out.append(UInt8(n))
    else:
        out.append(0x82)
        out.append(UInt8(n >> 8))
        out.append(UInt8(n & 0xFF))
    return out^


def tlv(tag: UInt8, body: Span[UInt8, _]) -> List[UInt8]:
    """The TLV of identifier octet `tag` around `body`."""
    var out = List[UInt8]()
    out.append(tag)
    out.extend(Span(length(len(body))))
    out.extend(Span(body))
    return out^


def integer(bytes: Span[UInt8, _]) -> List[UInt8]:
    """The INTEGER of the unsigned big-endian `bytes`, minimal: leading zeros stripped (one zero byte stays for 0), one zero
    byte put in front when the top bit is set so the value is not negative."""
    var start = 0
    while start + 1 < len(bytes) and bytes[start] == 0:
        start += 1
    var body = List[UInt8]()
    if len(bytes) == 0 or bytes[start] >= 0x80:
        body.append(0)
    if len(bytes) > 0:
        for i in range(start, len(bytes)):
            body.append(bytes[i])
    return tlv(INTEGER_TAG, Span(body))


def ecdsa_der(rs: Span[UInt8, _]) -> List[UInt8]:
    """The ASN.1 DER signature of the 64 bytes `r || s` (32 big-endian bytes each): `SEQUENCE { INTEGER r, INTEGER s }`."""
    var body = integer(rs[0:32])
    body.extend(Span(integer(rs[32:64])))
    return tlv(SEQUENCE_TAG, Span(body))


def scalar_is_valid(scalar: Span[UInt8, _]) -> Bool:
    """Whether `scalar` is a P-256 private scalar: 32 bytes, big-endian, at least 1 and below the group order."""
    if len(scalar) != 32:
        return False
    var zero = True
    for i in range(32):
        if scalar[i] != 0:
            zero = False
    if zero:
        return False
    var order = _order()
    for i in range(32):
        if scalar[i] < order[i]:
            return True
        if scalar[i] > order[i]:
            return False
    # Equal to the order: not a scalar.
    return False


def sec1_der(scalar: Span[UInt8, _]) -> List[UInt8]:
    """The SEC1 `ECPrivateKey` (RFC 5915) of the 32-byte `scalar`, naming prime256v1 and carrying no public key."""
    var out = bytes_of(0x30, 0x31, 0x02, 0x01, 0x01, 0x04, 0x20)
    out.extend(scalar)
    # The parameters `[0] { OID prime256v1 }`.
    out.extend(bytes_of(0xA0, 0x0A, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07))
    return out^


def pkcs8_der_with_public(scalar: Span[UInt8, _], public_point: Span[UInt8, _]) -> List[UInt8]:
    """The PKCS#8 `PrivateKeyInfo` of a P-256 key in the encoding RustCrypto writes: 138 bytes, the `ECPrivateKey` carrying the
    65-byte uncompressed `public_point` after the 32-byte `scalar` (komira writes the 67-byte form without it)."""
    var out = bytes_of(
        0x30, 0x81, 0x87, 0x02, 0x01, 0x00, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x04, 0x6D, 0x30, 0x6B, 0x02, 0x01, 0x01, 0x04, 0x20,
    )
    out.extend(scalar)
    out.extend(bytes_of(0xA1, 0x44, 0x03, 0x42, 0x00))
    out.extend(public_point)
    return out^


def _expect(bytes: Span[UInt8, _], at: Int, tag: UInt32, constructed: Bool, what: String) raises -> DerTlv:
    """The TLV at `at`, which must be a universal one of `tag`; its absence names `what`."""
    var found = der_parse_tlv(bytes, at)
    if (
        found.tag.class_ != ASN1_CLASS_UNIVERSAL
        or found.tag.tag_number != tag
        or found.tag.constructed != constructed
    ):
        raise Error("the PKCS#8 key has no " + what + " where it should")
    return found^


def pkcs8_scalar(pkcs8: Span[UInt8, _]) raises -> List[UInt8]:
    """The 32-byte private scalar of the DER PKCS#8 P-256 key `pkcs8`: the OCTET STRING of its ECPrivateKey. Raises when the
    bytes are not shaped so."""
    var top = _expect(pkcs8, 0, ASN1_TAG_SEQUENCE, True, "outer SEQUENCE")
    var version = _expect(pkcs8, top.value_pos, ASN1_TAG_INTEGER, False, "version")
    var algorithm = _expect(pkcs8, version.end_pos, ASN1_TAG_SEQUENCE, True, "algorithm SEQUENCE")
    var wrapped = _expect(pkcs8, algorithm.end_pos, ASN1_TAG_OCTET_STRING, False, "private key OCTET STRING")
    var inner = pkcs8[wrapped.value_pos : wrapped.value_pos + wrapped.value_len]
    var key = _expect(inner, 0, ASN1_TAG_SEQUENCE, True, "ECPrivateKey SEQUENCE")
    var key_version = _expect(inner, key.value_pos, ASN1_TAG_INTEGER, False, "ECPrivateKey version")
    var scalar = _expect(inner, key_version.end_pos, ASN1_TAG_OCTET_STRING, False, "private scalar")
    if scalar.value_len != 32:
        raise Error("the PKCS#8 key's scalar has " + String(scalar.value_len) + " bytes, not 32")
    var out = List[UInt8]()
    for i in range(scalar.value_pos, scalar.value_pos + 32):
        out.append(inner[i])
    return out^
