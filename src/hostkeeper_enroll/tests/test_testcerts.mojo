# =============================================================================
# test_testcerts.mojo -- the certificates written by hand, and the DER they are written from, held to komira's reader
# and to the checks of `hostkeeper_enrollment`.
# =============================================================================
#
# The enroll tests hand the enroller certificates that are wrong in one way each. A writer that is itself wrong would
# make those tests pass or fail for the wrong reason, so these tests read every certificate back with komira's parser,
# verify its signature under the CA's key, and check the bytes of the small elements against known encodings.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import (
    DerTime,
    der_parse_tlv,
    x509_basic_constraints,
    x509_extended_key_usage,
    x509_find_extension,
    x509_oid_kp_client_auth,
    x509_oid_kp_server_auth,
    x509_parse_certificate,
    x509_subject_alt_names,
)
from encoding import pem_decode

from hostkeeper_enrollment import P256Key

from hostkeeper_enroll._der import integer, tlv
from hostkeeper_enroll._der_write import (
    boolean,
    TAG_GENERALIZED_TIME,
    TAG_UTC_TIME,
    integer_of,
    oid,
    time_element,
)
from hostkeeper_enroll.testcerts import (
    CertSpec,
    Extn,
    HOST_ROLE_URI,
    NameAttr,
    T0,
    TAMPER_OUTER_ALGORITHM,
    TAMPER_SIGNATURE_AS_SET,
    TestCa,
    WEEK,
    basic_constraints,
    critical,
    eku,
    eku_client,
    eku_server,
    host_san,
    key_usage,
    name_of,
    oid_client_auth,
    oid_common_name,
    oid_organisation,
    oid_subject_alt_name,
    repeated_scalar_key,
    san,
    tampered,
)


def _unix(t: DerTime) -> UInt64:
    """The unix seconds of a certificate's time (days from civil, Howard Hinnant)."""
    var y = Int(t.year)
    var m = Int(t.month)
    var d = Int(t.day)
    if m <= 2:
        y -= 1
    var era = y // 400
    var yoe = y - era * 400
    var doy = (153 * ((m + 9) % 12) + 2) // 5 + d - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    var days = era * 146097 + doe - 719468
    return UInt64(days * 86400 + Int(t.hour) * 3600 + Int(t.minute) * 60 + Int(t.second))


def _spki(byte: UInt8) raises -> List[UInt8]:
    var key = repeated_scalar_key(byte)
    return key.public_key_der()


def _leaf_der(ca: TestCa, spec: CertSpec) raises -> List[UInt8]:
    var spki = _spki(UInt8(1))
    return ca.leaf_der(Span(spki), spec)


def _signed_by(ca: TestCa, der: List[UInt8]) raises -> Bool:
    var cert = x509_parse_certificate(Span(der))
    return P256Key.from_spki(Span(ca.spki)).verify(Span(cert.tbs_raw), Span(cert.signature_value))


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


def _text(bytes: Span[UInt8, _], start: Int) -> String:
    var out = String()
    for i in range(start, len(bytes)):
        out += chr(Int(bytes[i]))
    return out^


def _count(haystack: Span[UInt8, _], needle: Span[UInt8, _]) -> Int:
    var found = 0
    for i in range(len(haystack) - len(needle) + 1):
        var same = True
        for j in range(len(needle)):
            if haystack[i + j] != needle[j]:
                same = False
                break
        if same:
            found += 1
    return found


# Proves the test CA is a self-signed CA certificate named after its key byte, valid a week before the start of the
# tests until 400 weeks after, whose signature verifies under its own key. Catches a CA that is not a CA, one named
# for another byte, one with another window, or a signature that does not verify.
def test_a_test_ca_is_a_self_signed_ca_named_after_its_byte() raises:
    var ca = TestCa(UInt8(0x70))
    var cert = x509_parse_certificate(Span(ca.der))
    assert_equal(len(cert.subject), 1)
    assert_equal(cert.subject[0].value, "hostkeeper test CA 112")
    assert_equal(cert.issuer[0].value, "hostkeeper test CA 112")
    var constraints = x509_basic_constraints(cert)
    assert_true(Bool(constraints))
    assert_true(constraints.value().ca)
    assert_equal(Int(_unix(cert.not_before)), Int(T0 - WEEK))
    assert_equal(Int(_unix(cert.not_after)), Int(T0 + 400 * WEEK))
    assert_true(_signed_by(ca, ca.der))
    assert_true(ca.pem.startswith("-----BEGIN CERTIFICATE-----"))
    assert_true(pem_decode(ca.pem, "CERTIFICATE") == ca.der)


# Proves one byte is always the same CA and two bytes are two CAs, and `TestCa.new()` is the constructor. Catches a CA
# that differs between runs (a pin made in one run would not hold in the next), or two bytes that give one key.
def test_one_byte_is_one_ca_and_two_bytes_are_two() raises:
    var first = TestCa(UInt8(0x70))
    var again = TestCa.new(UInt8(0x70))
    var other = TestCa(UInt8(0x71))
    assert_true(first.der == again.der)
    assert_false(first.der == other.der)
    assert_false(first.spki == other.spki)


# Proves a proper leaf is what the coordinator's profile says: subject `host:<id>`, issued by the CA, a week from now,
# the host-role URI and the host id as its names, client authentication alone, signed by the CA. Catches a leaf that is
# wrong in the one way each refusal test breaks it, before that test does.
def test_a_proper_leaf_is_what_the_coordinator_issues() raises:
    var ca = TestCa(UInt8(0x70))
    var spki = _spki(UInt8(1))
    var pem = ca.proper(Span(spki), "web-1", T0)
    var der = pem_decode(pem, "CERTIFICATE")
    var cert = x509_parse_certificate(Span(der))
    assert_equal(len(cert.subject), 1)
    assert_equal(cert.subject[0].value, "host:web-1")
    assert_equal(cert.issuer[0].value, "hostkeeper test CA 112")
    assert_equal(Int(_unix(cert.not_before)), Int(T0))
    assert_equal(Int(_unix(cert.not_after)), Int(T0 + WEEK))
    assert_equal(len(cert.serial_number), 1)
    assert_equal(Int(cert.serial_number[0]), 7)
    var alt = x509_subject_alt_names(cert)
    assert_true(Bool(alt))
    assert_equal(len(alt.value().uris), 1)
    assert_equal(alt.value().uris[0], HOST_ROLE_URI)
    assert_equal(len(alt.value().dns_names), 1)
    assert_equal(alt.value().dns_names[0], "web-1")
    var usage = x509_extended_key_usage(cert)
    assert_true(usage.value().has(x509_oid_kp_client_auth()))
    assert_false(usage.value().has(x509_oid_kp_server_auth()))
    assert_equal(len(usage.value().purposes), 1)
    assert_true(_signed_by(ca, der))


# Proves a leaf can name an issuer other than its signer (the signature still verifies under the signer's key), and
# a subject of several attributes, in the order the DER holds them. Catches a writer that cannot say the lie a test
# needs said.
def test_a_leaf_can_name_another_issuer_and_several_subject_attributes() raises:
    var ca = TestCa(UInt8(0x70))
    var extensions = List[Extn]()
    extensions.append(eku_client())
    var spec = CertSpec(name_of("CN=host:web-1,O=extra"), extensions^, T0)
    spec.issuer = Optional[List[NameAttr]](name_of("CN=someone else"))
    var der = _leaf_der(ca, spec)
    var cert = x509_parse_certificate(Span(der))
    assert_equal(cert.issuer[0].value, "someone else")
    assert_equal(len(cert.subject), 2)
    assert_equal(cert.subject[0].value, "extra")
    assert_true(cert.subject[0].oid == oid_organisation())
    assert_equal(cert.subject[1].value, "host:web-1")
    assert_true(cert.subject[1].oid == oid_common_name())
    assert_true(_signed_by(ca, der))


# Proves the window is counted from `now` by the two deltas, before and after it, and that a certificate with no
# extensions writes none. Catches a window written in the wrong direction, or an empty extensions field.
def test_the_window_is_counted_from_now_by_the_deltas() raises:
    var ca = TestCa(UInt8(0x70))
    var spec = CertSpec(name_of("CN=host:web-1"), List[Extn](), T0, 1, Int64(WEEK))
    var der = _leaf_der(ca, spec)
    var cert = x509_parse_certificate(Span(der))
    assert_equal(Int(_unix(cert.not_before)), Int(T0 + 1))
    var past = CertSpec(name_of("CN=host:web-1"), List[Extn](), T0, -Int64(WEEK), -1)
    var older_der = _leaf_der(ca, past)
    var older = x509_parse_certificate(Span(older_der))
    assert_equal(Int(_unix(older.not_before)), Int(T0 - WEEK))
    assert_equal(Int(_unix(older.not_after)), Int(T0 - 1))
    assert_equal(len(older.extensions), 0)


# Proves a time before 2050 is written as a UTCTime and a time from 2050 as a GeneralizedTime. Catches the wrong form
# of either (a parser reads a year of two digits as 19xx or 20xx by its own rule).
def test_a_time_is_utc_before_2050_and_generalized_from_2050() raises:
    var early = time_element(1_900_000_000)
    assert_equal(Int(early[0]), Int(TAG_UTC_TIME))
    assert_equal(_text(Span(early), 2), "300317174640Z")
    var late = time_element(2_524_608_000)
    assert_equal(Int(late[0]), Int(TAG_GENERALIZED_TIME))
    assert_equal(_text(Span(late), 2), "20500101000000Z")
    var ca = TestCa(UInt8(0x70))
    var spec = CertSpec(name_of("CN=host:web-1"), List[Extn](), 2_524_608_000)
    var der = _leaf_der(ca, spec)
    var cert = x509_parse_certificate(Span(der))
    assert_equal(Int(cert.not_before.year), 2050)


# Proves the small DER elements are the encodings DER wants: the short and long forms of a length, an integer with its
# zero byte only when the top bit is set and no leading zeros, an object identifier. Catches a length written in the
# wrong form, or an integer a parser reads as negative.
def test_the_der_elements_are_the_encodings_der_wants() raises:
    var body = List[UInt8]()
    for _ in range(200):
        body.append(UInt8(1))
    var long = tlv(UInt8(0x04), Span(body))
    assert_true(long[0] == UInt8(0x04) and long[1] == UInt8(0x81) and long[2] == UInt8(200))
    assert_equal(len(long), 203)
    for _ in range(100):
        body.append(UInt8(1))
    var longer = tlv(UInt8(0x04), Span(body))
    assert_true(longer[1] == UInt8(0x82) and longer[2] == UInt8(1) and longer[3] == UInt8(44))
    var high: List[UInt8] = [0x80]
    assert_true(integer(Span(high)) == _bytes(2, 2, 0, 0x80))
    var padded: List[UInt8] = [0, 0, 1]
    assert_true(integer(Span(padded)) == _bytes(2, 1, 1))
    var empty = List[UInt8]()
    assert_true(integer(Span(empty)) == _bytes(2, 1, 0))
    assert_true(integer_of(300) == _bytes(2, 2, 1, 44))
    var sha256_arcs: List[UInt32] = [1, 2, 840, 10045, 4, 3, 2]
    assert_true(oid(sha256_arcs) == _bytes(6, 8, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 4, 3, 2))


# Proves the extension builders write the encodings of their values: the key usage with its unused bits counted, basic
# constraints with and without CA, extended key usage, and critical marking. Catches a bit string whose unused bits are
# wrong, or a default value written out.
def test_the_extension_builders_write_their_values() raises:
    assert_true(key_usage(0x80).value == _bytes(3, 2, 7, 0x80))
    assert_true(key_usage(0x80, 0x80).value == _bytes(3, 3, 7, 0x80, 0x80))
    assert_true(key_usage(0x04).value == _bytes(3, 2, 2, 0x04))
    assert_true(basic_constraints(False).value == _bytes(0x30, 0))
    assert_true(basic_constraints(True).value == _bytes(0x30, 3, 1, 1, 0xFF))
    assert_true(eku_client().value == _bytes(0x30, 10, 6, 8, 0x2B, 6, 1, 5, 5, 7, 3, 2))
    assert_true(eku_server().value == _bytes(0x30, 10, 6, 8, 0x2B, 6, 1, 5, 5, 7, 3, 1))
    var both = List[List[UInt32]]()
    both.append(oid_client_auth())
    both.append(oid_client_auth())
    assert_equal(len(eku(both).value), 22)
    var plain = eku_client()
    assert_false(plain.critical)
    assert_true(critical(plain^).critical)
    var names = host_san("web-1")
    assert_true(names.oid == oid_subject_alt_name())
    var uris = List[String]()
    var dns = List[String]()
    dns.append("a")
    assert_true(san(uris, dns).value == _bytes(0x30, 3, 0x82, 1, 0x61))


# Proves a certificate carries extensions exactly as given: in order, critical or not, an unknown payload as it is and
# an extension written twice twice. Catches a writer that tidies what a refusal test needs left untidy.
def test_extensions_are_written_in_order_as_given_even_twice() raises:
    var ca = TestCa(UInt8(0x70))
    var extensions = List[Extn]()
    var odd_oid: List[UInt32] = [1, 3, 6, 1, 4, 1, 55555, 1]
    extensions.append(Extn(oid_subject_alt_name(), True, _bytes(5, 0)))
    extensions.append(Extn(odd_oid.copy(), True, _bytes(0x30, 0)))
    extensions.append(eku_client())
    extensions.append(eku_client())
    var spec = CertSpec(name_of("CN=host:web-1"), extensions^, T0)
    var der = _leaf_der(ca, spec)
    var cert = x509_parse_certificate(Span(der))
    assert_equal(len(cert.extensions), 4)
    assert_true(cert.extensions[0].oid == oid_subject_alt_name())
    assert_true(cert.extensions[0].critical)
    assert_true(cert.extensions[0].value == _bytes(5, 0))
    assert_true(cert.extensions[1].oid == odd_oid)
    assert_false(cert.extensions[2].critical)
    var eku_value = eku_client().value.copy()
    var eku_der = tlv(UInt8(0x04), Span(eku_value))
    assert_equal(_count(Span(der), Span(eku_der)), 2)
    assert_true(x509_find_extension(cert, oid_subject_alt_name()) == 0)


# Proves the two breakages of a signed certificate change one byte each: the signature's tag becomes a SET, or the last
# arc of the outer algorithm becomes SHA-384's. Catches a breakage that touches more than the field it names, which
# would fail a check the test did not mean to reach.
def test_a_tampered_certificate_differs_in_one_byte() raises:
    var ca = TestCa(UInt8(0x70))
    var der = _leaf_der(ca, CertSpec.proper("web-1", T0))
    var as_set = tampered(Span(der), TAMPER_SIGNATURE_AS_SET)
    var other = tampered(Span(der), TAMPER_OUTER_ALGORITHM)
    var same = tampered(Span(der), 0)
    assert_true(same == der)
    assert_equal(len(as_set), len(der))
    assert_equal(len(other), len(der))
    var set_changes = 0
    var algorithm_changes = 0
    for i in range(len(der)):
        if as_set[i] != der[i]:
            set_changes += 1
            assert_equal(Int(as_set[i]), 0x31)
            assert_equal(Int(der[i]), 0x30)
        if other[i] != der[i]:
            algorithm_changes += 1
            assert_equal(Int(other[i]), 0x03)
            assert_equal(Int(der[i]), 0x02)
    assert_equal(set_changes, 1)
    assert_equal(algorithm_changes, 1)


# Proves an outer signature algorithm can be given, and then the certificate holds it where the outer algorithm goes
# and the signed one stays ecdsa-with-SHA256. Catches an override that changes the signed algorithm too.
def test_the_outer_signature_algorithm_can_be_given() raises:
    var ca = TestCa(UInt8(0x70))
    var spec = CertSpec.proper("web-1", T0)
    var arcs: List[UInt32] = [1, 2, 840, 10045, 4, 3, 3]
    var arc_bytes = oid(arcs)
    var algorithm = tlv(UInt8(0x30), Span(arc_bytes))
    spec.sig_alg_outer = Optional[List[UInt8]](algorithm.copy())
    var der = _leaf_der(ca, spec)
    var top = der_parse_tlv(Span(der), 0)
    var tbs = der_parse_tlv(Span(der), top.value_pos)
    var outer = der_parse_tlv(Span(der), tbs.end_pos)
    var found = List[UInt8]()
    for i in range(tbs.end_pos, outer.end_pos):
        found.append(der[i])
    assert_true(found == algorithm)
    var inner = der_parse_tlv(Span(der), tbs.value_pos)
    var serial = der_parse_tlv(Span(der), inner.end_pos)
    var signed = der_parse_tlv(Span(der), serial.end_pos)
    var inner_found = List[UInt8]()
    for i in range(serial.end_pos, signed.end_pos):
        inner_found.append(der[i])
    assert_false(inner_found == algorithm)


# Proves an RFC 4514 name is read last attribute first into the order the DER holds. Catches a name written in the
# order of the text.
def test_a_name_is_read_into_the_order_the_der_holds() raises:
    var name = name_of("CN=host:web-1,O=extra,OU=unit")
    assert_equal(len(name), 3)
    assert_equal(name[0].value, "unit")
    assert_equal(name[1].value, "extra")
    assert_equal(name[2].value, "host:web-1")


# Proves a DER BOOLEAN is written as tag 1, length 1 and the byte 0xFF for true and 0x00 for false. Catches a false written as a
# true, or a boolean with another length.
def test_a_boolean_is_written_as_ff_for_true_and_00_for_false() raises:
    var yes = boolean(True)
    assert_equal(len(yes), 3)
    assert_equal(yes[0], UInt8(0x01))
    assert_equal(yes[1], UInt8(0x01))
    assert_equal(yes[2], UInt8(0xFF))
    var no = boolean(False)
    assert_equal(len(no), 3)
    assert_equal(no[0], UInt8(0x01))
    assert_equal(no[1], UInt8(0x01))
    assert_equal(no[2], UInt8(0x00))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
