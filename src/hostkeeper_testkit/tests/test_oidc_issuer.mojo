# =============================================================================
# test_oidc_issuer.mojo -- the fake OIDC issuer's fixtures, held to what they claim.
# =============================================================================
#
# hostkeeper_oidc's tests sign every token with these keys and read every claim from these fixtures, so a wrong
# fixture makes a verifier test pass or fail for the wrong reason. These tests hold the keys to the values openssl
# printed for crates/hostkeeper-oidc/testdata (the modulus's first and last four bytes and its SHA-256), a minted
# token to an RS256 check made with komira's own verifier, and the claims to the fields testkit.rs gives. Nothing
# here imports hostkeeper_oidc.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower, hex_lower_array_32, rsa_pkcs1_sha256_verify, sha256
from encoding import base64_url_decode_nopad
from json import parse_json_value, JsonValue

from hostkeeper_testkit import (
    TestKey,
    AUDIENCE,
    ISSUER_HOST,
    NOW,
    STATIC_ISSUER,
    WORKFLOW,
    WORKFLOW_REF,
    config_text,
    good_claims,
    jwk,
    jwks_of,
    mint,
    mint_raw,
    mint_with,
    rs256_header,
    test_keys,
    token_parts,
    with_member,
    without_member,
)


def _json_of(part: String) raises -> JsonValue:
    """The JSON a base64url token part holds."""
    var bytes = base64_url_decode_nopad(part)
    return parse_json_value(String(unsafe_from_utf8=Span(bytes)))


def _signature_holds(n: List[UInt8], token: String) raises -> Bool:
    """Whether `token`'s signature is an RS256 signature of its first two parts under the modulus `n` and 65537."""
    var parts = token_parts(token)
    var signing_input = parts[0] + "." + parts[1]
    var signature = base64_url_decode_nopad(parts[2])
    return rsa_pkcs1_sha256_verify(Span(n), UInt64(65537), signing_input.as_bytes(), Span(signature))


# Proves the three keys are the three fixtures of the Rust crate's testdata: their names, the first and last four
# bytes of each modulus and its SHA-256 as openssl printed them, the exponent 65537. Catches a constant
# mistyped when copied, the keys listed in another order, or an n or e read from the wrong field of the DER.
def test_the_three_keys_are_the_rust_crates_fixtures() raises:
    var keys = test_keys()
    assert_equal(len(keys), 3)
    assert_equal(keys[0].kid, "k1")
    assert_equal(keys[1].kid, "k2")
    assert_equal(keys[2].kid, "k3")
    var heads: List[String] = ["cadd1e41", "aac98395", "c0de52b0"]
    var tails: List[String] = ["6cb7d1a3", "4a6b6d35", "c5ffe03f"]
    var digests: List[String] = [
        "8cf0820a66ea9303dd24a25c3acfafff6180180a7e5cebda342c7b222d7a0847",
        "8431b1d5e65c1bcd0f875ecdc0cf407d0fc55466e0cbfcb2d2ff126fad96c0fc",
        "c87582ecace525565596634c6e9a519c34d1fe7a339ed0f391b0591e6d57abae",
    ]
    for i in range(3):
        assert_equal(len(keys[i].n), 256)
        assert_equal(hex_lower(Span(keys[i].n)[0:4]), heads[i])
        assert_equal(hex_lower(Span(keys[i].n)[252:256]), tails[i])
        assert_equal(hex_lower_array_32(sha256(Span(keys[i].n))), digests[i])
        assert_equal(hex_lower(Span(keys[i].e)), "010001")


# Proves a JWK carries what a JWKS entry of GitHub's does (type, name, use, algorithm) and that its n and e decode
# to the key's modulus and exponent unpadded. Catches a padded or standard-alphabet n, a missing use or alg
# (the verifier skips such keys), and a kid that is not the key's.
def test_a_jwk_publishes_the_key() raises:
    var key = test_keys()[0].copy()
    var published = jwk(key)
    assert_equal(published.get("kty").as_string(), "RSA")
    assert_equal(published.get("kid").as_string(), "k1")
    assert_equal(published.get("use").as_string(), "sig")
    assert_equal(published.get("alg").as_string(), "RS256")
    assert_true(base64_url_decode_nopad(published.get("n").as_string()) == key.n)
    assert_equal(published.get("e").as_string(), "AQAB")
    assert_false(published.get("n").as_string().find("=").or_else(-1) >= 0)


# Proves a JWKS lists the keys it is given, in order, under "keys", and an empty list is an empty array. Catches
# a JWKS that drops, reorders or merges keys.
def test_a_jwks_lists_its_keys_in_order() raises:
    var keys = test_keys()
    var two = List[TestKey]()
    two.append(keys[2].copy())
    two.append(keys[0].copy())
    var doc = parse_json_value(jwks_of(two))
    var list = doc.get("keys")
    assert_equal(list.array_len(), 2)
    assert_equal(list.element_at(0).get("kid").as_string(), "k3")
    assert_equal(list.element_at(1).get("kid").as_string(), "k1")
    assert_equal(jwks_of(List[TestKey]()), '{"keys":[]}')


# Proves a minted token has three base64url parts, its header names RS256, the key's kid and the type JWT, its
# payload is the claims, and its signature is an RS256 signature that the key's own modulus verifies and another
# key's does not. Catches a token signed with the wrong key or hash, a padded part, or claims altered on the way.
def test_a_minted_token_verifies_under_the_key_it_names() raises:
    var keys = test_keys()
    var claims = good_claims(STATIC_ISSUER)
    var token = mint(keys[0], claims)
    var parts = token_parts(token)
    assert_equal(len(parts), 3)
    var header = _json_of(parts[0])
    assert_equal(header.get("alg").as_string(), "RS256")
    assert_equal(header.get("typ").as_string(), "JWT")
    assert_equal(header.get("kid").as_string(), "k1")
    assert_equal(_json_of(parts[1]).serialize(), claims.serialize())
    assert_true(_signature_holds(keys[0].n, token))
    assert_false(_signature_holds(keys[1].n, token))
    assert_false(token.find("=").or_else(-1) >= 0)


# Proves mint_with signs under the header it is given, whatever it says, and still with RS256: a header that claims
# HS256 and names another kid is carried as written. Catches a minter that rewrites the header, which would hide
# the algorithm-confusion cases of the verifier's tests.
def test_mint_with_signs_whatever_the_header_says() raises:
    var key = test_keys()[0].copy()
    var header = JsonValue.empty_object()
    header.set_member("alg", JsonValue.from_string("HS256"))
    header.set_member("kid", JsonValue.from_string("elsewhere"))
    var token = mint_with(key, header, good_claims(STATIC_ISSUER))
    var parts = token_parts(token)
    assert_equal(_json_of(parts[0]).serialize(), '{"alg":"HS256","kid":"elsewhere"}')
    assert_true(_signature_holds(key.n, token))


# Proves mint_raw signs nothing: the three parts are the header, the claims and the signature bytes as given.
# Catches a raw minter that signs, which the forged-signature and truncated-signature cases would not then be.
def test_mint_raw_carries_the_signature_bytes_as_given() raises:
    var header = rs256_header("k1")
    var signature: List[UInt8] = [1, 2, 3]
    var token = mint_raw(header, good_claims(STATIC_ISSUER), signature)
    var parts = token_parts(token)
    assert_equal(parts[2], "AQID")
    assert_equal(_json_of(parts[0]).serialize(), header.serialize())
    var empty = mint_raw(header, good_claims(STATIC_ISSUER), List[UInt8]())
    assert_equal(token_parts(empty)[2], "")
    assert_true(empty.endswith("."))


# Proves token_parts splits at every dot and keeps empty parts, as a compact JWS is read. Catches a splitter that
# drops an empty part (so "a..b" would read as two) or ignores a trailing dot.
def test_token_parts_keeps_empty_parts() raises:
    var parts = token_parts("a..b.")
    assert_equal(len(parts), 4)
    assert_equal(parts[0], "a")
    assert_equal(parts[1], "")
    assert_equal(parts[2], "b")
    assert_equal(parts[3], "")
    assert_equal(len(token_parts("")), 1)
    assert_equal(len(token_parts("abc")), 1)


# Proves the claims are those testkit.rs gives, every field, at NOW: they are what config_text(issuer) admits.
# Catches a claim changed from the Rust value, which every verifier test builds on.
def test_good_claims_is_what_ci_would_send() raises:
    var claims = good_claims("https://i.example", "jti-9")
    assert_equal(claims.num_members(), 16)
    assert_equal(claims.get("iss").as_string(), "https://i.example")
    assert_equal(claims.get("aud").as_string(), AUDIENCE)
    assert_equal(claims.get("aud").as_string(), "hostkeeper-test")
    assert_equal(claims.get("sub").as_string(), "repo:example-org/example-repo:environment:canary")
    assert_equal(claims.get("exp").as_uint64(), NOW + 300)
    assert_equal(claims.get("iat").as_uint64(), NOW)
    assert_equal(claims.get("nbf").as_uint64(), NOW)
    assert_equal(NOW, UInt64(1800000000))
    assert_equal(claims.get("jti").as_string(), "jti-9")
    assert_equal(claims.get("repository_id").as_string(), "4242")
    assert_equal(claims.get("repository").as_string(), "example-org/example-repo")
    assert_equal(claims.get("job_workflow_ref").as_string(), WORKFLOW)
    assert_equal(claims.get("workflow_ref").as_string(), WORKFLOW_REF)
    assert_equal(claims.get("ref").as_string(), "refs/heads/main")
    assert_equal(claims.get("environment").as_string(), "canary")
    assert_equal(claims.get("event_name").as_string(), "push")
    assert_equal(claims.get("runner_environment").as_string(), "github-hosted")
    assert_equal(claims.get("sha").as_string(), "0123456789abcdef0123456789abcdef01234567")
    assert_equal(good_claims("https://i.example").get("jti").as_string(), "jti-0")
    assert_equal(
        WORKFLOW, "example-org/example-repo/.github/workflows/ci-check.yml@refs/heads/main"
    )
    assert_equal(
        WORKFLOW_REF, "example-org/example-repo/.github/workflows/deploy.yml@refs/heads/main"
    )
    assert_equal(ISSUER_HOST, "issuer.test")
    assert_equal(STATIC_ISSUER, "https://token.example")


# Proves with_member replaces a member in its place (the order is kept, no duplicate) and appends one that is not
# there, and without_member drops a member and leaves an absent one alone. Catches an edit that duplicates a key
# (a duplicate claim is a different token) or reorders the others.
def test_with_member_and_without_member_edit_one_claim() raises:
    var claims = good_claims(STATIC_ISSUER)
    var changed = with_member(claims, "ref", JsonValue.from_string("refs/heads/topic"))
    assert_equal(changed.num_members(), 16)
    assert_equal(changed.get("ref").as_string(), "refs/heads/topic")
    assert_equal(changed.key_at(11), "ref")
    assert_equal(changed.get("sha").as_string(), claims.get("sha").as_string())
    var added = with_member(claims, "extra", JsonValue.from_i64(7))
    assert_equal(added.num_members(), 17)
    assert_equal(added.key_at(16), "extra")
    var dropped = without_member(claims, "ref")
    assert_equal(dropped.num_members(), 15)
    assert_false(dropped.has("ref"))
    assert_equal(without_member(claims, "absent").serialize(), claims.serialize())


# Proves config_text is an allow-list for the issuer it is given: its issuer, audience, repository id, workflow,
# ref and environment are the ones good_claims carries. Catches a config that does not admit the good token, which
# every refusal test would then be refusing for the wrong reason.
def test_config_text_names_the_issuer_and_what_good_claims_carries() raises:
    var text = config_text("https://i.example")
    assert_true(text.find('issuer = "https://i.example"\n').or_else(-1) >= 0)
    assert_true(text.find('audience = "hostkeeper-test"\n').or_else(-1) >= 0)
    assert_true(text.find('repository_id = "4242"\n').or_else(-1) >= 0)
    assert_true(text.find('repository = "example-org/example-repo"\n').or_else(-1) >= 0)
    assert_true(text.find('job_workflow_ref = ["' + String(WORKFLOW) + '"]\n').or_else(-1) >= 0)
    assert_true(text.find('refs = ["refs/heads/main"]\n').or_else(-1) >= 0)
    assert_true(text.find('environments = ["canary"]\n').or_else(-1) >= 0)
    assert_true(text.startswith("\n[remote_operator]\n"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
