# =============================================================================
# test_p256_sign.mojo -- the signatures and requests of a host's side of the enrollment contract, held to
# `hostkeeper_enrollment`'s own checks.
# =============================================================================
#
# The enroll tests sign every poll with `sign_p256_der` and build every request with `make_csr`; the code under test
# verifies them with `P256Key.verify()` and `check_request`. These tests hold the signing side to the verifying side, and
# the poll message to the literal bytes of the contract.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import P256PrivateKey

from hostkeeper_enrollment import P256Key, check_request

from hostkeeper_testkit.p256_sign import (
    integer,
    make_csr,
    pkcs8_scalar,
    poll_message,
    public_point,
    repeated_scalar_key,
    scalar_key,
    sequence,
    sign_p256_der,
    tlv,
)


comptime _NO_SCALAR = "stand-in: the PKCS#8 key holds no 32-byte scalar"


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var src = text.as_bytes()
    for i in range(len(src)):
        out.append(src[i])
    return out^


def _public(key: P256PrivateKey) raises -> P256Key:
    var spki = key.public_key_der()
    return P256Key.from_spki(Span(spki))


# Proves a signature made here over the poll bytes verifies under the public key of the key it was made with, through
# the same `P256Key.verify()` the coordinator side uses. Catches a signature that is not DER, an r or s written with the
# wrong sign byte, or a signature over other bytes than the message.
def test_a_poll_signature_verifies_under_the_requests_key() raises:
    var key = repeated_scalar_key(UInt8(0x41))
    var pkcs8 = key.pkcs8_der()
    var nonce: List[UInt8] = [9, 8, 7, 6]
    var message = poll_message("request-1", Span(nonce))
    var signature = sign_p256_der(Span(pkcs8), Span(message))
    assert_true(_public(key).verify(Span(message), Span(signature)))


# Proves a signature does not verify over another message or under another key. Catches a verifier stand-in that
# accepts anything.
def test_a_signature_over_another_message_does_not_verify() raises:
    var key = repeated_scalar_key(UInt8(0x41))
    var other = repeated_scalar_key(UInt8(0x42))
    var pkcs8 = key.pkcs8_der()
    var message = _bytes_of("one message")
    var signature = sign_p256_der(Span(pkcs8), Span(message))
    var changed = _bytes_of("another message")
    assert_false(_public(key).verify(Span(changed), Span(signature)))
    assert_false(_public(other).verify(Span(message), Span(signature)))


# Proves signatures of 48 different messages all verify, whatever the top bit of r and of s. Catches the zero byte of a
# DER integer left out when the top bit is set, or put in when it is not (each is an unreadable signature for about a
# half of all signatures).
def test_signatures_of_many_messages_verify_whatever_the_top_bit_of_r_and_s() raises:
    var key = repeated_scalar_key(UInt8(0x55))
    var pkcs8 = key.pkcs8_der()
    var public = _public(key)
    var long_form = 0
    for i in range(48):
        var message = _bytes_of("message " + String(i))
        var signature = sign_p256_der(Span(pkcs8), Span(message))
        assert_true(public.verify(Span(message), Span(signature)))
        if len(signature) > 70:
            long_form += 1
    # Some of the 48 signatures carry a padded integer (a length of 71 or more), so the padding branch was run.
    assert_true(long_form > 0)


# Proves the poll message is the contract's bytes: the words, a zero byte, the request id, a zero byte and the nonce.
# Catches a separator changed, a field order changed, or the words changed.
def test_the_poll_message_is_the_contract_bytes() raises:
    var nonce: List[UInt8] = [1, 2, 3]
    var message = poll_message("abc", Span(nonce))
    var expected = _bytes_of("hostkeeper-enroll-poll-v1")
    expected.append(UInt8(0))
    expected.extend(_bytes_of("abc"))
    expected.append(UInt8(0))
    expected.append(UInt8(1))
    expected.append(UInt8(2))
    expected.append(UInt8(3))
    assert_true(message == expected)


# Proves a request made here passes the coordinator's own check: a P-256 key, a valid self-signature, the subject
# `host:pending`, and the key the request was made for. Catches a request signed by another key or a subject other than
# the placeholder.
def test_a_csr_made_here_passes_check_request_with_the_pending_subject() raises:
    var key = repeated_scalar_key(UInt8(0x61))
    var pkcs8 = key.pkcs8_der()
    var csr = make_csr(Span(pkcs8))
    var verified = check_request(Span(csr))
    assert_true(verified.key() == _public(key))
    assert_equal(verified.subject_id().as_str(), "pending")


# Proves a key made from a scalar gives the scalar back, the public point of its SubjectPublicKeyInfo, and is the same
# key every time. Catches a scalar written into the key at the wrong place, or keys that differ between runs.
def test_a_key_made_from_a_scalar_gives_that_scalar_and_its_point() raises:
    var key = repeated_scalar_key(UInt8(0x70))
    var pkcs8 = key.pkcs8_der()
    var scalar = pkcs8_scalar(Span(pkcs8))
    assert_equal(len(scalar), 32)
    for i in range(32):
        assert_equal(Int(scalar[i]), 0x70)
    var spki = key.public_key_der()
    var point = public_point(Span(pkcs8))
    for i in range(64):
        assert_equal(Int(point[i]), Int(spki[len(spki) - 64 + i]))
    var again = repeated_scalar_key(UInt8(0x70))
    assert_true(again.public_key_der() == spki)
    var other = repeated_scalar_key(UInt8(0x71))
    assert_false(other.public_key_der() == spki)


# Proves a scalar that is not 32 bytes, and a PKCS#8 key whose scalar is not 32 bytes, are refused with the testkit's
# text. Catches a short scalar taken for a key.
def test_a_pkcs8_key_without_a_scalar_is_refused() raises:
    var short = List[UInt8]()
    for _ in range(31):
        short.append(UInt8(5))
    var refused = String()
    try:
        _ = scalar_key(Span(short))
    except e:
        refused = String(e)
    assert_equal(refused, _NO_SCALAR)

    var version: List[UInt8] = [2, 1, 0]
    var nothing = List[UInt8]()
    var algorithm = sequence(Span(nothing))
    var inner_version: List[UInt8] = [2, 1, 1]
    var inner = inner_version.copy()
    var four: List[UInt8] = [1, 2, 3, 4]
    inner.extend(tlv(UInt8(0x04), Span(four)))
    var wrapped_body = sequence(Span(inner))
    var body = version.copy()
    body.extend(algorithm.copy())
    body.extend(tlv(UInt8(0x04), Span(wrapped_body)))
    var pkcs8 = sequence(Span(body))
    refused = String()
    try:
        _ = pkcs8_scalar(Span(pkcs8))
    except e:
        refused = String(e)
    assert_equal(refused, _NO_SCALAR)


# Proves the writer gives the DER lengths of a short body (one octet), a body of 128 to 255 bytes (0x81 and one octet) and
# a longer one (0x82 and two octets), and minimal INTEGERs: leading zeros stripped, one zero kept in front of a high bit,
# and a single zero for no bytes at all. Catches a length written in the wrong form and a non-minimal INTEGER.
def test_the_writer_gives_the_der_lengths_and_minimal_integers() raises:
    var body = List[UInt8](length=127, fill=UInt8(7))
    var short = tlv(UInt8(0x04), Span(body))
    assert_equal(len(short), 129)
    assert_equal(Int(short[1]), 127)
    body.append(UInt8(7))
    var medium = tlv(UInt8(0x04), Span(body))
    assert_equal(len(medium), 131)
    assert_equal(Int(medium[1]), 0x81)
    assert_equal(Int(medium[2]), 128)
    var big = List[UInt8](length=300, fill=UInt8(7))
    var long = tlv(UInt8(0x04), Span(big))
    assert_equal(len(long), 304)
    assert_equal(Int(long[1]), 0x82)
    assert_equal(Int(long[2]), 1)
    assert_equal(Int(long[3]), 44)
    var none = List[UInt8]()
    var zero = integer(Span(none))
    assert_true(zero == [UInt8(2), UInt8(1), UInt8(0)])
    var padded: List[UInt8] = [0, 0, 5]
    assert_true(integer(Span(padded)) == [UInt8(2), UInt8(1), UInt8(5)])
    var high: List[UInt8] = [0x80]
    assert_true(integer(Span(high)) == [UInt8(2), UInt8(2), UInt8(0), UInt8(0x80)])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
