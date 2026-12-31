# =============================================================================
# _certs.mojo -- reading a certificate over komira, for `verify`.
# =============================================================================
#
# The Rust crate reads a certificate with `x509-cert`. komira's `crypto.cert`
# parses one into fields, but it refuses a certificate whose two signature
# algorithm fields differ and it keeps neither the issuer's nor the key's raw
# bytes, which the checks of `verify` compare. This module walks the outer
# layers of the DER for itself (`raw_cert`, with komira's `der_parse_tlv`), splits
# a PEM bundle into its certificates (komira's `pem_decode` reads one block),
# reads a window out of komira's `DerTime` (`date.unix_of` turns it into unix seconds), writes an
# OID as dotted digits and reads the one extension komira has no helper for, key
# usage. No cryptography is written here.
# =============================================================================

from crypto.cert import (
    ASN1_CLASS_CONTEXT,
    ASN1_CLASS_UNIVERSAL,
    ASN1_TAG_BIT_STRING,
    ASN1_TAG_SEQUENCE,
    X509Certificate,
    der_parse_bit_string,
    der_parse_tlv,
)
from encoding import PEM_LABEL_CERTIFICATE, pem_decode

from hostkeeper_enroll.date import unix_of

comptime _BEGIN = "-----BEGIN "
comptime _END = "-----END "


def _has_prefix(bytes: Span[UInt8, _], at: Int, end: Int, prefix: StaticString) -> Bool:
    """Whether the bytes of `at` up to `end` start with `prefix`."""
    var p = prefix.as_bytes()
    if end - at < len(p):
        return False
    for i in range(len(p)):
        if bytes[at + i] != p[i]:
            return False
    return True


def pem_certificates(text: String) raises -> List[List[UInt8]]:
    """The DER of every block of `text`, in order, each of which must be a `CERTIFICATE` block that decodes. Text outside
    the blocks is skipped. Raises when `text` holds no block, a block has no END line, or a block is of another label or
    is not base64.
    """
    var bytes = text.as_bytes()
    var count = len(bytes)
    var out = List[List[UInt8]]()
    var pos = 0
    var block_start = -1
    while pos < count:
        var end = pos
        while end < count and bytes[end] != 0x0A:
            end += 1
        var lo = pos
        while lo < end and (bytes[lo] == 0x20 or bytes[lo] == 0x09):
            lo += 1
        var next = end + 1 if end < count else count
        if block_start < 0:
            if _has_prefix(bytes, lo, end, _BEGIN):
                block_start = pos
        elif _has_prefix(bytes, lo, end, _END):
            var block = String(unsafe_from_utf8=bytes[block_start:next])
            out.append(pem_decode(block, PEM_LABEL_CERTIFICATE))
            block_start = -1
        pos = next
    if block_start >= 0:
        raise Error("a PEM block has no END line")
    if len(out) == 0:
        raise Error("no PEM block")
    return out^


def _copy_of(bytes: Span[UInt8, _], start: Int, end: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(start, end):
        out.append(bytes[i])
    return out^


struct RawCert(Copyable, Movable):
    """The outer layers of a DER certificate, each as the bytes it arrived in (whole TLVs, tag and length included)."""

    var der: List[UInt8]
    """The whole certificate."""
    var tbs: List[UInt8]
    """The TBSCertificate: what the signature covers."""
    var issuer: List[UInt8]
    """The issuer's Name."""
    var subject: List[UInt8]
    """The subject's Name."""
    var spki: List[UInt8]
    """The SubjectPublicKeyInfo."""
    var inner_alg: List[UInt8]
    """The `signature` AlgorithmIdentifier inside the TBSCertificate."""
    var outer_alg: List[UInt8]
    """The `signatureAlgorithm` AlgorithmIdentifier after it."""
    var signature: List[UInt8]
    """The payload of the signatureValue BIT STRING (without its unused-bits byte)."""

    def __init__(
        out self,
        var der: List[UInt8],
        var tbs: List[UInt8],
        var issuer: List[UInt8],
        var subject: List[UInt8],
        var spki: List[UInt8],
        var inner_alg: List[UInt8],
        var outer_alg: List[UInt8],
        var signature: List[UInt8],
    ):
        self.der = der^
        self.tbs = tbs^
        self.issuer = issuer^
        self.subject = subject^
        self.spki = spki^
        self.inner_alg = inner_alg^
        self.outer_alg = outer_alg^
        self.signature = signature^


def _expect_sequence(der: Span[UInt8, _], at: Int) raises -> Int:
    """The end of the SEQUENCE read at `at`."""
    var tlv = der_parse_tlv(der, at)
    if tlv.tag.class_ != ASN1_CLASS_UNIVERSAL or tlv.tag.tag_number != ASN1_TAG_SEQUENCE:
        raise Error("not a SEQUENCE")
    return tlv.end_pos


def raw_cert(der: Span[UInt8, _]) raises -> RawCert:
    """The layers of the DER certificate `der`, nothing after it. Raises when `der` is not a certificate's outer
    structure (a SEQUENCE of the TBSCertificate, an AlgorithmIdentifier and a BIT STRING).
    """
    var top = der_parse_tlv(der, 0)
    if top.tag.class_ != ASN1_CLASS_UNIVERSAL or top.tag.tag_number != ASN1_TAG_SEQUENCE:
        raise Error("the certificate is not a SEQUENCE")
    if top.end_pos != len(der):
        raise Error("bytes follow the certificate")
    var tbs_end = _expect_sequence(der, top.value_pos)
    var tbs = der_parse_tlv(der, top.value_pos)
    var pos = tbs.value_pos
    var first = der_parse_tlv(der, pos)
    if first.tag.class_ == ASN1_CLASS_CONTEXT:
        pos = first.end_pos
    # The serial number.
    pos = der_parse_tlv(der, pos).end_pos
    var inner_end = _expect_sequence(der, pos)
    var inner_alg = _copy_of(der, pos, inner_end)
    pos = inner_end
    var issuer_end = _expect_sequence(der, pos)
    var issuer = _copy_of(der, pos, issuer_end)
    pos = issuer_end
    # The validity.
    pos = _expect_sequence(der, pos)
    var subject_end = _expect_sequence(der, pos)
    var subject = _copy_of(der, pos, subject_end)
    pos = subject_end
    var spki_end = _expect_sequence(der, pos)
    var spki = _copy_of(der, pos, spki_end)
    var outer_end = _expect_sequence(der, tbs_end)
    var outer_alg = _copy_of(der, tbs_end, outer_end)
    var signature_tlv = der_parse_tlv(der, outer_end)
    if (
        signature_tlv.tag.class_ != ASN1_CLASS_UNIVERSAL
        or signature_tlv.tag.tag_number != ASN1_TAG_BIT_STRING
        or signature_tlv.end_pos != top.end_pos
    ):
        raise Error("the signature is not a BIT STRING")
    var bits = der_parse_bit_string(der[signature_tlv.value_pos : signature_tlv.end_pos])
    var signature = bits.bytes.copy()
    return RawCert(
        _copy_of(der, 0, len(der)),
        _copy_of(der, top.value_pos, tbs_end),
        issuer^,
        subject^,
        spki^,
        inner_alg^,
        outer_alg^,
        signature^,
    )


def oid_text(oid: List[UInt32]) -> String:
    """`oid` as dotted digits: `1.3.6.1.4.1.55555.1`."""
    var out = String()
    for i in range(len(oid)):
        if i > 0:
            out += "."
        out += String(Int(oid[i]))
    return out^


def _key_usage_oid() -> List[UInt32]:
    var oid: List[UInt32] = [2, 5, 29, 15]
    return oid^


def key_usage_digital_signature(cert: X509Certificate) raises -> Optional[Bool]:
    """Whether the keyUsage extension of `cert` allows digital signatures (bit 0 of its BIT STRING); `None` when `cert`
    has no keyUsage extension. Raises when the extension appears more than once or its value is not one BIT STRING.
    """
    var oid = _key_usage_oid()
    var found = -1
    for i in range(len(cert.extensions)):
        if cert.extensions[i].oid == oid:
            if found >= 0:
                raise Error("keyUsage: the extension appears more than once")
            found = i
    if found < 0:
        return Optional[Bool]()
    var value = cert.extensions[found].value.copy()
    var span = Span(value)
    var tlv = der_parse_tlv(span, 0)
    if tlv.tag.class_ != ASN1_CLASS_UNIVERSAL or tlv.tag.tag_number != ASN1_TAG_BIT_STRING:
        raise Error("keyUsage: the value is not a BIT STRING")
    if tlv.end_pos != len(span):
        raise Error("keyUsage: bytes follow the BIT STRING")
    var bits = der_parse_bit_string(span[tlv.value_pos : tlv.end_pos])
    if len(bits.bytes) == 0:
        return Optional[Bool](False)
    return Optional[Bool]((bits.bytes[0] & 0x80) != 0)


def window(cert: X509Certificate) -> Tuple[UInt64, UInt64]:
    """`not_before` and `not_after` of `cert` in seconds since the unix epoch."""
    return (unix_of(cert.not_before), unix_of(cert.not_after))
