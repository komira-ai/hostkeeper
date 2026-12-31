# =============================================================================
# test_key.mojo -- the host's key: drawn from the entropy port, read from and
# written to PKCS#8, and used to sign and to ask.
# =============================================================================
#
# The tests of crates/hostkeeper-enroll/src/key.rs and of tests/enroll/host.rs
# that concern the key, and the tests of what komira lacks and `_der.mojo` writes
# (a signature as DER, the scalar of a PKCS#8 key, the SEC1 form of a scalar).
# The key a Rust store wrote (tests/fixtures/store, made for it alone) is read
# and used here: its PKCS#8 bytes are the encoding RustCrypto writes.
#
# Where the Mojo differs from the Rust: the text after the colon of an
# unreadable key is komira's, so the tests hold its prefix and not its end; the
# signature is held by verification and by determinism, not byte for byte
# against RustCrypto's (design: the two verify, and the coordinator keys requests
# by the public key).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower, sha256
from crypto.cert import csr_parse
from encoding import pem_decode

from hostkeeper_enrollment._der import certificate_spki, ecdsa_signature_rs
from hostkeeper_enrollment.profile import P256Key
from hostkeeper_steps._sys import join, mkdir_p, read_file, read_text

from hostkeeper_enroll._der import bytes_of, ecdsa_der, integer, length, pkcs8_scalar, scalar_is_valid, sec1_der, tlv
from hostkeeper_enroll.enroller_types import EnrollError
from hostkeeper_enroll.fakes import ScriptedEntropy, World, failure, pkcs8, write_private
from hostkeeper_enroll.key import EntropyError, HostKey, KEY_DRAWS, KeyError, OsEntropy

comptime _STORE = "fixtures/store/enrolled/"


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def _repeat(byte: UInt8, count: Int) -> List[UInt8]:
    return List[UInt8](length=count, fill=byte)


def _join(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    var out = a.copy()
    out.extend(Span(b))
    return out^


def _fact(facts: String, key: String) raises -> String:
    """The value of `key` in a `facts.txt`."""
    for line in facts.split("\n"):
        var text = String(line)
        if text.startswith(key + "="):
            return String(text[byte = key.byte_length() + 1 :])
    raise Error("no " + key + " in the facts")


def _generate_refused(mut entropy: ScriptedEntropy) raises -> KeyError:
    """The refusal of `HostKey.generate` over `entropy`; an error here when it gives a key."""
    try:
        _ = HostKey.generate(entropy)
    except e:
        return e.copy()
    raise Error("a key was made")


def _read_refused(der: List[UInt8]) raises -> KeyError:
    """The refusal of `HostKey.from_pkcs8` of `der`; an error here when it is read as a key."""
    try:
        _ = HostKey.from_pkcs8(Span(der))
    except e:
        return e.copy()
    raise Error("read as a key")


# Proves the error of a key that could not be encoded keeps its cause in its text. Catches the encode error dropping its
# cause.
def test_an_encode_error_keeps_its_cause() raises:
    assert_equal(String(KeyError.encode("too long")), "the key could not be encoded: too long")


# Proves a failure of the operating system's random bytes is reported with its cause, as the entropy error and, inside a key
# error, with the same text. Catches a failure of the operating system's random bytes being dropped or reworded.
def test_an_operating_system_failure_is_reported() raises:
    var failed = EntropyError("no source")
    assert_equal(String(failed), "the operating system gave no random bytes: no source")
    var inside = KeyError.from_entropy(failed)
    assert_true(inside.kind == KeyError.ENTROPY)
    assert_equal(String(inside), "the operating system gave no random bytes: no source")
    assert_true(inside == KeyError.from_entropy(EntropyError("no source")))
    assert_true(inside != KeyError.from_entropy(EntropyError("another")))


# Proves the operating system's entropy fills the 32 bytes of a draw and makes a key. Catches the adapter not reaching the
# operating system; its bytes are not asserted, since any value, all zeros included, is a valid draw.
def test_the_operating_system_answers() raises:
    var entropy = OsEntropy()
    var buf = _repeat(0, 32)
    entropy.fill(buf)
    assert_equal(len(buf), 32)
    var key = HostKey.generate(entropy)
    assert_equal(len(key.spki_der()), 91)


# Proves a draw that is not a P-256 scalar is drawn again, a scalar ends the drawing, and no more than KEY_DRAWS draws are
# made. Catches a draw that is not a scalar being used as a key, or drawing without end.
def test_a_key_is_drawn_again_until_it_is_a_scalar_and_no_more_than_key_draws_times() raises:
    # Zero and 0xff..ff are not scalars; 0x07..07 is.
    var entropy = ScriptedEntropy([UInt8(0x00), UInt8(0xFF), UInt8(0x07)])
    var key = HostKey.generate(entropy)
    assert_equal(entropy.calls(), 3)
    var other = ScriptedEntropy([UInt8(0x07)])
    assert_equal(hex_lower(Span(key.pkcs8_der())), hex_lower(Span(HostKey.generate(other).pkcs8_der())))

    var entropy_never = ScriptedEntropy(_repeat(0x00, KEY_DRAWS + 1))
    var refused = _generate_refused(entropy_never)
    assert_true(refused.kind == KeyError.NO_KEY)
    assert_equal(String(refused), "8 draws of random bytes gave no P-256 key")
    assert_equal(entropy_never.calls(), KEY_DRAWS)


# Proves entropy that fails makes no key and the failure is the key's cause, after one draw. Catches a failure of the
# entropy source being hidden behind a weak key.
def test_entropy_that_fails_makes_no_key() raises:
    var entropy = ScriptedEntropy(List[UInt8]())
    var refused = _generate_refused(entropy)
    assert_true(refused.kind == KeyError.ENTROPY)
    assert_equal(refused.entropy.message, "no more draws")
    assert_equal(String(refused), "the operating system gave no random bytes: no more draws")
    assert_equal(entropy.calls(), 1)


# Proves a pending key that cannot be parsed stops the step with the key's refusal, stays on disk byte for byte, and nothing
# is posted. Catches a pending key that is not a key being replaced by a new one, which would lose the approval of the first
# request.
def test_a_pending_key_that_is_not_a_key_is_kept_and_stops_the_step() raises:
    var world = World.new("bad-pending-key")
    var enroller = world.open()
    var key_path = join(join(world.pki(), "pending"), "key")
    mkdir_p(join(world.pki(), "pending"))
    var junk = _bytes_of("not a key")
    write_private(key_path, Span(junk))
    var refused = failure(enroller)
    assert_true(refused.kind == EnrollError.KEY)
    assert_true(
        String(refused).startswith("the host key: the key on disk is not a P-256 PKCS#8 key: "),
        msg=String(refused),
    )
    assert_true(read_file(key_path) == junk)
    assert_equal(len(world.coordinator.enrolls()), 0)


# Proves a key that is not PKCS#8 of a P-256 key is unreadable with the key's text, whether it is empty, cut short, or of
# another curve's size. Catches a bad key read as a key.
def test_bytes_that_are_not_a_pkcs8_key_are_unreadable() raises:
    var whole = pkcs8(0x07)
    var cut = whole.copy()
    while len(cut) > 100:
        _ = cut.pop()
    var cases = List[List[UInt8]]()
    cases.append(List[UInt8]())
    cases.append(_bytes_of("not a key"))
    cases.append(cut^)
    cases.append(_join(whole, bytes_of(0)))
    for i in range(len(cases)):
        var refused = _read_refused(cases[i])
        assert_true(refused.kind == KeyError.UNREADABLE, msg="case " + String(i))
        assert_true(
            String(refused).startswith("the key on disk is not a P-256 PKCS#8 key: "), msg=String(refused)
        )


# Proves a key written as PKCS#8 and read back is the same key, in the RustCrypto encoding of 138 bytes with the public key
# included. Catches a key that does not survive the pki directory, or one the Rust store could not read.
def test_a_key_reads_back_from_its_pkcs8_and_is_the_same_key() raises:
    var entropy = ScriptedEntropy([UInt8(0x21)])
    var key = HostKey.generate(entropy)
    var der = key.pkcs8_der()
    assert_equal(len(der), 138)
    var header = bytes_of(
        0x30, 0x81, 0x87, 0x02, 0x01, 0x00, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07,
    )
    for i in range(len(header)):
        assert_equal(der[i], header[i])
    var again = HostKey.from_pkcs8(Span(der))
    assert_true(again.spki_der() == key.spki_der())
    assert_true(again.request_id() == key.request_id())
    assert_equal(again.request_id().as_str(), hex_lower(Span(_sha256_of(key.spki_der()))))
    assert_equal(len(key.spki_der()), 91)


def _sha256_of(bytes: List[UInt8]) -> List[UInt8]:
    var digest = sha256(Span(bytes))
    var out = List[UInt8]()
    for i in range(32):
        out.append(digest[i])
    return out^


# Proves a signature is a DER ECDSA signature with minimal integers that verifies under the key's public key, and not under
# another message. Catches a signature the coordinator's check would refuse, a message not covered, or a padding that is
# not minimal.
def test_a_signature_is_der_with_minimal_integers_and_verifies() raises:
    var entropy = ScriptedEntropy([UInt8(0x07)])
    var key = HostKey.generate(entropy)
    var public = P256Key.from_spki(Span(key.spki_der()))
    var message = _bytes_of("the poll message")
    var signature = key.sign(Span(message))
    assert_true(public.verify(Span(message), Span(signature)))
    assert_false(public.verify(Span(_bytes_of("another message")), Span(signature)))
    assert_equal(signature[0], 0x30)
    assert_equal(Int(signature[1]) + 2, len(signature))
    assert_true(Bool(ecdsa_signature_rs(Span(signature))))
    var other_entropy = ScriptedEntropy([UInt8(0x08)])
    var other = P256Key.from_spki(Span(HostKey.generate(other_entropy).spki_der()))
    assert_false(other.verify(Span(message), Span(signature)))


# Proves the same key makes the same request bytes and the same signature every time, so a restarted daemon reposts the same
# request. Catches a random nonce in the request or the signature.
def test_the_same_key_makes_the_same_request_bytes() raises:
    var entropy = ScriptedEntropy([UInt8(0x33)])
    var key = HostKey.generate(entropy)
    assert_true(key.csr_der() == key.csr_der())
    var message = _bytes_of("m")
    assert_true(key.sign(Span(message)) == key.sign(Span(message)))
    var again = HostKey.from_pkcs8(Span(key.pkcs8_der()))
    assert_true(again.csr_der() == key.csr_der())
    var other_entropy = ScriptedEntropy([UInt8(0x34)])
    assert_true(HostKey.generate(other_entropy).csr_der() != key.csr_der())


# Proves a request is for the one common name host:pending, signed by the key it carries. Catches a request whose subject the
# CA's profile would refuse, or whose key is not the host's.
def test_request_subject_is_host_pending() raises:
    var entropy = ScriptedEntropy([UInt8(0x44)])
    var key = HostKey.generate(entropy)
    var request = csr_parse(Span(key.csr_der()))
    assert_equal(request.subject_attribute_count, 1)
    assert_equal(request.subject_common_name.value(), "host:pending")
    assert_true(request.public_key_der == key.spki_der())


# Proves the key a Rust store holds (the PKCS#8 bytes RustCrypto wrote) is read, is the key whose request id the fixture
# states, and signs. Catches a Rust store's key that the Mojo enroller could not use after the switch.
def test_a_pkcs8_key_of_the_rust_store_signs() raises:
    var facts = read_text(_STORE + "facts.txt")
    var der = read_file(_STORE + "gen-1/key")
    var key = HostKey.from_pkcs8(Span(der))
    assert_equal(key.request_id().as_str(), _fact(facts, "request_id"))
    assert_true(key.pkcs8_der() == der)
    var scalar = pkcs8_scalar(Span(der))
    assert_true(scalar == _repeat(0x01, 32))
    var message = _bytes_of("signed by a key of the Rust store")
    var signature = key.sign(Span(message))
    assert_true(P256Key.from_spki(Span(key.spki_der())).verify(Span(message), Span(signature)))
    # The CA certificate of the store, as the Rust CA wrote it, carries a P-256 key of the 91-byte form this key has.
    var ca_der = pem_decode(read_text(_STORE + "gen-1/ca.pem"), "CERTIFICATE")
    assert_equal(len(certificate_spki(Span(ca_der))), 91)


# Proves a signature's two integers are written minimal: leading zeros stripped, one zero put before a high bit, zero as one
# byte. Catches a signature with a negative integer or with padding, which a strict verifier refuses.
def test_an_ecdsa_der_pads_a_high_bit_integer_and_strips_zeros() raises:
    var low = _join(_repeat(0, 31), bytes_of(1))
    var high = _join(bytes_of(0x80), _repeat(0, 31))
    var got = ecdsa_der(Span(_join(low, high)))
    var wanted = bytes_of(0x30, 0x26, 0x02, 0x01, 0x01, 0x02, 0x21, 0x00, 0x80)
    wanted.extend(Span(_repeat(0, 31)))
    assert_true(got == wanted)

    var ones = _repeat(0xFF, 32)
    var below = _join(bytes_of(0x7F), _repeat(0xFF, 31))
    got = ecdsa_der(Span(_join(ones, below)))
    wanted = bytes_of(0x30, 0x45, 0x02, 0x21, 0x00)
    wanted.extend(Span(_repeat(0xFF, 32)))
    wanted.extend(bytes_of(0x02, 0x20, 0x7F))
    wanted.extend(Span(_repeat(0xFF, 31)))
    assert_true(got == wanted)

    got = ecdsa_der(Span(_repeat(0, 64)))
    assert_true(got == bytes_of(0x30, 0x06, 0x02, 0x01, 0x00, 0x02, 0x01, 0x00))

    var shortened = _join(_repeat(0, 28), bytes_of(0x12, 0x34, 0x56, 0x78))
    got = ecdsa_der(Span(_join(shortened, shortened)))
    assert_true(got == bytes_of(0x30, 0x0C, 0x02, 0x04, 0x12, 0x34, 0x56, 0x78, 0x02, 0x04, 0x12, 0x34, 0x56, 0x78))


# Proves 32 bytes are a scalar from 1 through the order minus 1 and nothing else, and a key is not made of the others.
# Catches zero, the order or a larger number being used as a key, and an off-by-one at the order.
def test_a_scalar_of_zero_or_the_order_is_not_a_key() raises:
    var order = bytes_of(
        0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xBC, 0xE6, 0xFA, 0xAD, 0xA7, 0x17, 0x9E, 0x84, 0xF3, 0xB9, 0xCA, 0xC2, 0xFC, 0x63, 0x25, 0x51,
    )
    var below = order.copy()
    below[31] = 0x50
    var above = order.copy()
    above[31] = 0x52
    assert_false(scalar_is_valid(Span(_repeat(0, 32))))
    assert_false(scalar_is_valid(Span(order)))
    assert_false(scalar_is_valid(Span(above)))
    assert_false(scalar_is_valid(Span(_repeat(0xFF, 32))))
    assert_true(scalar_is_valid(Span(below)))
    assert_true(scalar_is_valid(Span(_join(_repeat(0, 31), bytes_of(1)))))
    assert_true(scalar_is_valid(Span(_repeat(0x07, 32))))
    assert_false(scalar_is_valid(Span(_repeat(0x07, 31))))
    assert_false(scalar_is_valid(Span(_repeat(0x07, 33))))


# Proves the DER writer: a length is one byte below 128 and long form above, an integer is minimal, a TLV wraps its body.
# Catches a length that is not DER or an integer that is not minimal, which every signature the daemon makes stands on.
def test_der_lengths_integers_and_wrappers_are_minimal() raises:
    assert_true(length(0) == bytes_of(0x00))
    assert_true(length(127) == bytes_of(0x7F))
    assert_true(length(128) == bytes_of(0x81, 0x80))
    assert_true(length(255) == bytes_of(0x81, 0xFF))
    assert_true(length(256) == bytes_of(0x82, 0x01, 0x00))
    assert_true(length(65535) == bytes_of(0x82, 0xFF, 0xFF))
    assert_true(integer(Span(List[UInt8]())) == bytes_of(0x02, 0x01, 0x00))
    assert_true(integer(Span(bytes_of(0, 0, 5))) == bytes_of(0x02, 0x01, 0x05))
    assert_true(integer(Span(bytes_of(0x80))) == bytes_of(0x02, 0x02, 0x00, 0x80))
    assert_true(integer(Span(bytes_of(0, 0x80))) == bytes_of(0x02, 0x02, 0x00, 0x80))
    assert_true(tlv(0x04, Span(bytes_of(1, 2))) == bytes_of(0x04, 0x02, 0x01, 0x02))
    var long = tlv(0x04, Span(_repeat(9, 200)))
    assert_equal(len(long), 203)
    assert_true(long[1] == 0x81 and long[2] == 200)


# Proves the SEC1 form of a scalar is the 51 bytes naming prime256v1, which komira reads back as the PKCS#8 key of that
# scalar, and the scalar of a PKCS#8 key is read out of it; a key that is not shaped so is refused. Catches a scalar that
# does not become the key it was drawn as, and a PKCS#8 walk that reads the wrong octets.
def test_a_scalar_goes_into_sec1_and_comes_out_of_pkcs8() raises:
    var scalar = _repeat(0x09, 32)
    var sec1 = sec1_der(Span(scalar))
    assert_equal(len(sec1), 51)
    assert_equal(sec1[0], 0x30)
    assert_equal(sec1[1], 0x31)
    assert_equal(sec1[5], 0x04)
    assert_equal(sec1[6], 0x20)
    for i in range(32):
        assert_equal(sec1[7 + i], scalar[i])
    assert_equal(sec1[39], 0xA0)
    var entropy = ScriptedEntropy([UInt8(0x09)])
    var der = HostKey.generate(entropy).pkcs8_der()
    assert_true(pkcs8_scalar(Span(der)) == scalar)
    var refused = String()
    try:
        _ = pkcs8_scalar(Span(_bytes_of("not der")))
    except e:
        refused = String(e)
    # "not der" reads as a tag byte 0x6E and a length byte 0x6F (111), more than the five bytes left.
    assert_equal(refused, "der_parse_tlv: value length exceeds buffer remainder")
    var cut = der.copy()
    while len(cut) > 20:
        _ = cut.pop()
    var cut_refused = String()
    try:
        _ = pkcs8_scalar(Span(cut))
    except e:
        cut_refused = String(e)
    # The cut key's outer SEQUENCE says 135 bytes and 17 are left.
    assert_equal(cut_refused, "der_parse_tlv: value length exceeds buffer remainder")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
