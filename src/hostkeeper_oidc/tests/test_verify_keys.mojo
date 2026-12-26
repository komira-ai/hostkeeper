# =============================================================================
# test_verify_keys.mojo -- the issuer's keys in the verifier: when they are fetched, how long they are trusted.
# =============================================================================
#
# The port of the key tests of crates/hostkeeper-oidc/src/tests.rs and tests_edges.rs: an unknown `kid` makes one
# refetch per interval, a rotated key is picked up, a withdrawn key stops verifying, a failed fetch keeps the keys
# held and a failed first fetch fails closed, a key set older than MAX_KEY_AGE_SECS is fetched again, and the clock
# is read after the keys are in hand.
#
# Two Rust tests have no counterpart: `a_held_key_is_not_kept_waiting_by_a_slow_fetch` and
# `an_old_key_is_used_while_its_refresh_is_under_way` test the lock the Rust cache never holds across an await. The
# Mojo verifier is synchronous (`verify` takes `mut self`) and whoever shares one across threads serializes its
# calls (step H11), so there is no second caller to leave waiting. The third concurrent test, a token that expires
# while its keys are fetched, is kept: the key source advances the clock during the fetch.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_oidc import AllowList, LEEWAY_SECS, MAX_KEY_AGE_SECS, Refusal, Verified, Verifier
from hostkeeper_oidc.testing import FakeKeys, SettableClock, SpentInMemory
from hostkeeper_testkit import (
    NOW,
    STATIC_ISSUER,
    TestKey,
    WORKFLOW,
    WORKFLOW_REF,
    config_text,
    good_claims,
    jwks_of,
    mint,
    mint_with,
    test_keys,
    with_member,
)

comptime _V = Verifier[FakeKeys, SpentInMemory, SettableClock]


def _k(index: Int) raises -> TestKey:
    return test_keys()[index].copy()


def _jwks(*indices: Int) raises -> String:
    """The JWKS publishing the testkit's keys `indices`."""
    var keys = List[TestKey]()
    for index in indices:
        keys.append(_k(index))
    return jwks_of(keys)


def _verifier(jwks: String) raises -> _V:
    """A verifier for STATIC_ISSUER over a key source serving `jwks`, with a 30 s refetch interval and a clock at NOW."""
    return _V(
        AllowList.parse(config_text(STATIC_ISSUER)),
        FakeKeys.always(jwks),
        30,
        SettableClock(NOW),
        SpentInMemory(),
    )


def _claims_at(time: UInt64, jti: String) raises -> JsonValue:
    """The good claims, issued at `time`: `iat` and `nbf` are `time`, `exp` is 300 s later."""
    var claims = good_claims(STATIC_ISSUER, jti)
    claims = with_member(claims, "iat", JsonValue.from_u64(time))
    claims = with_member(claims, "nbf", JsonValue.from_u64(time))
    return with_member(claims, "exp", JsonValue.from_u64(time + 300))


def _token_at(index: Int, time: UInt64, jti: String) raises -> String:
    """A token of key `index`, valid at `time`."""
    return mint(_k(index), _claims_at(time, jti))


def _unknown_kid(time: UInt64, jti: String) raises -> String:
    """A token signed by `k3` that names the key `nope`, which no JWKS publishes."""
    var header = JsonValue.empty_object()
    header.set_member("alg", JsonValue.from_string("RS256"))
    header.set_member("kid", JsonValue.from_string("nope"))
    return mint_with(_k(2), header, _claims_at(time, jti))


def _refusal(mut v: _V, token: String) raises -> Refusal:
    var caught = Optional[Refusal]()
    try:
        _ = v.verify(token)
    except e:
        caught = Optional[Refusal](e)
    if not caught:
        raise Error(String("the token was accepted: ") + token)
    return caught.take()


def _accepted(mut v: _V, token: String) raises -> Verified:
    try:
        return v.verify(token)
    except e:
        raise Error(String("refused: ") + String(e))


def _identity(who: Verified, jti: String) raises:
    """`who` is the run `good_claims` describes, admitted by the file's one entry, with `jti` as its id."""
    assert_equal(who.jti, jti)
    assert_equal(who.repository_id, "4242")
    assert_equal(who.repository.value(), "example-org/example-repo")
    assert_equal(who.job_workflow_ref, WORKFLOW)
    assert_equal(who.workflow_ref.value(), WORKFLOW_REF)
    assert_equal(who.git_ref.value(), "refs/heads/main")
    assert_equal(who.environment.value(), "canary")
    assert_equal(who.entry, 0)
    assert_false(Bool(who.services))
    assert_false(Bool(who.host_groups))


def _check(r: Refusal, kind: Int, name: String, text: String) raises:
    assert_equal(r.kind, kind)
    assert_equal(r.name(), name)
    assert_equal(String(r), text)


def _unknown_key(r: Refusal) raises:
    _check(r, Refusal.UNKNOWN_KEY, "unknown_key", "no signing key has this kid")


def _unavailable(r: Refusal) raises:
    _check(r, Refusal.KEYS_UNAVAILABLE, "keys_unavailable", "the issuer's keys are unavailable")


# Proves an unknown `kid` makes one refetch and is refused; a second unknown `kid` inside the interval does not
# refetch; after the interval it does, once, and the next one is rate limited again. Catches no refetch at all (the
# rotation test fails too); no rate limit (the second count would be 3).
def test_an_unknown_kid_refetches_once_per_interval() raises:
    var v = _verifier(_jwks(0))
    _identity(_accepted(v, _token_at(0, NOW, "first")), "first")
    assert_equal(v.cache.source.fetches, 1)
    _unknown_key(_refusal(v, _unknown_kid(NOW, "u1")))
    assert_equal(v.cache.source.fetches, 1)
    v.clock.set(NOW + 31)
    var unknown = _unknown_kid(NOW + 31, "u2")
    _unknown_key(_refusal(v, unknown))
    assert_equal(v.cache.source.fetches, 2)
    _unknown_key(_refusal(v, unknown))
    assert_equal(v.cache.source.fetches, 2)


# Proves key rotation: the issuer publishes a new key, a token signed with it is accepted once the interval allows a
# refetch, and the old key stays valid while published. Catches a cache that never refetches for an unknown kid, or
# one that replaces the set with only the new key.
def test_a_rotated_key_is_picked_up() raises:
    var v = _verifier(_jwks(0))
    _identity(_accepted(v, _token_at(0, NOW, "old")), "old")
    assert_equal(v.cache.source.fetches, 1)
    v.cache.source.serve(_jwks(0, 2))
    v.clock.set(NOW + 31)
    _identity(_accepted(v, _token_at(2, NOW + 31, "new")), "new")
    assert_equal(v.cache.source.fetches, 2)
    _identity(_accepted(v, _token_at(0, NOW + 31, "old-again")), "old-again")
    assert_equal(v.cache.source.fetches, 2)
    assert_equal(v.remembered(), 3)


# Proves a key the issuer withdrew stops verifying after the next refetch (the cache is replaced, not merged).
# Catches new keys merged into the old set.
def test_a_withdrawn_key_stops_verifying() raises:
    var v = _verifier(_jwks(0))
    _identity(_accepted(v, _token_at(0, NOW, "old")), "old")
    v.cache.source.serve(_jwks(2))
    v.clock.set(NOW + 31)
    _identity(_accepted(v, _token_at(2, NOW + 31, "new")), "new")
    assert_equal(v.cache.source.fetches, 2)
    _unknown_key(_refusal(v, _token_at(0, NOW + 31, "another")))


# Proves a failed fetch with keys held keeps verifying with them, and a failed first fetch fails closed (the
# refusal is `keys_unavailable`). Catches the cache cleared on a failed fetch; a failed first fetch treated as "no
# keys, accept".
def test_a_failed_fetch_keeps_the_keys_it_has_and_fails_closed_without() raises:
    var v = _verifier(_jwks(0))
    v.cache.source.fail(True)
    _unavailable(_refusal(v, _token_at(0, NOW, "first")))
    v.cache.source.fail(False)
    v.clock.set(NOW + 31)
    _identity(_accepted(v, _token_at(0, NOW + 31, "second")), "second")
    assert_equal(v.remembered(), 1)
    v.cache.source.fail(True)
    v.clock.set(NOW + 100)
    _unknown_key(_refusal(v, _unknown_kid(NOW + 100, "x")))
    _identity(_accepted(v, _token_at(0, NOW + 100, "y")), "y")


# Proves a key the issuer withdrew is refused once the key set is an hour old, though no token with an unknown `kid`
# ever asked for a fetch; until then it still verifies without a fetch; and if the issuer is down at that time the
# keys held are kept (an outage is not a reason to refuse every deploy; a withdrawn key is trusted until a fetch
# succeeds). Catches a key set that never ages, an age not measured from the last successful fetch, a failed
# refetch that empties the keys.
def test_a_withdrawn_key_stops_verifying_within_the_maximum_key_age() raises:
    assert_equal(MAX_KEY_AGE_SECS, UInt64(3600))
    var v = _verifier(_jwks(0))
    _identity(_accepted(v, _token_at(0, NOW, "a")), "a")
    assert_equal(v.cache.source.fetches, 1)
    v.cache.source.serve(_jwks(1))
    v.clock.set(NOW + 3000)
    _identity(_accepted(v, _token_at(0, NOW + 3000, "b")), "b")
    assert_equal(v.cache.source.fetches, 1)
    v.cache.source.fail(True)
    var late = NOW + 3600 + 10
    v.clock.set(late)
    _identity(_accepted(v, _token_at(0, late, "c")), "c")
    assert_equal(v.cache.source.fetches, 2)
    v.cache.source.fail(False)
    v.clock.set(late + 31)
    _unknown_key(_refusal(v, _token_at(0, late + 31, "d")))
    _identity(_accepted(v, _token_at(1, late + 31, "e")), "e")


# Proves a key source that answers with text that is no JWKS leaves the verifier without keys, which is
# `keys_unavailable`, and so does one whose JWKS holds no signing key. Catches a document that is not a JWKS taken
# for keys.
def test_a_source_that_answers_nonsense_gives_no_keys() raises:
    var v = _verifier("nonsense")
    _unavailable(_refusal(v, _token_at(0, NOW, "a")))
    var empty = _verifier('{"keys":[]}')
    _unavailable(_refusal(empty, _token_at(0, NOW, "b")))
    assert_equal(empty.cache.source.fetches, 1)


# Proves the clock is read again after the keys are fetched: a token valid when its verification began is refused as
# expired when the keys it waited for arrive after its `exp` plus the leeway, and its `jti` is not spent. Catches the
# clock read once before the key fetch, the stale value then used to judge `exp` and to spend the `jti`, which
# accepts a token after it expired.
def test_a_token_that_expires_while_its_keys_are_fetched_is_refused() raises:
    var clock = SettableClock(NOW)
    var source = FakeKeys.always(_jwks(0))
    source.advance_clock_on_fetch(clock.copy(), NOW + 300 + LEEWAY_SECS)
    var v = _V(AllowList.parse(config_text(STATIC_ISSUER)), source^, 30, clock^, SpentInMemory())
    _check(
        _refusal(v, _token_at(0, NOW, "slow")),
        Refusal.EXPIRED,
        "expired",
        "the token has expired",
    )
    assert_equal(v.remembered(), 0)
    assert_equal(len(v.spent.entries()), 0)
    assert_equal(v.clock.now_unix(), NOW + 300 + LEEWAY_SECS)
    assert_true(v.cache.source.fetches == 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
