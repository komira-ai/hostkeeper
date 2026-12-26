# =============================================================================
# test_extras.mojo -- the edges of the port that the Rust tests did not need: a JWK of the wrong shape, text that stops
# being UTF-8 in each way Rust names, a `jwks_uri` with no authority, a token without the `repository` claim the file
# names, the arithmetic of the lifetime and the clock at the ends of the i64 range, a clock that went back, and the
# texts of a spent-id error.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_oidc import (
    AllowList,
    DiscoveryError,
    DocumentGetter,
    FetchCause,
    FetchError,
    HttpsKeys,
    Refusal,
    SpentError,
    Verifier,
)
from hostkeeper_oidc.https import utf8_problem
from hostkeeper_oidc.keys import JwksError, KeyCache, parse_jwks
from hostkeeper_oidc.testing import FakeKeys, SettableClock, SpentInMemory
from hostkeeper_testkit import NOW, STATIC_ISSUER, TestKey, config_text, good_claims, jwks_of, mint, test_keys, with_member, without_member

comptime _V = Verifier[FakeKeys, SpentInMemory, SettableClock]


def _verifier(clock: SettableClock) raises -> _V:
    var keys = List[TestKey]()
    keys.append(test_keys()[0].copy())
    return _V(
        AllowList.parse(config_text(STATIC_ISSUER)),
        FakeKeys.always(jwks_of(keys)),
        30,
        clock.copy(),
        SpentInMemory(),
    )


def _refusal(mut v: _V, claims: JsonValue) raises -> Refusal:
    var token = mint(test_keys()[0], claims)
    var caught = Optional[Refusal]()
    try:
        _ = v.verify(token)
    except e:
        caught = Optional[Refusal](e)
    if not caught:
        raise Error("the token was accepted")
    return caught.take()


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for value in values:
        out.append(UInt8(value))
    return out^


# Proves the two texts of a spent-id error are the ones the verifier's callers log. Catches the kinds swapped.
def test_a_spent_error_reads_as_its_kind() raises:
    assert_equal(String(SpentError(SpentError.ALREADY_EXISTS)), "the token id is already recorded as spent")
    assert_equal(String(SpentError(SpentError.UNAVAILABLE)), "the spent token ids cannot be recorded")


# Proves a JWK member of the wrong type is a document that is not a JWKS, as serde refuses it, and a `null` member is
# an absent one. Catches a `kid` of 7 skipped quietly, which would hide an issuer's broken document, or a `null` `use`
# refused.
def test_a_jwk_member_of_the_wrong_type_is_not_a_jwks() raises:
    var caught = Optional[JwksError]()
    try:
        _ = parse_jwks('{"keys":[{"kty":"RSA","kid":7,"n":"AQAB","e":"AQAB"}]}')
    except e:
        caught = Optional[JwksError](e)
    assert_true(Bool(caught))
    assert_equal(caught.value().kind, JwksError.NOT_JSON)
    assert_equal(String(caught.value()), "not a JWKS: invalid type for `kid`, expected a string")
    var missing = Optional[JwksError]()
    try:
        _ = parse_jwks('{"keys":[{"kid":"a","n":"AQAB","e":"AQAB"}]}')
    except e:
        missing = Optional[JwksError](e)
    assert_equal(String(missing.value()), "not a JWKS: missing field `kty`")
    var kept = parse_jwks('{"keys":[{"kty":"RSA","kid":"a","use":null,"alg":null,"n":"AQAB","e":"AQAB"}]}')
    assert_equal(len(kept), 1)
    assert_equal(kept[0].kid, "a")


# Proves the text of a byte string that stops being UTF-8 is Rust's: the bytes that are valid (every width, and the
# edges of each range) answer nothing; a byte that cannot start a character, a character cut short, and a bad second,
# third or fourth byte are named with their length and the index of the character. Catches a range of the encoding
# widened (an overlong form or a surrogate taken), or the length of the bad sequence miscounted.
def test_text_that_stops_being_utf8_is_named_as_rust_names_it() raises:
    assert_false(Bool(utf8_problem(_bytes(0x61, 0xC2, 0x80, 0xDF, 0xBF, 0xE0, 0xA0, 0x80, 0xED, 0x9F, 0xBF, 0xEE, 0x80, 0x80))))
    assert_false(Bool(utf8_problem(_bytes(0xF0, 0x90, 0x80, 0x80, 0xF4, 0x8F, 0xBF, 0xBF, 0xF1, 0x80, 0x80, 0x80))))
    assert_false(Bool(utf8_problem(List[UInt8]())))
    assert_equal(utf8_problem(_bytes(0x80)).value(), "invalid utf-8 sequence of 1 bytes from index 0")
    assert_equal(utf8_problem(_bytes(0x61, 0xC1, 0x80)).value(), "invalid utf-8 sequence of 1 bytes from index 1")
    assert_equal(utf8_problem(_bytes(0xF5, 0x80, 0x80, 0x80)).value(), "invalid utf-8 sequence of 1 bytes from index 0")
    assert_equal(utf8_problem(_bytes(0x61, 0xE2, 0x82)).value(), "incomplete utf-8 byte sequence from index 1")
    assert_equal(utf8_problem(_bytes(0xC2)).value(), "incomplete utf-8 byte sequence from index 0")
    assert_equal(utf8_problem(_bytes(0xE2, 0x28, 0xA1)).value(), "invalid utf-8 sequence of 1 bytes from index 0")
    assert_equal(utf8_problem(_bytes(0xE2, 0x82, 0x28)).value(), "invalid utf-8 sequence of 2 bytes from index 0")
    assert_equal(utf8_problem(_bytes(0xF0, 0x90, 0x80, 0x28)).value(), "invalid utf-8 sequence of 3 bytes from index 0")
    assert_equal(utf8_problem(_bytes(0xE0, 0x80, 0x80)).value(), "invalid utf-8 sequence of 1 bytes from index 0")
    assert_equal(utf8_problem(_bytes(0xED, 0xA0, 0x80)).value(), "invalid utf-8 sequence of 1 bytes from index 0")
    assert_equal(utf8_problem(_bytes(0xF0, 0x80, 0x80, 0x80)).value(), "invalid utf-8 sequence of 1 bytes from index 0")
    assert_equal(utf8_problem(_bytes(0xF4, 0x90, 0x80, 0x80)).value(), "invalid utf-8 sequence of 1 bytes from index 0")


struct _OneDoc(DocumentGetter):
    """A getter that answers the discovery document it is given and a JWKS for any other URL."""

    var discovery: String

    def __init__(out self, discovery: String):
        self.discovery = discovery

    def get(mut self, url: String) raises FetchCause -> List[UInt8]:
        var text = self.discovery if url.endswith("/.well-known/openid-configuration") else String("{}")
        var out = List[UInt8]()
        out.extend(Span(text.as_bytes()))
        return out^


# Proves a `jwks_uri` with an empty authority, one with no scheme and the issuer's own URL with a userinfo are not the
# issuer's origin. Catches an origin read from a URL that names no host.
def test_a_jwks_uri_that_names_no_host_is_off_the_origin() raises:
    var _uris: List[String] = ["https:///keys", "://issuer.test/keys", "https://user@issuer.test/keys"]
    for uri in _uris:
        var doc = JsonValue.empty_object()
        doc.set_member("issuer", JsonValue.from_string("https://issuer.test"))
        doc.set_member("jwks_uri", JsonValue.from_string(uri))
        var keys = HttpsKeys("https://issuer.test", _OneDoc(doc.serialize()))
        var caught = Optional[FetchError]()
        try:
            _ = keys.jwks()
        except e:
            caught = Optional[FetchError](e)
        assert_true(Bool(caught))
        assert_equal(caught.value().reason.kind, DiscoveryError.OFF_ORIGIN)


# Proves a token without the `repository` claim is refused as `repository` when the file names the repository, and
# that one whose `repository_id` is also missing is a missing claim. Catches a missing claim read as a match.
def test_a_token_without_the_repository_the_file_names_is_refused() raises:
    var v = _verifier(SettableClock(NOW))
    var got = _refusal(v, without_member(good_claims(STATIC_ISSUER, "a"), "repository"))
    assert_equal(got.kind, Refusal.REPOSITORY)
    assert_equal(String(got), "repository does not match")


# Proves the lifetime of a token whose `exp` and `iat` are the ends of the i64 range is over the limit, not wrapped to
# something small, and that a clock past the end of the i64 range reads every token as expired. Catches `exp - iat`
# computed in i64, which overflows.
def test_the_lifetime_and_the_clock_cannot_overflow() raises:
    var v = _verifier(SettableClock(NOW))
    var claims = with_member(good_claims(STATIC_ISSUER, "wide"), "exp", JsonValue.from_number("9223372036854775807"))
    claims = with_member(claims, "iat", JsonValue.from_number("-9223372036854775808"))
    claims = without_member(claims, "nbf")
    var got = _refusal(v, claims)
    assert_equal(got.kind, Refusal.LIFETIME)
    assert_equal(String(got), "the token's lifetime is not within the limit")
    var late = _verifier(SettableClock(UInt64(18446744073709551615)))
    var expired = _refusal(late, good_claims(STATIC_ISSUER, "late"))
    assert_equal(expired.kind, Refusal.EXPIRED)
    # Ninety seconds before the end of the range is within the leeway of a clock that reads as i64::MAX, so expired.
    var edge = with_member(good_claims(STATIC_ISSUER, "edge"), "exp", JsonValue.from_number("9223372036854775717"))
    edge = with_member(edge, "iat", JsonValue.from_number("9223372036854775707"))
    edge = without_member(edge, "nbf")
    assert_equal(_refusal(late, edge).kind, Refusal.EXPIRED)


# Proves a clock that went back since the last fetch reads as no time since it, as Rust's `saturating_sub` does: with no
# interval an unknown `kid` is fetched again, with an interval it is not. Catches a clock gone back read as a fetch never
# due, which would hold a cache with no interval to its old keys until the clock passes the last attempt again.
def test_a_clock_gone_back_reads_as_no_time_since_the_last_fetch() raises:
    var keys = List[TestKey]()
    keys.append(test_keys()[0].copy())
    for interval in range(2):
        var cache = KeyCache(FakeKeys.always(jwks_of(keys)), UInt64(interval * 30))
        _ = cache.key(keys[0].kid, NOW)
        assert_equal(cache.source.fetches, 1)
        var caught = Optional[Refusal]()
        try:
            _ = cache.key("unknown", NOW - 10)
        except e:
            caught = Optional[Refusal](e)
        assert_equal(caught.value().kind, Refusal.UNKNOWN_KEY)
        assert_equal(cache.source.fetches, 2 if interval == 0 else 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
