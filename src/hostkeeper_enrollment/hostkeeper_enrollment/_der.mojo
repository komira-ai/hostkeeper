# =============================================================================
# _der.mojo -- the few fields of DER this package reads for itself.
# =============================================================================
#
# komira's `crypto.cert` parses a certificate and a request, but re-encodes the
# key it reads: the profile holds the bytes the key arrived as (the raw
# SubjectPublicKeyInfo), so they are walked out of the DER here with komira's
# asn1 helpers. The ECDSA signature of a certificate or request is split into
# the fixed-width r and s that `crypto.ecdsa_p256_verify` takes. This is
# encoding, not cryptography: no primitive is written here (Decision D15).
# =============================================================================

from crypto.cert import (
    ASN1_CLASS_CONTEXT,
    ASN1_CLASS_UNIVERSAL,
    ASN1_TAG_INTEGER,
    ASN1_TAG_SEQUENCE,
    DerTlv,
    der_parse_tlv,
)


def _copy_of(bytes: Span[UInt8, _], start: Int, end: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(start, end):
        out.append(bytes[i])
    return out^


def _skip(bytes: Span[UInt8, _], at: Int, count: Int) raises -> Int:
    """The offset after `count` TLVs read from `at`."""
    var pos = at
    for _ in range(count):
        pos = der_parse_tlv(bytes, pos).end_pos
    return pos


def _spki_at(bytes: Span[UInt8, _], at: Int) raises -> List[UInt8]:
    """The whole TLV read at `at`, as bytes."""
    return _copy_of(bytes, at, der_parse_tlv(bytes, at).end_pos)


def request_spki(csr_der: Span[UInt8, _]) -> List[UInt8]:
    """The SubjectPublicKeyInfo of a DER PKCS#10 request, byte for byte as it arrived: the third member of the
    certification request info (after the version and the subject). Empty when the request is not DER of that shape.
    """
    try:
        var top = der_parse_tlv(csr_der, 0)
        var info = der_parse_tlv(csr_der, top.value_pos)
        return _spki_at(csr_der, _skip(csr_der, info.value_pos, 2))
    except:
        return List[UInt8]()


def certificate_spki(certificate_der: Span[UInt8, _]) -> List[UInt8]:
    """The SubjectPublicKeyInfo of a DER X.509 certificate, byte for byte as it arrived: the member of the
    TBSCertificate after the validity and the subject (the version `[0]`, when there is one, comes first). Empty when
    the certificate is not DER of that shape.
    """
    try:
        var top = der_parse_tlv(certificate_der, 0)
        var tbs = der_parse_tlv(certificate_der, top.value_pos)
        var pos = tbs.value_pos
        var first = der_parse_tlv(certificate_der, pos)
        if first.tag.class_ == ASN1_CLASS_CONTEXT:
            pos = first.end_pos
        # The serial, the signature algorithm, the issuer, the validity and the subject.
        return _spki_at(certificate_der, _skip(certificate_der, pos, 5))
    except:
        return List[UInt8]()


def _integer_32(bytes: Span[UInt8, _], tlv: DerTlv) -> Optional[List[UInt8]]:
    """The DER INTEGER `tlv` as 32 big-endian bytes, when it is a minimal non-negative integer of at most 32 bytes."""
    if tlv.tag.class_ != ASN1_CLASS_UNIVERSAL or tlv.tag.constructed or tlv.tag.tag_number != ASN1_TAG_INTEGER:
        return Optional[List[UInt8]]()
    var start = tlv.value_pos
    var length = tlv.value_len
    if length == 0 or bytes[start] >= 0x80:
        return Optional[List[UInt8]]()
    if bytes[start] == 0 and length > 1:
        # Only a zero that keeps the next byte's top bit from being a sign is minimal.
        if bytes[start + 1] < 0x80:
            return Optional[List[UInt8]]()
        start += 1
        length -= 1
    if length > 32:
        return Optional[List[UInt8]]()
    var out = List[UInt8]()
    for _ in range(32 - length):
        out.append(0)
    for i in range(start, start + length):
        out.append(bytes[i])
    return Optional[List[UInt8]](out^)


def ecdsa_signature_rs(signature_der: Span[UInt8, _]) -> Optional[List[UInt8]]:
    """An ASN.1 DER ECDSA signature (`SEQUENCE { INTEGER r, INTEGER s }`, nothing after it) as the 64 bytes r || s,
    each 32 big-endian bytes; `None` when it is not one.
    """
    try:
        var top = der_parse_tlv(signature_der, 0)
        if (
            top.tag.class_ != ASN1_CLASS_UNIVERSAL
            or not top.tag.constructed
            or top.tag.tag_number != ASN1_TAG_SEQUENCE
            or top.end_pos != len(signature_der)
        ):
            return Optional[List[UInt8]]()
        var r_tlv = der_parse_tlv(signature_der, top.value_pos)
        var s_tlv = der_parse_tlv(signature_der, r_tlv.end_pos)
        if s_tlv.end_pos != top.end_pos:
            return Optional[List[UInt8]]()
        var r = _integer_32(signature_der, r_tlv)
        var s = _integer_32(signature_der, s_tlv)
        if not r or not s:
            return Optional[List[UInt8]]()
        var out = r.take()
        out.extend(s.take())
        return Optional[List[UInt8]](out^)
    except:
        return Optional[List[UInt8]]()
