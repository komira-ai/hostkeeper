# =============================================================================
# test_spent.mojo -- the spent `jti`s the caller keeps (SpentJtis): what a verifier made over them refuses.
# =============================================================================
#
# The port of crates/hostkeeper-oidc/src/tests_spent.rs: what a verifier made over a record refuses, what it drops
# when it is made, what it does when an id cannot be recorded, and when the record answers that another verifier
# spent the id. The record is SpentInMemory (hostkeeper_oidc.testing), whose copies share one record: two verifiers
# given a copy each stand for a caller before and after a restart, or for two callers sharing one record.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false

from hostkeeper_oidc import (
    AllowList,
    LEEWAY_SECS,
    MAX_REMEMBERED_JTIS,
    Refusal,
    SpentEntry,
    SpentError,
    Verified,
    Verifier,
)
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
    test_keys,
)

comptime _V = Verifier[FakeKeys, SpentInMemory, SettableClock]


def _over(spent: SpentInMemory) raises -> _V:
    """A verifier for the static issuer over `spent` (sharing its record), at NOW."""
    var keys = List[TestKey]()
    keys.append(test_keys()[0].copy())
    return _V(
        AllowList.parse(config_text(STATIC_ISSUER)),
        FakeKeys.always(jwks_of(keys)),
        30,
        SettableClock(NOW),
        spent.copy(),
    )


def _token_with(jti: String) raises -> String:
    """A token of the static issuer whose `jti` is `jti`."""
    return mint(test_keys()[0], good_claims(STATIC_ISSUER, jti))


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


def _replayed(r: Refusal) raises:
    assert_equal(r.kind, Refusal.REPLAYED)
    assert_equal(r.name(), "replayed")
    assert_equal(String(r), "the token was already used")


def _text(entries: List[SpentEntry]) -> String:
    """`entries` as `jti:until` pairs, in order, joined by spaces."""
    var out = String()
    for i in range(len(entries)):
        if i > 0:
            out += " "
        out += entries[i].jti + ":" + String(entries[i].until)
    return out^


# Proves a verifier made again over the record refuses a spent token, and the id is recorded with the token's `exp`
# plus the leeway. Catches an id spent only in memory, so a verifier made again (a restart) over the same record
# accepts the token a second time; and an id recorded with another expiry than the token's `exp` plus the leeway.
def test_a_verifier_made_again_over_the_record_refuses_a_spent_token() raises:
    var spent = SpentInMemory()
    var token = _token_with("spent-once")
    var first = _over(spent)
    _identity(_accepted(first, token), "spent-once")
    assert_equal(_text(spent.entries()), String("spent-once:") + String(NOW + 300 + LEEWAY_SECS))
    var again = _over(spent)
    _replayed(_refusal(again, token))


# Proves an expired id is dropped when the verifier is made and a live one is kept: a record holding the cap's worth
# of ids that expire at NOW and one that lives a second longer leaves room for a new token and refuses the live id.
# Catches an expired id kept when the verifier is made (it would fill the cache for ever), or a live one dropped with
# it.
def test_an_expired_id_is_dropped_when_the_verifier_is_made() raises:
    var held = List[SpentEntry]()
    for n in range(MAX_REMEMBERED_JTIS):
        held.append(SpentEntry(String("old-") + String(n), NOW))
    held.append(SpentEntry("live", NOW + 1))
    var v = _over(SpentInMemory.holding(held^))
    _identity(_accepted(v, _token_with("new")), "new")
    _replayed(_refusal(v, _token_with("live")))


# Proves a full cache loaded from the record refuses a new token and forgets none: the held ids are still replays, the
# record is unchanged. Catches a full cache that makes room by forgetting a live id, or that records the new id it
# refuses.
def test_a_full_cache_loaded_from_the_record_refuses_a_new_token_and_forgets_none() raises:
    var held = List[SpentEntry]()
    for n in range(MAX_REMEMBERED_JTIS):
        held.append(SpentEntry(String("held-") + String(n), NOW + 1000))
    var before = _text(held)
    var spent = SpentInMemory.holding(held^)
    var v = _over(spent)
    var full = _refusal(v, _token_with("new"))
    assert_equal(full.kind, Refusal.REPLAY_CACHE_FULL)
    assert_equal(full.name(), "replay_cache_full")
    assert_equal(String(full), "too many live tokens")
    _replayed(_refusal(v, _token_with("held-0")))
    _replayed(_refusal(v, _token_with(String("held-") + String(MAX_REMEMBERED_JTIS - 1))))
    assert_equal(_text(spent.entries()), before)


# Proves an id that cannot be recorded refuses the token and spends nothing: the record is empty, the refusal is
# `replay_cache_unavailable`, and once recording works the same token is accepted, then replayed. Catches a token
# accepted while its id could not be recorded (a restart would accept it again), or an id kept in memory after its
# record failed (the token could then never be used, though it was refused).
def test_an_id_that_cannot_be_recorded_refuses_the_token_and_spends_nothing() raises:
    var spent = SpentInMemory()
    var v = _over(spent)
    var token = _token_with("unrecorded")
    spent.fail(True)
    var refused = _refusal(v, token)
    assert_equal(refused.kind, Refusal.REPLAY_CACHE_UNAVAILABLE)
    assert_equal(refused.name(), "replay_cache_unavailable")
    assert_equal(String(refused), "the spent token ids cannot be recorded")
    assert_equal(len(spent.entries()), 0)
    assert_equal(v.remembered(), 0)
    spent.fail(False)
    _identity(_accepted(v, token), "unrecorded")
    assert_equal(v.remembered(), 1)
    assert_equal(_text(spent.entries()), String("unrecorded:") + String(NOW + 300 + LEEWAY_SECS))
    _replayed(_refusal(v, token))


# Proves an id another verifier over the same record spent after this one was made, which this one's memory never held,
# is refused `replayed` because the record refuses it (not `replay_cache_unavailable`); and this verifier then
# remembers it, refusing it again without asking the record (here made to fail). Catches a replay accepted because the
# memory that decides it is one coordinator's while the record is shared, a record's refusal of a spent id answered as
# the record being down, or a memory that never learns what the record refused.
def test_an_id_spent_through_another_verifier_is_refused_as_replayed_and_remembered() raises:
    var spent = SpentInMemory()
    var first = _over(spent)
    var second = _over(spent)
    var token = _token_with("spent-elsewhere")
    _identity(_accepted(first, token), "spent-elsewhere")
    assert_equal(first.remembered(), 1)
    _replayed(_refusal(second, token))
    assert_equal(second.remembered(), 1)
    spent.fail(True)
    _replayed(_refusal(second, token))
    assert_equal(_text(spent.entries()), String("spent-elsewhere:") + String(NOW + 300 + LEEWAY_SECS))


def _recorded(mut spent: SpentInMemory, jti: String, until: UInt64) -> Int:
    """The kind of the error `spent.record` is refused with, or -1 when it records the id."""
    try:
        spent.record(jti, until)
    except e:
        return e.kind
    return -1


# Proves a SpentInMemory refuses an id it holds and records a new one, whatever its expiry, and answers an
# unavailable record while it is made to fail: the in-memory record behaves as the SpentJtis contract says. Catches a
# test record that accepts a duplicate, which would let the verifier's replay tests pass without the record's refusal
# being used.
def test_the_in_memory_record_refuses_an_id_it_holds() raises:
    var spent = SpentInMemory()
    assert_equal(_recorded(spent, "a", NOW + 5), -1)
    assert_equal(_recorded(spent, "a", NOW + 9), SpentError.ALREADY_EXISTS)
    spent.fail(True)
    assert_equal(_recorded(spent, "b", NOW + 9), SpentError.UNAVAILABLE)
    assert_equal(_text(spent.entries()), String("a:") + String(NOW + 5))
    assert_equal(len(spent.load()), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
