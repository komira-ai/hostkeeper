# =============================================================================
# test_jwt.mojo -- the RS256 signature check and the JWK integer, below the verifier.
# =============================================================================
#
# crates/hostkeeper-oidc's `jwt` module is internal and has no test of its own in Rust: it is exercised through the
# verifier. These tests hold its two functions to what their Rust doc comments say, with the parameters of ring's
# RSA_PKCS1_2048_8192_SHA256 that the port holds to: a modulus under 2048 or over 8192 bits, an exponent over 33
# bits, under 3 or even is refused. A key refused for its size cannot be told from a bad signature by a test that
# signs with a key of its own, so the refusals are tested on the one key and signature the fixtures have, altered one
# parameter at a time: each answers false without a crash.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_oidc.jwt import jwk_integer, signature_holds
from hostkeeper_testkit import STATIC_ISSUER, TestKey, good_claims, mint, test_keys, token_parts
from encoding import base64_url_decode_nopad


struct _Signed(Copyable, Movable):
    """A signed token taken apart: the input that was signed and the signature."""

    var input: String
    var signature: List[UInt8]
    var key: TestKey

    def __init__(out self, var input: String, var signature: List[UInt8], var key: TestKey):
        self.input = input^
        self.signature = signature^
        self.key = key^


def _signed(index: Int) raises -> _Signed:
    """A token signed by the testkit's key `index`, as the input that was signed and its signature."""
    var key = test_keys()[index].copy()
    var parts = token_parts(mint(key, good_claims(STATIC_ISSUER)))
    return _Signed(parts[0] + "." + parts[1], base64_url_decode_nopad(parts[2]), key^)


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for value in values:
        out.append(UInt8(value))
    return out^


# Proves `signature_holds` is true for the key that signed and false for another key's modulus, the same
# modulus with another input, a truncated signature, an extended signature and an empty one. Catches the signature check
# inverted, or one that takes any signature of the right length.
def test_a_signature_holds_for_its_key_input_and_bytes_only() raises:
    var s = _signed(0)
    var other = test_keys()[1].copy()
    assert_true(signature_holds(s.key.n, s.key.e, s.input, s.signature))
    assert_false(signature_holds(other.n, s.key.e, s.input, s.signature))
    assert_false(signature_holds(s.key.n, s.key.e, s.input + "x", s.signature))
    assert_false(signature_holds(s.key.n, s.key.e, String(s.input[byte = 1 : s.input.byte_length()]), s.signature))
    var short = List[UInt8]()
    for i in range(len(s.signature) - 1):
        short.append(s.signature[i])
    assert_false(signature_holds(s.key.n, s.key.e, s.input, short))
    var long = s.signature.copy()
    long.append(0)
    assert_false(signature_holds(s.key.n, s.key.e, s.input, long))
    assert_false(signature_holds(s.key.n, s.key.e, s.input, List[UInt8]()))
    var flipped = s.signature.copy()
    flipped[10] = flipped[10] ^ 1
    assert_false(signature_holds(s.key.n, s.key.e, s.input, flipped))


# Proves a public key that RSA_PKCS1_2048_8192_SHA256 refuses is refused without a crash: an exponent that is even, 1,
# 2, over 33 bits, and a modulus that is empty, one byte short, or too short to be 2048 bits. Catches a key check that
# crashes on a malformed key, or that accepts a parameter ring refuses (which a signature of the key's own could not
# show, so the refusals are of the one key's n and e altered).
def test_a_public_key_the_verification_parameters_refuse_never_holds() raises:
    var s = _signed(0)
    assert_true(signature_holds(s.key.n, _bytes(1, 0, 1), s.input, s.signature))
    var refused: List[List[UInt8]] = [
        _bytes(1, 0, 0), _bytes(1), _bytes(2), _bytes(0), List[UInt8](), _bytes(1, 0, 0, 0, 0, 1), _bytes(3)
    ]
    for e in refused:
        assert_false(signature_holds(s.key.n, e, s.input, s.signature))
    var short_n = List[UInt8]()
    for i in range(1, len(s.key.n)):
        short_n.append(s.key.n[i])
    assert_false(signature_holds(short_n, s.key.e, s.input, s.signature))
    assert_false(signature_holds(List[UInt8](), s.key.e, s.input, s.signature))
    var one_byte = _bytes(0xC3)
    assert_false(signature_holds(one_byte, s.key.e, s.input, s.signature))


# Proves a JWK integer is unpadded base64url of at least one byte: the exponent 65537, one byte, and the refusals of
# the empty text, a character outside the alphabet, the standard alphabet's `+` and `/`, and padding. Catches a padded
# or standard-alphabet value accepted, or an empty integer taken as zero.
def test_a_jwk_integer_is_unpadded_base64url_of_something() raises:
    var e = jwk_integer("AQAB")
    assert_true(Bool(e))
    assert_equal(len(e.value()), 3)
    assert_equal(Int(e.value()[0]), 1)
    assert_equal(Int(e.value()[1]), 0)
    assert_equal(Int(e.value()[2]), 1)
    var one = jwk_integer("Ag")
    assert_true(Bool(one))
    assert_equal(len(one.value()), 1)
    assert_equal(Int(one.value()[0]), 2)
    assert_false(Bool(jwk_integer("")))
    assert_false(Bool(jwk_integer("!!")))
    assert_false(Bool(jwk_integer("AQ==")))
    assert_false(Bool(jwk_integer("a+b/")))
    assert_true(Bool(jwk_integer("a-b_")))
    assert_false(Bool(jwk_integer("A")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
