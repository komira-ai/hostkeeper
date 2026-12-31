# =============================================================================
# test_verify_claims.mojo -- the verifier's rules, claim by claim, against one issuer's keys.
# =============================================================================
#
# The port of the claim tests of crates/hostkeeper-oidc/src/tests.rs: a good token passes, and each refusal is the
# result of one change to it. A refusal is asserted by its kind, its name() and its whole text, so a defect that
# lets the token fail some other check does not hide. The keys come from FakeKeys (a scripted key source) where the
# Rust tests ran a fake TLS issuer; the fetch and the discovery rules are in test_https_keys.mojo, the key cache in
# test_verify_keys.mojo. The Rust tests of a held key not kept waiting by a slow fetch have no counterpart here:
# the verifier is synchronous and its caller serializes calls (see test_verify_keys.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false

from crypto import hmac_sha256
from encoding import base64_url_encode_nopad
from json import JsonValue

from hostkeeper_oidc import (
    AllowList,
    LEEWAY_SECS,
    MAX_REMEMBERED_JTIS,
    Refusal,
    SpentEntry,
    Verified,
    Verifier,
)
from hostkeeper_oidc.jwt import MAX_TOKEN_BYTES
from hostkeeper_oidc.testing import FakeKeys, SettableClock, SpentInMemory
from hostkeeper_testkit import (
    NOW,
    TestKey,
    WORKFLOW,
    WORKFLOW_REF,
    config_text,
    good_claims,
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

comptime _V = Verifier[FakeKeys, SpentInMemory, SettableClock]
comptime _ISSUER = "https://issuer.test"


def _only(index: Int) raises -> List[TestKey]:
    """A key list of the one key `index`."""
    var out = List[TestKey]()
    out.append(test_keys()[index].copy())
    return out^


def _verifier() raises -> _V:
    """A verifier for the issuer `_ISSUER` that publishes `k1`, with a 30 s refetch interval, a clock at NOW and nothing spent."""
    return _V(
        AllowList.parse(config_text(_ISSUER)),
        FakeKeys.always(jwks_of(_only(0))),
        30,
        SettableClock(NOW),
        SpentInMemory(),
    )


def _token(claims: JsonValue) raises -> String:
    """`claims` signed by `k1`."""
    return mint(_k(0), claims)


def _claims() raises -> JsonValue:
    return good_claims(_ISSUER)


def _refusal(mut v: _V, token: String) raises -> Refusal:
    """The refusal `token` meets; raises when it is accepted."""
    var caught = Optional[Refusal]()
    try:
        _ = v.verify(token)
    except e:
        caught = Optional[Refusal](e)
    if not caught:
        raise Error(String("the token was accepted: ") + token)
    return caught.take()


def _accepted(mut v: _V, token: String) raises -> Verified:
    """What `token` says of its run; raises with the refusal's text when it is refused."""
    try:
        return v.verify(token)
    except e:
        raise Error(String("refused: ") + String(e))

def _opt(value: Optional[String]) -> String:
    """`value` as `none` for absent, else the text."""
    if not value:
        return String("none")
    return value.value()


def _check_who(
    who: Verified,
    jti: String,
    git_ref: String = "refs/heads/main",
    environment: String = "canary",
    repository_id: String = "4242",
    workflow: String = WORKFLOW,
) raises:
    """`who` is the run `good_claims` says (with `jti`, and the ref, environment, repository id and workflow given), admitted
    by entry 0 of `config_text`, which sets neither services nor host groups."""
    assert_equal(who.jti, jti)
    assert_equal(who.job_workflow_ref, workflow)
    assert_equal(_opt(who.git_ref), git_ref)
    assert_equal(_opt(who.sha), "0123456789abcdef0123456789abcdef01234567")
    assert_equal(_opt(who.repository), "example-org/example-repo")
    assert_equal(who.repository_id, repository_id)
    assert_equal(_opt(who.workflow_ref), WORKFLOW_REF)
    assert_equal(_opt(who.environment), environment)
    assert_equal(who.entry, 0)
    assert_false(Bool(who.services))
    assert_false(Bool(who.host_groups))


def _check(r: Refusal, kind: Int, name: String, text: String) raises:
    """`r` is of `kind`, is named `name` and reads `text`."""
    assert_equal(r.kind, kind)
    assert_equal(r.name(), name)
    assert_equal(String(r), text)


def _refused(claims: JsonValue) raises -> Refusal:
    """The refusal of a fresh verifier to `claims` signed by `k1`."""
    var v = _verifier()
    return _refusal(v, _token(claims))


def _strings(*items: String) raises -> JsonValue:
    """A JSON array of the strings `items`."""
    var out = JsonValue.empty_array()
    for item in items:
        out.push(JsonValue.from_string(String(item)))
    return out^


def _k(index: Int) raises -> TestKey:
    """The key `index` of the testkit's three."""
    return test_keys()[index].copy()


def _int(n: Int64) -> JsonValue:
    return JsonValue.from_i64(n)


def _issuer_check(r: Refusal) raises:
    _check(r, Refusal.ISSUER, "issuer", "iss does not match")


# Proves the happy path, so every refusal below is a refusal of one change and not of a fixture that never worked: the
# good token passes, says its workflow and ref, and made one fetch of the keys. Catches parse rejecting RS256, the
# signature check inverted, any claim check inverted (each turns this red).
def test_a_good_token_passes_and_names_its_run() raises:
    var v = _verifier()
    var who = _accepted(v, _token(_claims()))
    assert_equal(who.job_workflow_ref, WORKFLOW)
    assert_equal(who.git_ref.value(), "refs/heads/main")
    assert_equal(v.cache.source.fetches, 1)


# Proves `iss` must be the configured issuer exactly, trailing slash included. Catches the `iss` comparison removed
# or loosened to a prefix.
def test_a_wrong_issuer_is_refused() raises:
    _issuer_check(_refused(with_member(_claims(), "iss", JsonValue.from_string("https://token.example"))))
    _issuer_check(_refused(good_claims(String(_ISSUER) + "/")))
    _check(
        _refused(without_member(_claims(), "iss")),
        Refusal.MISSING_CLAIM,
        "missing_claim",
        "claim iss is absent or has the wrong type",
    )


# Proves `aud` is accepted for the configured audience and nothing else: a different one, a list that also names
# another, and a missing one. Catches the `aud` check removed (first), or loosened to "contains" (second).
def test_a_wrong_audience_is_refused() raises:
    _check(
        _refused(with_member(_claims(), "aud", JsonValue.from_string("sts.example.com"))),
        Refusal.AUDIENCE,
        "audience",
        "aud does not match",
    )
    _check(
        _refused(with_member(_claims(), "aud", _strings("hostkeeper-test", "sts.example.com"))),
        Refusal.AUDIENCE,
        "audience",
        "aud does not match",
    )
    _check(
        _refused(without_member(_claims(), "aud")),
        Refusal.MISSING_CLAIM,
        "missing_claim",
        "claim aud is absent or has the wrong type",
    )


# Proves a one-element audience list is the same audience. Catches an audience read only as a string.
def test_an_audience_list_of_one_is_accepted() raises:
    var v = _verifier()
    _check_who(_accepted(v, _token(with_member(_claims(), "aud", _strings("hostkeeper-test")))), "jti-0")


# Proves another repository (by id, and by name when the file names it) is refused. Catches `repository_id`
# unchecked; `repository` unchecked.
def test_a_wrong_repository_is_refused() raises:
    _check(
        _refused(with_member(_claims(), "repository_id", JsonValue.from_string("1"))),
        Refusal.REPOSITORY,
        "repository",
        "repository does not match",
    )
    _check(
        _refused(with_member(_claims(), "repository", JsonValue.from_string("someone/else"))),
        Refusal.REPOSITORY,
        "repository",
        "repository does not match",
    )


# Proves the workflow actually running must be the allowed workflow at the allowed ref: another workflow file, the
# same file at another ref, a prefix-extension of the allowed value and a value with no ref. Catches
# `job_workflow_ref` unchecked; compared with starts_with.
def test_a_wrong_workflow_is_refused() raises:
    var others: List[String] = [
        "example-org/example-repo/.github/workflows/ci.yml@refs/heads/main",
        "example-org/example-repo/.github/workflows/ci-check.yml@refs/heads/topic",
        "example-org/example-repo/.github/workflows/ci-check.yml@refs/heads/main-evil",
        "example-org/example-repo/.github/workflows/ci-check.yml",
    ]
    for i in range(len(others)):
        _check(
            _refused(with_member(_claims(), "job_workflow_ref", JsonValue.from_string(others[i]))),
            Refusal.WORKFLOW,
            "workflow",
            "job_workflow_ref does not match",
        )


# Proves a run from another branch, and from another environment, is refused, and that both are configured, so both
# must match; an environment the token lacks is a missing claim. Catches `ref` unchecked; `environment` unchecked.
def test_a_wrong_ref_or_environment_is_refused() raises:
    _check(
        _refused(with_member(_claims(), "ref", JsonValue.from_string("refs/heads/topic"))),
        Refusal.REF,
        "ref",
        "ref does not match",
    )
    _check(
        _refused(with_member(_claims(), "environment", JsonValue.from_string("scratch"))),
        Refusal.ENVIRONMENT,
        "environment",
        "environment does not match",
    )
    _check(
        _refused(without_member(_claims(), "environment")),
        Refusal.MISSING_CLAIM,
        "missing_claim",
        "claim environment is absent or has the wrong type",
    )


# Proves a pull request never deploys, and neither does a scheduled or other event, and that a self-hosted runner is
# refused unless the file allows it. Catches `event_name` unchecked; `runner_environment` unchecked.
def test_a_wrong_event_or_runner_is_refused() raises:
    var events: List[String] = ["pull_request", "pull_request_target", "schedule", "workflow_run"]
    for i in range(len(events)):
        _check(
            _refused(with_member(_claims(), "event_name", JsonValue.from_string(events[i]))),
            Refusal.EVENT,
            "event",
            "event_name does not match",
        )
    _check(
        _refused(with_member(_claims(), "runner_environment", JsonValue.from_string("self-hosted"))),
        Refusal.RUNNER,
        "runner",
        "runner_environment does not match",
    )


# Proves `workflow_dispatch` is allowed beside `push`. Catches a default event list of `push` alone.
def test_a_workflow_dispatch_is_accepted() raises:
    var v = _verifier()
    _check_who(
        _accepted(v, _token(with_member(_claims(), "event_name", JsonValue.from_string("workflow_dispatch")))), "jti-0"
    )


# Proves the times, against a clock the test sets: expired beyond the 60 s leeway, still accepted inside it; `nbf` and
# `iat` in the future likewise; a lifetime over the limit; `exp` not after `iat`; and an `exp` that is not an integer
# that fits i64 (a fraction, an exponent, 2^63) is a missing claim, as Rust's as_i64 reads it. Catches `exp`
# unchecked (or the leeway added instead of subtracted); `nbf` unchecked; `iat` unchecked; the lifetime limit
# unchecked; a number read as a float.
def test_the_times_are_checked_with_a_leeway() raises:
    var now = Int64(NOW)
    var past = with_member(with_member(_claims(), "iat", _int(now - 400)), "exp", _int(now - 60))
    _check(_refused(past), Refusal.EXPIRED, "expired", "the token has expired")
    _check(
        _refused(with_member(_claims(), "nbf", _int(now + 61))),
        Refusal.NOT_YET_VALID,
        "not_yet_valid",
        "the token is not valid yet",
    )
    _check(
        _refused(with_member(_claims(), "iat", _int(now + 61))),
        Refusal.ISSUED_IN_FUTURE,
        "issued_in_future",
        "the token was issued in the future",
    )
    var lifetime = "the token's lifetime is not within the limit"
    _check(_refused(with_member(_claims(), "exp", _int(now + 601))), Refusal.LIFETIME, "lifetime", lifetime)
    _check(_refused(with_member(_claims(), "exp", _int(now))), Refusal.LIFETIME, "lifetime", lifetime)
    var missing_exp = "claim exp is absent or has the wrong type"
    _check(_refused(without_member(_claims(), "exp")), Refusal.MISSING_CLAIM, "missing_claim", missing_exp)
    var odd: List[String] = ["1.5e9", "1500000000.0", "1e9", "9223372036854775808"]
    for i in range(len(odd)):
        _check(
            _refused(with_member(_claims(), "exp", JsonValue.from_number(odd[i]))),
            Refusal.MISSING_CLAIM,
            "missing_claim",
            missing_exp,
        )
    # Inside the leeway: expired 59 s ago, not valid for another 59 s.
    var v = _verifier()
    var edge = with_member(
        with_member(with_member(_claims(), "iat", _int(now - 300)), "exp", _int(now - 59)), "nbf", _int(now + 59)
    )
    _check_who(_accepted(v, _token(edge)), "jti-0")
    assert_equal(v.remembered(), 1)
    assert_equal(LEEWAY_SECS, UInt64(60))


# Proves a token that has been used is refused the second time, though its signature and claims still hold; one with
# another `jti` passes; and the entry is forgotten after the token could no longer pass anyway (the verifier then
# remembers only the live one). Catches the `jti` check removed; the entry never pruned.
def test_a_replayed_token_is_refused() raises:
    var v = _verifier()
    var token = _token(good_claims(_ISSUER, "first"))
    _check_who(_accepted(v, token), "first")
    assert_equal(v.remembered(), 1)
    _check(_refusal(v, token), Refusal.REPLAYED, "replayed", "the token was already used")
    _check_who(_accepted(v, _token(good_claims(_ISSUER, "second"))), "second")
    assert_equal(v.remembered(), 2)
    v.clock.set(NOW + 300 + 61)
    _check(_refusal(v, token), Refusal.EXPIRED, "expired", "the token has expired")
    var fresh = with_member(good_claims(_ISSUER, "third"), "iat", JsonValue.from_u64(NOW + 400))
    fresh = with_member(fresh, "nbf", JsonValue.from_u64(NOW + 400))
    fresh = with_member(fresh, "exp", JsonValue.from_u64(NOW + 700))
    _check_who(_accepted(v, _token(fresh)), "third")
    assert_equal(v.remembered(), 1)


# Proves a token refused for another reason does not spend its `jti`: fixing the claim and presenting it again (same
# jti) is the first use. Catches the id spent before the other rules are judged.
def test_a_refused_token_does_not_spend_its_jti() raises:
    var v = _verifier()
    var claims = with_member(good_claims(_ISSUER, "kept"), "event_name", JsonValue.from_string("pull_request"))
    _check(_refusal(v, _token(claims)), Refusal.EVENT, "event", "event_name does not match")
    assert_equal(v.remembered(), 0)
    _check_who(_accepted(v, _token(with_member(claims, "event_name", JsonValue.from_string("push")))), "kept")
    assert_equal(v.remembered(), 1)


# Proves a full replay cache refuses new tokens instead of forgetting a live one: a verifier loaded with
# MAX_REMEMBERED_JTIS live ids refuses the next token. Catches the cap removed (the insert would evict or grow).
def test_a_full_replay_cache_fails_closed() raises:
    var held = List[SpentEntry]()
    for n in range(MAX_REMEMBERED_JTIS):
        held.append(SpentEntry(String("old-") + String(n), NOW + 1000))
    var v = _V(
        AllowList.parse(config_text(_ISSUER)),
        FakeKeys.always(jwks_of(_only(0))),
        30,
        SettableClock(NOW),
        SpentInMemory.holding(held^),
    )
    _check(
        _refusal(v, _token(_claims())),
        Refusal.REPLAY_CACHE_FULL,
        "replay_cache_full",
        "too many live tokens",
    )
    assert_equal(MAX_REMEMBERED_JTIS, 10000)


# Proves signatures are checked: another key's signature under the same `kid`, a payload changed after signing, a
# truncated and an empty signature are each a bad signature. Catches signature verification skipped (each of these
# then passes or fails on a later check).
def test_a_bad_signature_is_refused() raises:
    var wrong_key = _k(1)
    var bad = String("the signature does not hold")
    var claims = _claims()
    var header = JsonValue.empty_object()
    header.set_member("alg", JsonValue.from_string("RS256"))
    header.set_member("kid", JsonValue.from_string("k1"))
    var v = _verifier()
    _check(_refusal(v, mint_with(wrong_key, header, claims)), Refusal.BAD_SIGNATURE, "signature", bad)
    var parts = token_parts(_token(claims))
    var other = with_member(claims, "sha", JsonValue.from_string("ffffffffffffffffffffffffffffffffffffffff"))
    var payload = base64_url_encode_nopad(other.serialize().as_bytes())
    var tampered = parts[0] + "." + payload + "." + parts[2]
    _check(_refusal(v, tampered), Refusal.BAD_SIGNATURE, "signature", bad)
    var signature: List[UInt8] = [1, 2, 3]
    _check(_refusal(v, mint_raw(header, claims, signature)), Refusal.BAD_SIGNATURE, "signature", bad)
    _check(_refusal(v, mint_raw(header, claims, List[UInt8]())), Refusal.BAD_SIGNATURE, "signature", bad)


def _header_of(var alg: JsonValue) raises -> JsonValue:
    var out = JsonValue.empty_object()
    out.set_member("alg", alg^)
    out.set_member("kid", JsonValue.from_string("k1"))
    return out^


# Proves the algorithm is fixed: `none`, HS256 keyed with the issuer's public modulus (the classic confusion),
# RS384, a lower-case name, a list and null, and a missing `alg`, are all refused before any key is used (no fetch is
# made). Catches `alg` taken from the header (HS256 or none accepted).
def test_any_algorithm_but_rs256_is_refused() raises:
    var v = _verifier()
    var claims = _claims()
    var why = "the algorithm is not RS256"
    var none = mint_raw(_header_of(JsonValue.from_string("none")), claims, List[UInt8]())
    _check(_refusal(v, none), Refusal.ALGORITHM, "algorithm", why)
    var header = _header_of(JsonValue.from_string("HS256"))
    var input = (
        base64_url_encode_nopad(header.serialize().as_bytes())
        + "."
        + base64_url_encode_nopad(claims.serialize().as_bytes())
    )
    var modulus = _k(0).n.copy()
    var mac = hmac_sha256(Span(modulus), input.as_bytes())
    var signature = List[UInt8]()
    for i in range(32):
        signature.append(mac[i])
    _check(_refusal(v, mint_raw(header, claims, signature)), Refusal.ALGORITHM, "algorithm", why)
    var algs = List[JsonValue]()
    algs.append(JsonValue.from_string("RS384"))
    algs.append(JsonValue.from_string("rs256"))
    algs.append(_strings("RS256"))
    algs.append(JsonValue.null())
    for i in range(len(algs)):
        _check(_refusal(v, mint_with(_k(0), _header_of(algs[i].copy()), claims)), Refusal.ALGORITHM, "algorithm", why)
    var no_alg = JsonValue.empty_object()
    no_alg.set_member("kid", JsonValue.from_string("k1"))
    _check(_refusal(v, mint_with(_k(0), no_alg, claims)), Refusal.ALGORITHM, "algorithm", why)
    assert_equal(v.cache.source.fetches, 0)


def _locating(name: String, var value: JsonValue) raises:
    """A token whose header carries `name` is refused as a header parameter."""
    var v = _verifier()
    var header = rs256_header("k1")
    header = with_member(header, name, value^)
    _check(
        _refusal(v, mint_with(_k(0), header, _claims())),
        Refusal.HEADER_PARAMETER,
        "header_parameter",
        "the header carries a key-locating or critical parameter",
    )


# Proves a header that tells the verifier where to find a key, or what it must understand, is refused: jku, x5u, jwk,
# x5c, crit and zip. Catches the forbidden-header list emptied or short of one name.
def test_key_locating_headers_are_refused() raises:
    _locating("jku", JsonValue.from_string("https://attacker.example/jwks"))
    _locating("x5u", JsonValue.from_string("https://attacker.example/cert"))
    var jwk = JsonValue.empty_object()
    jwk.set_member("kty", JsonValue.from_string("RSA"))
    _locating("jwk", jwk^)
    _locating("x5c", _strings("AAAA"))
    _locating("crit", _strings("exp"))
    _locating("zip", JsonValue.from_string("DEF"))


def _malformed(mut v: _V, token: String, why: String) raises:
    _check(_refusal(v, token), Refusal.MALFORMED, "malformed", String("malformed token: ") + why)


# Proves garbage in every shape is `malformed` with the reason of the first thing wrong, never a crash or a fetch:
# the wrong number of parts, a token over the limit, a header part that is padded base64, and a header that is not
# JSON. Catches a shape check dropped, reordered or answered with another refusal.
def test_malformed_tokens_are_refused() raises:
    var v = _verifier()
    var three = "a token has three dot-separated parts"
    var good = _token(_claims())
    var padded = token_parts(good)[0] + "="
    _malformed(v, "", three)
    _malformed(v, "a", three)
    _malformed(v, "a.b", three)
    _malformed(v, "a.b.c.d", three)
    _malformed(v, "....", three)
    var long = String()
    for _ in range(MAX_TOKEN_BYTES + 1):
        long += "x"
    _malformed(v, long, "the token is too long")
    _malformed(v, String(long[byte=0:MAX_TOKEN_BYTES]), three)
    _malformed(v, padded + ".e30.e30", "a part is not unpadded base64url")
    _malformed(v, "bm90IGpzb24.e30.e30", "the header is not JSON")
    assert_equal(v.cache.source.fetches, 0)
    assert_equal(MAX_TOKEN_BYTES, 8192)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
