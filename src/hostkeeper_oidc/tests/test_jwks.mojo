# =============================================================================
# test_jwks.mojo -- the usable keys of a JWKS document.
# =============================================================================
#
# The port of `only_rs256_signing_keys_of_a_jwks_are_kept` of crates/hostkeeper-oidc/src/tests_edges.rs, with the cases
# the rest of the key rules need: a key that is not an RSA signature key for RS256, or has no `kid`, is skipped; a
# document with none is an error, not an empty key set; a repeated `kid` keeps the later key; the keys come back in
# `kid` order (the Rust map's order).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from json import JsonValue

from hostkeeper_oidc.keys import JwksError, RsaKey, parse_jwks
from hostkeeper_testkit import jwk, test_keys


comptime _NONE = "<absent>"
"""The value of a member that a JWK leaves out."""


def _key(kty: String, kid: String, usage: String, alg: String, n: String, e: String) raises -> JsonValue:
    """A JWK of the members given; one that is `_NONE` is left out."""
    var out = JsonValue.empty_object()
    out.set_member("kty", JsonValue.from_string(kty))
    if kid != _NONE:
        out.set_member("kid", JsonValue.from_string(kid))
    if usage != _NONE:
        out.set_member("use", JsonValue.from_string(usage))
    if alg != _NONE:
        out.set_member("alg", JsonValue.from_string(alg))
    if n != _NONE:
        out.set_member("n", JsonValue.from_string(n))
    if e != _NONE:
        out.set_member("e", JsonValue.from_string(e))
    return out^


def _doc(keys: List[JsonValue]) raises -> String:
    var list = JsonValue.empty_array()
    for i in range(len(keys)):
        list.push(keys[i].copy())
    var out = JsonValue.empty_object()
    out.set_member("keys", list^)
    return out.serialize()


def _skipped() raises -> List[JsonValue]:
    """The keys of a JWKS that are not usable, each for its own reason."""
    var out = List[JsonValue]()
    out.append(_key("EC", "ec", _NONE, _NONE, _NONE, _NONE))
    out.append(_key("RSA", "enc", "enc", _NONE, "AQAB", "AQAB"))
    out.append(_key("RSA", "rs384", _NONE, "RS384", "AQAB", "AQAB"))
    out.append(_key("RSA", _NONE, _NONE, _NONE, "AQAB", "AQAB"))
    out.append(_key("RSA", "no-n", _NONE, _NONE, _NONE, "AQAB"))
    out.append(_key("RSA", "no-e", _NONE, _NONE, "AQAB", _NONE))
    out.append(_key("RSA", "bad-n", _NONE, _NONE, "!!", "AQAB"))
    out.append(_key("RSA", "padded-n", _NONE, _NONE, "AQ==", "AQAB"))
    out.append(_key("RSA", "empty-n", _NONE, _NONE, "", "AQAB"))
    out.append(_key("rsa", "lower", _NONE, _NONE, "AQAB", "AQAB"))
    return out^


def _refusal(text: String) raises -> JwksError:
    var caught = Optional[JwksError]()
    try:
        _ = parse_jwks(text)
    except e:
        caught = Optional[JwksError](e)
    if not caught:
        raise Error(String("the document was taken: ") + text)
    return caught.take()


def _kept(text: String) raises -> List[RsaKey]:
    try:
        return parse_jwks(text)
    except e:
        raise Error(String("refused: ") + String(e))


def _kids(keys: List[RsaKey]) -> String:
    var out = String()
    for i in range(len(keys)):
        if i > 0:
            out += ","
        out += keys[i].kid
    return out^


# Proves a JWKS with no RS256 signing key in it is an error, not an empty key set that verifies nothing quietly; keys
# of another kind, use, algorithm or with no name or number are skipped, and the usable one beside them is kept with
# its modulus and exponent. Catches an EC key, an `enc` key, an RS384 key, a key with no `kid` or a broken `n` taken as
# a signing key.
def test_only_rs256_signing_keys_of_a_jwks_are_kept() raises:
    var all = _skipped()
    all.append(jwk(test_keys()[0]))
    var kept = _kept(_doc(all))
    assert_equal(_kids(kept), "k1")
    assert_true(kept[0].n == test_keys()[0].n)
    assert_equal(len(kept[0].e), 3)
    var none = _refusal(_doc(_skipped()))
    assert_equal(none.kind, JwksError.NO_SIGNING_KEY)
    assert_equal(String(none), "the JWKS holds no RS256 signing key")
    assert_equal(_refusal('{"keys":[]}').kind, JwksError.NO_SIGNING_KEY)


# Proves a text that is not a JWKS is refused as `not a JWKS`: not JSON, JSON that is not an object, an object with no
# `keys`, `keys` that is not an array, a key that is not an object. Catches a document of the wrong shape read as an
# empty set (which is the other error) or as a crash.
def test_a_document_that_is_not_a_jwks_is_refused() raises:
    var _texts: List[String] = ["not json", "[]", "{}", '{"keys": 3}', '{"keys": [3]}', ""]
    for text in _texts:
        var why = _refusal(text)
        assert_equal(why.kind, JwksError.NOT_JSON)
        assert_true(String(why).startswith("not a JWKS: "))


# Proves a key with no `use` and no `alg` is usable, and one that says `sig` and `RS256` is too: both members are
# optional. Catches `use` or `alg` required, which would drop the keys of an issuer that leaves them out.
def test_a_key_may_leave_out_its_use_and_its_algorithm() raises:
    var keys = List[JsonValue]()
    keys.append(_key("RSA", "bare", _NONE, _NONE, "AQAB", "AQAB"))
    keys.append(_key("RSA", "full", "sig", "RS256", "AQAB", "AQAB"))
    assert_equal(_kids(_kept(_doc(keys))), "bare,full")


# Proves a repeated `kid` keeps the later key, and the keys come back in `kid` order whatever the order of the
# document. Catches the first key kept, which would verify with a key the issuer replaced.
def test_a_repeated_kid_keeps_the_later_key_and_the_keys_are_in_kid_order() raises:
    var keys = List[JsonValue]()
    keys.append(_key("RSA", "b", _NONE, _NONE, "AQAB", "AQAB"))
    keys.append(_key("RSA", "a", _NONE, _NONE, "AQAB", "AQAB"))
    keys.append(_key("RSA", "b", _NONE, _NONE, "Ag", "Aw"))
    var kept = _kept(_doc(keys))
    assert_equal(_kids(kept), "a,b")
    assert_equal(len(kept[1].n), 1)
    assert_equal(Int(kept[1].n[0]), 2)
    assert_equal(Int(kept[1].e[0]), 3)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
