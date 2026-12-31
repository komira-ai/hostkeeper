# =============================================================================
# test_certs.mojo -- the reading of certificates the refusals of `verify` stand
# on: the raw layers of a DER certificate, a PEM bundle split into its
# certificates, a certificate's time in unix seconds, an OID as text, key usage.
# =============================================================================
#
# A certificate here is one komira signs (`certificate_self_sign`, which can say
# the key usage and a window across the year 2050) or one the test CA of
# testcerts module of this package writes by hand; the layers `raw_cert`
# reads are held to what komira's own parser reads of the same bytes and to the
# signature the verify call of `P256Key` checks. No clock is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import (
    CertificateTemplate,
    DerTime,
    KeyUsage,
    X509Certificate,
    certificate_self_sign,
    der_parse_tlv,
    x509_parse_certificate,
)
from encoding import pem_encode

from hostkeeper_enrollment.profile import P256Key
from hostkeeper_enroll.testcerts import CertSpec, T0, TestCa, WEEK, repeated_scalar_key

from hostkeeper_enroll._certs import key_usage_digital_signature, oid_text, pem_certificates, raw_cert, window
from hostkeeper_enroll.date import unix_of


def _self_signed(key_usage: KeyUsage, not_after: Int64) raises -> List[UInt8]:
    """A certificate komira signs for the key of byte 3, valid from `T0` through `not_after`, with `key_usage`."""
    var key = repeated_scalar_key(UInt8(3))
    var template = CertificateTemplate(UInt64(5), Int64(T0), not_after, String("test subject"))
    template.key_usage = key_usage.copy()
    return certificate_self_sign(template, key)


def _pem(der: List[UInt8]) raises -> String:
    return pem_encode("CERTIFICATE", Span(der))


def _bundle_raises(text: String) -> Bool:
    try:
        _ = pem_certificates(text)
        return False
    except:
        return True


def _raw_raises(der: List[UInt8]) -> Bool:
    try:
        _ = raw_cert(Span(der))
        return False
    except:
        return True


def _time(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> DerTime:
    return DerTime(UInt16(year), UInt8(month), UInt8(day), UInt8(hour), UInt8(minute), UInt8(second))


# Proves a certificate the test CA writes is read by `raw_cert` into the layers komira's parser reads of it, that its
# signature verifies under the CA's key over the TBSCertificate the layers hold, and that its window is in unix seconds.
# Catches a layer cut at the wrong byte, a signature read with its unused-bits byte, and a window read in another unit.
def test_a_built_certificate_parses_with_komira_and_verifies_under_its_ca() raises:
    var ca = TestCa(UInt8(0x70))
    var spki = repeated_scalar_key(UInt8(1)).public_key_der()
    var der = ca.leaf_der(Span(spki), CertSpec.proper(String("web-1"), T0))
    var raw = raw_cert(Span(der))
    assert_true(raw.der == der)
    assert_true(raw.spki == spki)
    assert_true(raw.inner_alg == raw.outer_alg)
    var ca_raw = raw_cert(Span(ca.der))
    assert_true(raw.issuer == ca_raw.subject)
    assert_true(ca_raw.issuer == ca_raw.subject)
    var verifies = P256Key.from_spki(Span(ca.spki)).verify(Span(raw.tbs), Span(raw.signature))
    assert_true(verifies)
    var parsed = x509_parse_certificate(Span(der))
    assert_true(parsed.tbs_raw == raw.tbs)
    assert_true(parsed.signature_value == raw.signature)
    var times = window(parsed)
    assert_equal(times[0], T0)
    assert_equal(times[1], T0 + WEEK)


# Proves a certificate time is read as seconds since the epoch across a leap day, the 32-bit limit and the year 2050,
# where komira's certificates change from UTCTime to GeneralizedTime, and that a time before the epoch is 0. Catches a
# calendar that drops the leap day, a month read in the wrong place and a negative time wrapped around.
def test_a_der_time_is_unix_seconds() raises:
    assert_equal(unix_of(_time(1970, 1, 1, 0, 0, 0)), UInt64(0))
    assert_equal(unix_of(_time(1969, 12, 31, 23, 59, 59)), UInt64(0))
    assert_equal(unix_of(_time(2000, 2, 29, 12, 0, 0)), UInt64(951825600))
    assert_equal(unix_of(_time(2038, 1, 19, 3, 14, 7)), UInt64(2147483647))
    assert_equal(unix_of(_time(2050, 1, 1, 0, 0, 0)), UInt64(2524608000))
    assert_equal(unix_of(_time(2030, 6, 15, 8, 30, 5)), UInt64(1907742605))
    assert_equal(unix_of(_time(2100, 3, 1, 0, 0, 0)), UInt64(4107542400))
    var der = _self_signed(KeyUsage(True, False, False), Int64(2_600_000_000))
    var times = window(x509_parse_certificate(Span(der)))
    assert_equal(times[0], T0)
    assert_equal(times[1], UInt64(2_600_000_000))


# Proves an OID is written as its arcs joined by dots. Catches an arc dropped, a separator other than a dot, and an arc
# of more than one digit cut.
def test_an_oid_is_written_dotted() raises:
    var critical_extension: List[UInt32] = [1, 3, 6, 1, 4, 1, 55555, 1]
    assert_equal(oid_text(critical_extension), "1.3.6.1.4.1.55555.1")
    var client_auth: List[UInt32] = [1, 3, 6, 1, 5, 5, 7, 3, 2]
    assert_equal(oid_text(client_auth), "1.3.6.1.5.5.7.3.2")
    assert_equal(oid_text(List[UInt32]()), "")


# Proves a bundle is split into every certificate block, in order, with the text between the blocks skipped, and that no
# block, a block of another label, a block with no END line and a block that is not base64 are each refused. Catches a
# bundle read as its first block alone, a private key skipped on the way to a later certificate, and a truncated block
# taken as a certificate.
def test_pem_blocks_are_split_and_labels_checked() raises:
    var first = _self_signed(KeyUsage(True, False, False), Int64(T0 + WEEK))
    var second = _self_signed(KeyUsage(False, True, True), Int64(T0 + WEEK))
    var pem_first = _pem(first)
    var pem_second = _pem(second)
    var bundle = String("a note before\n") + pem_first + "text between\n  " + pem_second + "a note after"
    var parts = pem_certificates(bundle)
    assert_equal(len(parts), 2)
    assert_true(parts[0] == first)
    assert_true(parts[1] == second)
    assert_equal(len(pem_certificates(pem_first)), 1)
    var crlf = pem_first.replace("\n", "\r\n")
    assert_true(pem_certificates(crlf)[0] == first)

    assert_true(_bundle_raises(String("")))
    assert_true(_bundle_raises(String("not a bundle")))
    var key = repeated_scalar_key(UInt8(3)).pkcs8_der()
    var private_block = pem_encode("PRIVATE KEY", Span(key))
    assert_true(_bundle_raises(private_block))
    assert_true(_bundle_raises(pem_first + private_block))
    assert_true(_bundle_raises(private_block + pem_first))
    var cut = String(pem_first[byte=0 : pem_first.byte_length() - 30])
    assert_true(_bundle_raises(cut))
    assert_true(_bundle_raises(String("-----BEGIN CERTIFICATE-----\n!!!!\n-----END CERTIFICATE-----\n")))


# Proves a certificate's key usage is read as digital signature allowed, not allowed, or absent. Catches a bit read from
# the wrong end of the BIT STRING and an absent extension read as one that allows nothing.
def test_a_key_usage_bit_string_is_read() raises:
    var signs = x509_parse_certificate(Span(_self_signed(KeyUsage(True, False, False), Int64(T0 + WEEK))))
    var only_certs = x509_parse_certificate(Span(_self_signed(KeyUsage(False, True, True), Int64(T0 + WEEK))))
    var none = x509_parse_certificate(Span(_self_signed(KeyUsage(False, False, False), Int64(T0 + WEEK))))
    var got_signs = key_usage_digital_signature(signs)
    assert_true(Bool(got_signs))
    assert_true(got_signs.value())
    var got_certs = key_usage_digital_signature(only_certs)
    assert_true(Bool(got_certs))
    assert_false(got_certs.value())
    assert_false(Bool(key_usage_digital_signature(none)))


def _usage_index(cert: X509Certificate) -> Int:
    var wanted: List[UInt32] = [2, 5, 29, 15]
    for i in range(len(cert.extensions)):
        if cert.extensions[i].oid == wanted:
            return i
    return -1


# Proves a key usage extension that appears twice raises, as does one whose value is not one BIT STRING and one with
# bytes after it. Catches a repeated extension read as its first copy, which would skip the check of the second.
def test_a_repeated_or_undecodable_key_usage_raises() raises:
    var der = _self_signed(KeyUsage(True, False, False), Int64(T0 + WEEK))
    var cert = x509_parse_certificate(Span(der))
    var at = _usage_index(cert)
    assert_true(at >= 0)
    var twice = cert.copy()
    twice.extensions.append(cert.extensions[at].copy())
    var repeated = False
    try:
        _ = key_usage_digital_signature(twice)
    except:
        repeated = True
    assert_true(repeated)

    var null_value = cert.copy()
    null_value.extensions[at].value = [UInt8(0x05), UInt8(0x00)]
    var not_bits = False
    try:
        _ = key_usage_digital_signature(null_value)
    except:
        not_bits = True
    assert_true(not_bits)

    var trailing = cert.copy()
    trailing.extensions[at].value.append(UInt8(0))
    var followed = False
    try:
        _ = key_usage_digital_signature(trailing)
    except:
        followed = True
    assert_true(followed)

    var empty = cert.copy()
    empty.extensions[at].value = [UInt8(0x03), UInt8(0x01), UInt8(0x00)]
    var nothing = key_usage_digital_signature(empty)
    assert_true(Bool(nothing))
    assert_false(nothing.value())


# Proves bytes that are not a certificate's outer structure are refused by `raw_cert`: not DER, bytes after the
# certificate, a signature that is not a BIT STRING, a certificate that is not a SEQUENCE. Catches a half-read
# certificate taken for a whole one.
def test_bytes_that_are_not_a_certificate_are_refused() raises:
    var ca = TestCa(UInt8(0x70))
    var der = ca.der.copy()
    assert_false(_raw_raises(der))
    assert_true(_raw_raises(List[UInt8]()))
    assert_true(_raw_raises([UInt8(0x30), UInt8(0x05), UInt8(1)]))
    var trailing = der.copy()
    trailing.append(UInt8(0))
    assert_true(_raw_raises(trailing))
    var top = der_parse_tlv(Span(der), 0)
    var tbs = der_parse_tlv(Span(der), top.value_pos)
    var algorithm = der_parse_tlv(Span(der), tbs.end_pos)
    var not_bits = der.copy()
    not_bits[algorithm.end_pos] = UInt8(0x04)
    assert_true(_raw_raises(not_bits))
    var not_sequence = der.copy()
    not_sequence[0] = UInt8(0x31)
    assert_true(_raw_raises(not_sequence))
    var no_tbs = der.copy()
    no_tbs[top.value_pos] = UInt8(0x31)
    assert_true(_raw_raises(no_tbs))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
