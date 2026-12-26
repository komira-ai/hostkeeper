# =============================================================================
# test_profile.mojo -- the profile a certificate request is held to, and the
# one key type the CA signs.
# =============================================================================
#
# The port of the request half of crates/hostkeeper-enrollment/tests/ca.rs:
# `a_key_that_is_not_p256_is_refused`, `a_csr_with_a_bad_self_signature_is_
# refused`, the request part of `a_p256_request_gets_a_seven_day_client_
# certificate` and of `requested_extensions_are_never_copied` (its issuing part
# is test_issue.mojo), and the exact text of every refusal. The requests that
# need another key type or a subject komira's request builder does not write
# were made by the Rust crate (tests/fixtures/ca, see its README); komira's
# `csr_build` makes the others. The signature check of `P256Key.verify` is held
# to a certificate the Rust CA signed.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower, sha256
from crypto.cert import P256PrivateKey, x509_parse_certificate, csr_build

from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.profile import (
    CsrDefect,
    MAX_CSR_BYTES,
    P256Key,
    ProfileError,
    check_request,
)

comptime FIXTURES = "fixtures/ca/"


def _read(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def _fixture(name: String) raises -> List[UInt8]:
    return _read(String(FIXTURES) + name)


def _refusal(csr: List[UInt8]) raises -> ProfileError:
    var caught = Optional[ProfileError]()
    try:
        _ = check_request(Span(csr))
    except e:
        caught = Optional[ProfileError](e)
    if not caught:
        raise Error("the request met the profile")
    return caught.take()


def _bad_csr(csr: List[UInt8], defect: Int, text: String) raises:
    var refused = _refusal(csr)
    assert_equal(refused.kind, ProfileError.BAD_CSR, text)
    assert_equal(refused.defect.kind, defect, text)
    assert_equal(refused.token(), "bad_csr", text)
    assert_equal(String(refused), text)


def _not_p256(csr: List[UInt8]) raises:
    var refused = _refusal(csr)
    assert_equal(refused.kind, ProfileError.KEY_NOT_P256)
    assert_equal(refused.token(), "key_not_p256")
    assert_equal(
        String(refused),
        "key_not_p256: the key is not an uncompressed ECDSA P-256 key",
    )


def _spki_refusal(spki: List[UInt8]) raises -> ProfileError:
    var caught = Optional[ProfileError]()
    try:
        _ = P256Key.from_spki(Span(spki))
    except e:
        caught = Optional[ProfileError](e)
    if not caught:
        raise Error("the key was read as P-256")
    return caught.take()


def _spki_of_point(point: List[UInt8]) -> List[UInt8]:
    """The DER SubjectPublicKeyInfo of an uncompressed P-256 `point` (0x04, x, y)."""
    var out: List[UInt8] = [
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D,
        0x02, 0x01, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01,
        0x07, 0x03, 0x42, 0x00,
    ]
    for i in range(len(point)):
        out.append(point[i])
    return out^


def _tail(bytes: List[UInt8], from_at: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(from_at, len(bytes)):
        out.append(bytes[i])
    return out^


# Proves a P-256 request of any subject `host:<id>` meets the profile whatever
# the id (the placeholder `pending`, or another host's), and reads as that id
# and key: the id is the subject's, the key hash the SHA-256 of the key's
# SubjectPublicKeyInfo. Catches a request read as another key, or the id taken
# from anywhere but the subject.
def test_a_p256_request_meets_the_profile() raises:
    var ids = List[String]()
    ids.append("pending")
    ids.append("someone-else")
    for i in range(len(ids)):
        var key = P256PrivateKey.generate()
        var csr = csr_build(key, String("host:") + ids[i])
        var verified = check_request(Span(csr))
        assert_equal(verified.subject_id().as_str(), ids[i])
        var spki = key.public_key_der()
        assert_true(verified.key().spki_der() == spki)
        var digest = sha256(Span(spki))
        assert_equal(verified.key().key_hash().to_hex(), hex_lower(Span(digest)))
        assert_true(verified.key().key_hash() == KeyHash.of_spki(Span(spki)))
    var pending = _fixture("csr-pending.der")
    var written_by_rust = check_request(Span(pending))
    assert_equal(written_by_rust.subject_id().as_str(), "pending")
    var other = _fixture("csr-someone-else.der")
    var someone = check_request(Span(other))
    assert_equal(someone.subject_id().as_str(), "someone-else")
    assert_true(someone.key() == written_by_rust.key())


# Proves a key's accessors: the point is the SubjectPublicKeyInfo from byte 26
# on (0x04 then x and y), and exactly the 91-byte uncompressed form is a key.
# Catches a point read from the wrong offset.
def test_a_p256_key_holds_its_spki_and_point() raises:
    var key = P256PrivateKey.generate()
    var spki = key.public_key_der()
    assert_equal(len(spki), 91)
    var read = P256Key.from_spki(Span(spki))
    assert_true(read.spki_der() == spki)
    var point = read.point()
    assert_equal(len(point), 65)
    assert_equal(point[0], UInt8(0x04))
    assert_true(point == _tail(spki, 26))
    assert_true(_spki_of_point(point) == spki)


# Proves a key of another type or curve is `key_not_p256` before its signature
# is looked at, with its token and text, and so is a compressed point and a key
# with a byte too many. Catches the CA signing a key of another type or curve:
# P-384, Ed25519 and RSA requests, a compressed P-256 point or a longer key.
def test_a_key_that_is_not_p256_is_refused() raises:
    _not_p256(_fixture("csr-p384.der"))
    _not_p256(_fixture("csr-ed25519.der"))
    _not_p256(_read("fixtures/rsa2048-csr.der"))
    var spki = P256PrivateKey.generate().public_key_der()
    var compressed = spki.copy()
    compressed[26] = 0x02
    var longer = spki.copy()
    longer.append(0)
    var shorter = spki.copy()
    _ = shorter.pop()
    var other_curve = spki.copy()
    other_curve[22] = 0x08
    var refused = List[List[UInt8]]()
    refused.append(compressed^)
    refused.append(longer^)
    refused.append(shorter^)
    refused.append(other_curve^)
    for i in range(len(refused)):
        var error = _spki_refusal(refused[i])
        assert_equal(error.kind, ProfileError.KEY_NOT_P256, String(i))
        assert_equal(error.token(), "key_not_p256", String(i))
    var read = P256Key.from_spki(Span(spki))
    assert_true(read.spki_der() == spki)


# Proves every way a request is `bad_csr`, each with its defect and text: too
# large, not DER, bytes after the request, a self-signature that does not
# verify, and a subject that is not one common name `host:<id>` with a valid
# id (two attributes, an organisation, no prefix, a bad id, an empty id), and
# that a request of exactly the largest size is read. Catches a request whose
# self-signature was altered being signed, and any other way a request is
# `bad_csr` being let through or told as another defect.
def test_a_csr_with_a_bad_self_signature_is_refused() raises:
    var good = _fixture("csr-pending.der")
    var tampered = good.copy()
    tampered[len(tampered) - 1] = tampered[len(tampered) - 1] ^ 0x01
    var trailing = good.copy()
    trailing.append(0)
    var too_large = List[UInt8]()
    for _ in range(MAX_CSR_BYTES + 1):
        too_large.append(0)
    var not_a_request = List[UInt8]()
    for b in String("not a request").as_bytes():
        not_a_request.append(b)
    var at_limit = List[UInt8]()
    for _ in range(MAX_CSR_BYTES):
        at_limit.append(0)

    var SIGNATURE = String("bad_csr: the request's self-signature does not verify")
    var SUBJECT = String("bad_csr: the subject is not one common name host:<id>")
    var NOT_DER = String("bad_csr: the request is not one DER PKCS#10 request")
    _bad_csr(tampered, CsrDefect.SIGNATURE, SIGNATURE)
    _bad_csr(
        too_large,
        CsrDefect.TOO_LARGE,
        "bad_csr: the request is larger than 4096 bytes",
    )
    _bad_csr(not_a_request, CsrDefect.NOT_DER, NOT_DER)
    _bad_csr(trailing, CsrDefect.NOT_DER, NOT_DER)
    _bad_csr(_fixture("csr-two-names.der"), CsrDefect.SUBJECT, SUBJECT)
    _bad_csr(_fixture("csr-organisation.der"), CsrDefect.SUBJECT, SUBJECT)
    _bad_csr(_fixture("csr-no-prefix.der"), CsrDefect.SUBJECT, SUBJECT)
    _bad_csr(_fixture("csr-bad-id.der"), CsrDefect.SUBJECT, SUBJECT)
    _bad_csr(_fixture("csr-empty-id.der"), CsrDefect.SUBJECT, SUBJECT)
    # A request of exactly the largest size is read (and then refused as not DER).
    _bad_csr(at_limit, CsrDefect.NOT_DER, NOT_DER)


# Proves a request asking for extensions (a subjectAltName, serverAuth, CA:TRUE,
# keyCertSign) meets the profile: extensions are allowed in a request and
# ignored, and the request really carries an extensionRequest attribute.
# Catches a profile that refuses a request for the extensions it asks for.
def test_a_request_may_ask_for_extensions() raises:
    var asking = _fixture("csr-asking.der")
    # The attribute type of an extensionRequest, 1.2.840.113549.1.9.14.
    var oid: List[UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x0E]
    var found = False
    for at in range(len(asking) - len(oid) + 1):
        var same = True
        for i in range(len(oid)):
            if asking[at + i] != oid[i]:
                same = False
                break
        if same:
            found = True
            break
    assert_true(found)
    var verified = check_request(Span(asking))
    assert_equal(verified.subject_id().as_str(), "pending")


# Proves a key checks an ASN.1 DER ECDSA P-256 / SHA-256 signature of a message
# and no other: the CA certificate's key accepts the signature on the host
# certificate the Rust CA signed over its TBS bytes, and refuses a changed
# message, a changed signature, a signature of no DER and an empty one. Catches
# a verify that accepts any signature, or one that reads r and s from the wrong
# place.
def test_a_key_verifies_an_asn1_ecdsa_signature() raises:
    var ca_der = _fixture("ca.cert")
    var host_der = _fixture("host-web-1.cert")
    var ca = x509_parse_certificate(Span(ca_der))
    var host = x509_parse_certificate(Span(host_der))
    var ca_spki = _spki_of_point(ca.subject_pubkey)
    var key = P256Key.from_spki(Span(ca_spki))
    assert_true(key.verify(Span(host.tbs_raw), Span(host.signature_value)))
    var message = host.tbs_raw.copy()
    message[len(message) - 1] = message[len(message) - 1] ^ 0x01
    assert_false(key.verify(Span(message), Span(host.signature_value)))
    var signature = host.signature_value.copy()
    signature[len(signature) - 1] = signature[len(signature) - 1] ^ 0x01
    assert_false(key.verify(Span(host.tbs_raw), Span(signature)))
    var raw = List[UInt8]()
    for _ in range(64):
        raw.append(1)
    assert_false(key.verify(Span(host.tbs_raw), Span(raw)))
    var empty = List[UInt8]()
    assert_false(key.verify(Span(host.tbs_raw), Span(empty)))
    var other_spki = P256PrivateKey.generate().public_key_der()
    var other = P256Key.from_spki(Span(other_spki))
    assert_false(other.verify(Span(host.tbs_raw), Span(host.signature_value)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
