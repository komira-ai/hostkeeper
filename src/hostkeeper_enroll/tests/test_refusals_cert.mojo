# =============================================================================
# test_refusals_cert.mojo -- each check an issued certificate must pass.
# =============================================================================
#
# The certificate half of crates/hostkeeper-enroll/tests/enroll/refusals.rs. The
# Rust tests drive the whole enroller and read the refusal out of the step's
# error; these hand the certificate to `check` and `verify` directly, so each test
# names the one check it breaks, and test_refusals_protocol.mojo holds the part
# that goes through the enroller (nothing stored, the key kept, the text of the
# step's error). The certificates are written by hand by the testcerts module of
# this package, each wrong in exactly one way; the CA is its test CA, the
# host's key is a key of one repeated byte, and the wall clock is a struct that
# reads what a test set.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from encoding import pem_encode

from hostkeeper_enroll.testcerts import (
    CertSpec,
    Extn,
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
    oid_subject_alt_name,
    san,
    tampered,
)

from hostkeeper_enroll._certs import oid_text
from hostkeeper_enroll.key import Entropy, EntropyError, HostKey
from hostkeeper_enroll.validity import Site, WallClock
from hostkeeper_enroll.verify import Refusal, Verified, certifies, check, sha256_hex, verify
from hostkeeper_enroll.wire import HostId, Issued


struct _Byte(Entropy):
    """Entropy of 32 copies of one byte."""

    var byte: UInt8

    def __init__(out self, byte: UInt8):
        self.byte = byte

    def fill(mut self, mut buf: List[UInt8]) raises EntropyError:
        for i in range(len(buf)):
            buf[i] = self.byte


struct _Wall(Copyable, Movable, WallClock):
    """A wall clock that reads what the test set."""

    var now: UInt64

    def __init__(out self, now: UInt64):
        self.now = now

    def now_unix_secs(self, site: Site) -> UInt64:
        return self.now


def _key(byte: UInt8) raises -> HostKey:
    var entropy = _Byte(byte)
    return HostKey.generate(entropy)


def _pem(der: List[UInt8]) raises -> String:
    return pem_encode("CERTIFICATE", Span(der))


struct _Fixture(Movable):
    """The CA, the host's key and the pin of one test."""

    var ca: TestCa
    var key: HostKey
    var pin: String

    def __init__(out self) raises:
        self.ca = TestCa(UInt8(0x70))
        self.key = _key(UInt8(1))
        self.pin = sha256_hex(Span(self.ca.der))

    def spec(self, subject: String, var extensions: List[Extn]) -> CertSpec:
        """A certificate for `subject` (an RFC 4514 name), valid from `T0` for a week."""
        return CertSpec(name_of(subject), extensions^, T0)

    def issued(self, cert_pem: String) -> Issued:
        """What the coordinator sends for web-1: `cert_pem` and the CA as the bundle."""
        return Issued(String("web-1"), cert_pem.copy(), self.ca.pem.copy())

    def leaf(self, spec: CertSpec) raises -> String:
        """The certificate of `spec` for the host's key, signed by the CA."""
        return self.ca.leaf(Span(self.key.spki_der()), spec)

    def proper(self) raises -> Issued:
        """What a well-behaved coordinator issues."""
        return self.issued(self.leaf(CertSpec.proper(String("web-1"), T0)))

    def with_extensions(self, var extensions: List[Extn]) raises -> Issued:
        """A certificate for `host:web-1` with `extensions`, valid from `T0` for a week."""
        return self.issued(self.leaf(self.spec(String("CN=host:web-1"), extensions^)))

    def refusal(self, issued: Issued) raises -> Refusal:
        """The refusal `check` gives for `issued`; an error when it accepts."""
        var caught = Optional[Refusal]()
        try:
            _ = check(issued, self.key, self.pin, Optional[HostId]())
        except e:
            caught = Optional[Refusal](e^)
        if not caught:
            raise Error("the certificate was accepted")
        return caught.take()

    def accepted(self, issued: Issued) raises -> Verified:
        """What `check` gives for `issued`; an error when it refuses."""
        try:
            return check(issued, self.key, self.pin, Optional[HostId]())
        except e:
            raise Error("the certificate was refused: " + String(e))


def _client() -> List[Extn]:
    var out = List[Extn]()
    out.append(eku_client())
    return out^


def _expect(refusal: Refusal, kind: Int, text: String) raises:
    assert_equal(refusal.kind, kind)
    assert_equal(String(refusal), text)


# Proves a certificate for a host the coordinator named no valid id for is refused, whatever else it holds. Catches a
# certificate taken for a host the coordinator did not name.
def test_a_certificate_without_a_host_id_is_refused() raises:
    var f = _Fixture()
    var proper = f.proper()
    var nameless = Issued(String(), proper.cert_pem.copy(), proper.ca_bundle_pem.copy())
    _expect(f.refusal(nameless), Refusal.NO_HOST_ID, "the coordinator named no valid host id")


# Proves a host id outside its grammar (empty, a space, a control character that would reach the log, a path separator,
# too long) is refused as no host id. Catches such an id accepted from the coordinator.
def test_a_host_id_outside_its_grammar_is_refused() raises:
    var f = _Fixture()
    var proper = f.proper()
    var long = String()
    for _ in range(65):
        long += "a"
    var ids = List[String]()
    ids.append("")
    ids.append("web 1")
    ids.append("web\n1")
    ids.append("web/1")
    ids.append(long)
    for i in range(len(ids)):
        var changed = Issued(ids[i], proper.cert_pem.copy(), proper.ca_bundle_pem.copy())
        assert_equal(f.refusal(changed).kind, Refusal.NO_HOST_ID)


# Proves text that is not a certificate, and a bundle that is not certificates, are each refused with their own reason.
# Catches such text being stored, or one reason reported for the other.
def test_a_certificate_or_bundle_that_is_not_pem_is_refused() raises:
    var f = _Fixture()
    var proper = f.proper()
    var not_a_certificate = Issued(String("web-1"), String("not a certificate"), proper.ca_bundle_pem.copy())
    _expect(f.refusal(not_a_certificate), Refusal.NOT_PEM, "the certificate is not one PEM certificate")
    var not_a_bundle = Issued(String("web-1"), proper.cert_pem.copy(), String("not a bundle"))
    _expect(f.refusal(not_a_bundle), Refusal.BUNDLE_NOT_PEM, "the CA bundle is not PEM certificates")
    var half = Issued(String("web-1"), String("-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"), proper.ca_bundle_pem.copy())
    assert_equal(f.refusal(half).kind, Refusal.NOT_PEM)


# Proves a bundle without the pinned CA is refused, and so is a certificate another CA signed although the bundle holds
# the pinned CA and the certificate names it as its issuer. Catches a bundle trusted without the pinned CA in it, and a
# certificate trusted because the bundle holds the pinned CA.
def test_a_certificate_not_signed_by_the_pinned_ca_is_refused() raises:
    var f = _Fixture()
    var proper = f.proper()
    var other = TestCa(UInt8(0x72))
    var elsewhere = Issued(String("web-1"), proper.cert_pem.copy(), other.pem.copy())
    _expect(
        f.refusal(elsewhere),
        Refusal.NO_PINNED_CA,
        "the CA bundle does not hold the CA whose SHA-256 is the pinned ca_sha256",
    )

    # Another key signs a certificate that names the pinned CA as its issuer.
    var spec = CertSpec.proper(String("web-1"), T0)
    spec.issuer = Optional[List[NameAttr]](name_of("CN=hostkeeper test CA 112"))
    var forged = Issued(String("web-1"), other.leaf(Span(f.key.spki_der()), spec), other.pem + f.ca.pem)
    _expect(f.refusal(forged), Refusal.NOT_SIGNED_BY_CA, "the certificate is not signed by the pinned CA")


# Proves a signature that is not an ECDSA signature (its SEQUENCE tag is a SET) is read as no good signature and
# refused. Catches the check failing open when the signature cannot be parsed.
def test_a_certificate_whose_signature_is_not_ecdsa_is_refused() raises:
    var f = _Fixture()
    var proper = f.proper()
    var der = f.ca.leaf_der(Span(f.key.spki_der()), CertSpec.proper(String("web-1"), T0))
    var broken = tampered(Span(der), TAMPER_SIGNATURE_AS_SET)
    assert_equal(f.refusal(f.issued(_pem(broken))).kind, Refusal.NOT_SIGNED_BY_CA)
    assert_equal(f.accepted(proper).host_id.as_str(), "web-1")


# Proves a certificate whose subject is not exactly `host:<id>` (another host, an extra attribute, no common name, no
# prefix) is refused with the subject it should have had. Catches a subject other than the one the coordinator named
# being accepted.
def test_a_certificate_for_another_subject_is_refused() raises:
    var f = _Fixture()
    var subjects = List[String]()
    subjects.append("CN=host:web-2")
    subjects.append("CN=host:web-1,O=extra")
    subjects.append("O=host:web-1")
    subjects.append("CN=web-1")
    for i in range(len(subjects)):
        var issued = f.issued(f.leaf(f.spec(subjects[i], _client())))
        _expect(f.refusal(issued), Refusal.SUBJECT, "the certificate's subject is not exactly host:web-1")
        assert_equal(f.refusal(issued).text, "host:web-1")


# Proves a certificate for another key than the host's is refused. Catches a certificate stored whose private key the
# host does not hold.
def test_a_certificate_for_another_key_is_refused() raises:
    var f = _Fixture()
    var other = _key(UInt8(2))
    var pem = f.ca.leaf(Span(other.spki_der()), CertSpec.proper(String("web-1"), T0))
    _expect(
        f.refusal(f.issued(pem)),
        Refusal.OTHER_KEY,
        "the certificate is for another key than the one this host holds",
    )


# Proves a certificate without client authentication (server authentication alone, or no extended key usage) is
# refused. Catches a certificate stored that the heartbeat could not use.
def test_a_certificate_without_client_authentication_is_refused() raises:
    var f = _Fixture()
    var server = List[Extn]()
    server.append(eku_server())
    _expect(
        f.refusal(f.with_extensions(server^)),
        Refusal.NO_CLIENT_AUTH,
        "the certificate does not allow client authentication",
    )
    assert_equal(f.refusal(f.with_extensions(List[Extn]())).kind, Refusal.NO_CLIENT_AUTH)


# Proves a certificate not yet valid, and one already expired, are refused by `verify` with the window they hold, and
# that both ends of the window are inside it. Catches such a certificate stored as current, and an end of the window
# read as outside it.
def test_a_certificate_not_valid_now_is_refused() raises:
    var f = _Fixture()
    var not_yet = CertSpec(name_of("CN=host:web-1"), _client(), T0, 1, Int64(WEEK))
    var early = f.issued(f.leaf(not_yet))
    var refused = Optional[Refusal]()
    try:
        _ = verify(early, f.key, f.pin, Optional[HostId](), _Wall(T0))
    except e:
        refused = Optional[Refusal](e^)
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, Refusal.NOT_VALID_NOW)
    assert_equal(refused.value().not_before, T0 + 1)
    assert_equal(refused.value().not_after, T0 + WEEK)

    var gone = CertSpec(name_of("CN=host:web-1"), _client(), T0, -Int64(WEEK), -1)
    var late = f.issued(f.leaf(gone))
    var expired = Optional[Refusal]()
    try:
        _ = verify(late, f.key, f.pin, Optional[HostId](), _Wall(T0))
    except e:
        expired = Optional[Refusal](e^)
    assert_true(Bool(expired))
    assert_equal(
        String(expired.value()),
        "the certificate is not valid now: it is valid from "
        + String(T0 - WEEK)
        + " through "
        + String(T0 - 1),
    )

    var proper = f.proper()
    var first = verify(proper, f.key, f.pin, Optional[HostId](), _Wall(T0))
    assert_equal(first.not_before, T0)
    var last = verify(proper, f.key, f.pin, Optional[HostId](), _Wall(T0 + WEEK))
    assert_equal(last.not_after, T0 + WEEK)
    var after = Optional[Refusal]()
    try:
        _ = verify(proper, f.key, f.pin, Optional[HostId](), _Wall(T0 + WEEK + 1))
    except e:
        after = Optional[Refusal](e^)
    assert_true(Bool(after))
    var before = Optional[Refusal]()
    try:
        _ = verify(proper, f.key, f.pin, Optional[HostId](), _Wall(T0 - 1))
    except e:
        before = Optional[Refusal](e^)
    assert_true(Bool(before))


# Proves a certificate for another host than the one held is refused with both ids when the enroller holds a host id,
# and accepted when it is the same. Catches a renewal or a return that hands the host another host's id.
def test_a_certificate_for_another_held_host_is_refused() raises:
    var f = _Fixture()
    var issued = f.proper()
    var held = HostId.new(String("web-9")).value()
    var refused = Optional[Refusal]()
    try:
        _ = check(issued, f.key, f.pin, Optional[HostId](held))
    except e:
        refused = Optional[Refusal](e^)
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, Refusal.OTHER_HOST)
    assert_equal(
        String(refused.value()),
        "the certificate is for host web-1, not for this host, web-9",
    )
    assert_true(refused.value() == Refusal.other_host(held, HostId.new(String("web-1")).value()))
    var same = check(issued, f.key, f.pin, HostId.new(String("web-1")))
    assert_equal(same.host_id.as_str(), "web-1")


# Proves a certificate whose issuer field names someone else is refused as such although the pinned CA's key signed it.
# Catches the issuer taken from the signature alone.
def test_a_certificate_naming_another_issuer_is_refused() raises:
    var f = _Fixture()
    var spec = CertSpec.proper(String("web-1"), T0)
    spec.issuer = Optional[List[NameAttr]](name_of("CN=someone else"))
    _expect(
        f.refusal(f.issued(f.leaf(spec))),
        Refusal.ISSUER,
        "the certificate's issuer is not the pinned CA",
    )


# Proves an outer signature algorithm that differs from the signed one is refused as an algorithm fault, although the
# signature still verifies. Catches the outer field being ignored: only it is changed, to ECDSA with SHA-384.
def test_a_certificate_whose_signature_algorithm_fields_differ_is_refused() raises:
    var f = _Fixture()
    var der = f.ca.leaf_der(Span(f.key.spki_der()), CertSpec.proper(String("web-1"), T0))
    var broken = tampered(Span(der), TAMPER_OUTER_ALGORITHM)
    _expect(
        f.refusal(f.issued(_pem(broken))),
        Refusal.ALGORITHM,
        "the certificate's signature algorithm is not ECDSA with SHA-256 in both its fields",
    )


# Proves a CA certificate, one whose key may not sign, and one with a critical extension the daemon does not check are
# each refused with their own reason. Catches such a certificate used as the host's client certificate.
def test_a_certificate_outside_the_client_profile_is_refused() raises:
    var f = _Fixture()
    var as_ca = List[Extn]()
    as_ca.append(basic_constraints(True))
    as_ca.append(eku_client())
    _expect(f.refusal(f.with_extensions(as_ca^)), Refusal.CA, "the certificate is a CA certificate")

    var cert_signing = List[Extn]()
    cert_signing.append(critical(key_usage(UInt8(0x04))))
    cert_signing.append(eku_client())
    _expect(
        f.refusal(f.with_extensions(cert_signing^)),
        Refusal.KEY_USAGE,
        "the certificate's key usage does not allow digital signatures",
    )

    var unknown_oid: List[UInt32] = [1, 3, 6, 1, 4, 1, 55555, 1]
    var unknown = List[Extn]()
    unknown.append(Extn(unknown_oid^, True, basic_constraints(False).value.copy()))
    unknown.append(eku_client())
    var refused = f.refusal(f.with_extensions(unknown^))
    assert_equal(refused.kind, Refusal.CRITICAL_EXTENSION)
    assert_equal(refused.text, "1.3.6.1.4.1.55555.1")
    assert_equal(
        String(refused),
        "the certificate marks the extension 1.3.6.1.4.1.55555.1 critical, which this daemon does not check",
    )


# Proves a client certificate that carries the extensions the checks read, each marked critical, is accepted. Catches the
# profile checks refusing a proper certificate.
def test_a_client_certificate_with_critical_known_extensions_is_accepted() raises:
    var f = _Fixture()
    var extensions = List[Extn]()
    extensions.append(critical(basic_constraints(False)))
    extensions.append(critical(key_usage(UInt8(0x80))))
    extensions.append(critical(eku_client()))
    var verified = f.accepted(f.with_extensions(extensions^))
    assert_equal(verified.host_id.as_str(), "web-1")
    assert_equal(verified.not_before, T0)
    assert_equal(verified.not_after, T0 + WEEK)


# Proves an extension that appears twice is refused as its own check refuses it (two basic constraints as a CA, two key
# usages as no signing, two extended key usages as no client authentication). Catches a repeated extension read as
# absent, which would skip its check.
def test_a_certificate_with_a_repeated_extension_is_refused() raises:
    var f = _Fixture()
    var constraints = List[Extn]()
    constraints.append(basic_constraints(False))
    constraints.append(basic_constraints(False))
    constraints.append(eku_client())
    assert_equal(f.refusal(f.with_extensions(constraints^)).kind, Refusal.CA)
    var usages = List[Extn]()
    usages.append(key_usage(UInt8(0x80)))
    usages.append(key_usage(UInt8(0x80)))
    usages.append(eku_client())
    assert_equal(f.refusal(f.with_extensions(usages^)).kind, Refusal.KEY_USAGE)
    var ekus = List[Extn]()
    ekus.append(eku_client())
    ekus.append(eku_client())
    assert_equal(f.refusal(f.with_extensions(ekus^)).kind, Refusal.NO_CLIENT_AUTH)


def _null_san() -> Extn:
    """A critical subject alternative name whose payload is a DER NULL, not GeneralNames."""
    return Extn(oid_subject_alt_name(), True, [UInt8(0x05), UInt8(0x00)])


# Proves a critical subject alternative name is refused although the daemon never reads it: one whose payload is not
# GeneralNames, and one repeated; and a proper one that is not critical is accepted. Catches a critical extension of an
# undecodable kind passing as one the daemon checked.
def test_a_critical_subject_alternative_name_is_refused() raises:
    var f = _Fixture()
    var once = List[Extn]()
    once.append(_null_san())
    once.append(eku_client())
    var refused = f.refusal(f.with_extensions(once^))
    assert_equal(refused.kind, Refusal.CRITICAL_EXTENSION)
    assert_equal(refused.text, oid_text(oid_subject_alt_name()))
    var twice = List[Extn]()
    twice.append(_null_san())
    twice.append(_null_san())
    twice.append(eku_client())
    assert_true(f.refusal(f.with_extensions(twice^)) == refused)

    var plain = List[Extn]()
    var names = List[String]()
    names.append(String("web-1"))
    plain.append(san(List[String](), names))
    plain.append(eku_client())
    assert_equal(f.accepted(f.with_extensions(plain^)).host_id.as_str(), "web-1")


# Proves a certificate is "as issued" only with the host id as its one DNS name and client authentication alone, and that
# a certificate that is not still passes `check`. Catches a certificate of the older profile being refused instead of
# renewed, and one of the current profile being called old.
def test_a_certificate_is_as_issued_only_with_the_host_dns_name_and_client_auth_alone() raises:
    var f = _Fixture()
    assert_true(f.accepted(f.proper()).as_issued)

    assert_false(f.accepted(f.with_extensions(_client())).as_issued)

    var other_name = List[Extn]()
    var names = List[String]()
    names.append(String("web-9"))
    other_name.append(san(List[String](), names))
    other_name.append(eku_client())
    assert_false(f.accepted(f.with_extensions(other_name^)).as_issued)

    var two_names = List[Extn]()
    var both = List[String]()
    both.append(String("web-1"))
    both.append(String("web-2"))
    two_names.append(san(List[String](), both))
    two_names.append(eku_client())
    assert_false(f.accepted(f.with_extensions(two_names^)).as_issued)

    var more_purposes = List[Extn]()
    more_purposes.append(host_san(String("web-1")))
    var usages = List[List[UInt32]]()
    usages.append(oid_client_auth())
    var server_auth: List[UInt32] = [1, 3, 6, 1, 5, 5, 7, 3, 1]
    usages.append(server_auth^)
    more_purposes.append(eku(usages))
    var wide = f.accepted(f.with_extensions(more_purposes^))
    assert_false(wide.as_issued)
    assert_equal(wide.host_id.as_str(), "web-1")


# Proves `certifies` names the host and the window of a certificate whose subject is `host:<id>` and whose key is the
# host's, even one `check` refuses for its usage, and none for another key, another subject or text that is not a
# certificate. Catches a stored certificate of the older profile not returned with its host's id, and one for another key
# returned.
def test_a_certificate_certifies_the_host_whose_key_it_names() raises:
    var f = _Fixture()
    var proper = f.proper()
    var found = certifies(proper.cert_pem, f.key)
    assert_true(Bool(found))
    assert_equal(found.value().host_id.as_str(), "web-1")
    assert_equal(found.value().not_before, T0)
    assert_equal(found.value().not_after, T0 + WEEK)

    var as_ca = List[Extn]()
    as_ca.append(basic_constraints(True))
    var by_usage = f.with_extensions(as_ca^)
    assert_equal(f.refusal(by_usage).kind, Refusal.CA)
    assert_true(Bool(certifies(by_usage.cert_pem, f.key)))

    var other = _key(UInt8(2))
    assert_false(Bool(certifies(proper.cert_pem, other)))
    assert_false(Bool(certifies(String("not a certificate"), f.key)))
    var elsewhere = f.leaf(f.spec(String("CN=web-1"), _client()))
    assert_false(Bool(certifies(elsewhere, f.key)))
    var extra = f.leaf(f.spec(String("CN=host:web-1,O=extra"), _client()))
    assert_false(Bool(certifies(extra, f.key)))
    var spaced = f.leaf(f.spec(String("CN=host:web 1"), _client()))
    assert_false(Bool(certifies(spaced, f.key)))


# Proves the lower-case hex SHA-256 of a byte string is the digest's hex. Catches a pin compared in another case or over
# other bytes.
def test_the_pin_is_the_lower_case_hex_sha256() raises:
    var abc: List[UInt8] = [0x61, 0x62, 0x63]
    assert_equal(
        sha256_hex(Span(abc)),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    )


# Proves every refusal writes its own text and the refusals compare by what they carry. Catches a text changed from the
# Rust crate's, and two refusals of one kind with different fields taken as the same.
def test_each_refusal_writes_its_text() raises:
    var a = HostId.new(String("web-1")).value()
    var b = HostId.new(String("web-2")).value()
    assert_equal(String(Refusal.not_pem()), "the certificate is not one PEM certificate")
    assert_equal(String(Refusal.bundle_not_pem()), "the CA bundle is not PEM certificates")
    assert_equal(String(Refusal.other_key()), "the certificate is for another key than the one this host holds")
    assert_equal(String(Refusal.key_usage()), "the certificate's key usage does not allow digital signatures")
    assert_equal(String(Refusal.subject(String("host:web-1"))), "the certificate's subject is not exactly host:web-1")
    assert_equal(
        String(Refusal.not_valid_now(5, 9)),
        "the certificate is not valid now: it is valid from 5 through 9",
    )
    assert_true(Refusal.other_host(a, b) == Refusal.other_host(a, b))
    assert_false(Refusal.other_host(a, b) == Refusal.other_host(b, a))
    assert_false(Refusal.subject(String("x")) == Refusal.subject(String("y")))
    assert_false(Refusal.not_valid_now(1, 2) == Refusal.not_valid_now(1, 3))
    assert_false(Refusal.not_pem() == Refusal.bundle_not_pem())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
