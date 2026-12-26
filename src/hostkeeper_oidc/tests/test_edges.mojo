# =============================================================================
# test_edges.mojo -- the edges of the verifier the claim-by-claim tests do not reach.
# =============================================================================
#
# The port of the verifier tests of crates/hostkeeper-oidc/src/tests_edges.rs: every refusal's own name and text, the
# shape errors of a token, claims that are absent or of the wrong type, an allow-list that decides on the claims it
# lists only, and the canary allow-list. Each malformed token asserts the reason of its refusal, which the Rust tests
# left unchecked. `the_system_clock_reads_unix_seconds` has no counterpart: the verifier takes a Clock, and the
# system clock is the caller's (step H11). The Debug text of a verifier is Rust's own and has none here.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from encoding import base64_url_encode_nopad
from json import JsonValue

from hostkeeper_oidc import AllowList, Refusal, Verified, Verifier
from hostkeeper_oidc.testing import FakeKeys, SettableClock, SpentInMemory
from hostkeeper_testkit import (
    AUDIENCE,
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
    with_member,
    without_member,
)

comptime _V = Verifier[FakeKeys, SpentInMemory, SettableClock]


def _verifier(text: String) raises -> _V:
    """A verifier for the allow-list `text` over a source serving `k1`."""
    var keys = List[TestKey]()
    keys.append(test_keys()[0].copy())
    return _V(AllowList.parse(text), FakeKeys.always(jwks_of(keys)), 30, SettableClock(NOW), SpentInMemory())


def _static() raises -> _V:
    return _verifier(config_text(STATIC_ISSUER))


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
    assert_equal(r.kind, kind)
    assert_equal(r.name(), name)
    assert_equal(String(r), text)


def _seg(text: String) -> String:
    """`text` as one base64url part of a token."""
    return base64_url_encode_nopad(text.as_bytes())


def _header(kid: JsonValue) raises -> String:
    """A header part naming RS256 and `kid`."""
    var h = JsonValue.empty_object()
    h.set_member("alg", JsonValue.from_string("RS256"))
    h.set_member("kid", kid.copy())
    return _seg(h.serialize())


def _missing(name: String) -> String:
    return String("claim ") + name + " is absent or has the wrong type"


# Proves every refusal has its own stable name and text, word for word: two sharing a name would make a metric or an
# answer ambiguous, an empty one would answer nothing, and a Malformed or MissingClaim carries what it was given.
# Catches a name or a text changed from the Rust crate's, or two refusals given one name.
def test_every_refusal_has_its_own_name() raises:
    var all = List[Refusal]()
    var names = List[String]()
    var texts = List[String]()

    all.append(Refusal.malformed("x"))
    names.append("malformed")
    texts.append("malformed token: x")
    all.append(Refusal(Refusal.ALGORITHM))
    names.append("algorithm")
    texts.append("the algorithm is not RS256")
    all.append(Refusal(Refusal.HEADER_PARAMETER))
    names.append("header_parameter")
    texts.append("the header carries a key-locating or critical parameter")
    all.append(Refusal(Refusal.UNKNOWN_KEY))
    names.append("unknown_key")
    texts.append("no signing key has this kid")
    all.append(Refusal(Refusal.KEYS_UNAVAILABLE))
    names.append("keys_unavailable")
    texts.append("the issuer's keys are unavailable")
    all.append(Refusal(Refusal.BAD_SIGNATURE))
    names.append("signature")
    texts.append("the signature does not hold")
    all.append(Refusal.missing_claim("x"))
    names.append("missing_claim")
    texts.append("claim x is absent or has the wrong type")
    all.append(Refusal(Refusal.ISSUER))
    names.append("issuer")
    texts.append("iss does not match")
    all.append(Refusal(Refusal.AUDIENCE))
    names.append("audience")
    texts.append("aud does not match")
    all.append(Refusal(Refusal.EXPIRED))
    names.append("expired")
    texts.append("the token has expired")
    all.append(Refusal(Refusal.NOT_YET_VALID))
    names.append("not_yet_valid")
    texts.append("the token is not valid yet")
    all.append(Refusal(Refusal.ISSUED_IN_FUTURE))
    names.append("issued_in_future")
    texts.append("the token was issued in the future")
    all.append(Refusal(Refusal.LIFETIME))
    names.append("lifetime")
    texts.append("the token's lifetime is not within the limit")
    all.append(Refusal(Refusal.REPOSITORY))
    names.append("repository")
    texts.append("repository does not match")
    all.append(Refusal(Refusal.WORKFLOW))
    names.append("workflow")
    texts.append("job_workflow_ref does not match")
    all.append(Refusal(Refusal.REF))
    names.append("ref")
    texts.append("ref does not match")
    all.append(Refusal(Refusal.ENVIRONMENT))
    names.append("environment")
    texts.append("environment does not match")
    all.append(Refusal(Refusal.EVENT))
    names.append("event")
    texts.append("event_name does not match")
    all.append(Refusal(Refusal.RUNNER))
    names.append("runner")
    texts.append("runner_environment does not match")
    all.append(Refusal(Refusal.REPLAYED))
    names.append("replayed")
    texts.append("the token was already used")
    all.append(Refusal(Refusal.REPLAY_CACHE_FULL))
    names.append("replay_cache_full")
    texts.append("too many live tokens")
    all.append(Refusal(Refusal.REPLAY_CACHE_UNAVAILABLE))
    names.append("replay_cache_unavailable")
    texts.append("the spent token ids cannot be recorded")
    assert_equal(len(all), 22)
    for i in range(len(all)):
        assert_equal(all[i].name(), names[i])
        assert_equal(String(all[i]), texts[i])
        for j in range(i):
            assert_true(names[i] != names[j])
            assert_true(all[i].kind != all[j].kind)
    assert_true(Refusal.malformed("x") == Refusal.malformed("x"))
    assert_false(Refusal.malformed("x") == Refusal.malformed("y"))
    assert_false(Refusal.missing_claim("x") == Refusal.malformed("x"))
    assert_true(Refusal(Refusal.EXPIRED) == Refusal(Refusal.EXPIRED))


# Proves a token whose parts are the wrong shape is `malformed` with the reason of its own defect, before any key is
# asked for: a header that is not an object, a `kid` that is empty, over 128 bytes or not a string, a payload that is not
# JSON or not an object. Catches each read as if it were fine, or answered with another reason.
def test_the_parts_of_a_token_must_have_the_right_shape() raises:
    var v = _static()
    var claims = _seg(good_claims(STATIC_ISSUER).serialize())
    var sig = _seg("s")
    var no_kid = "the header has no usable kid"
    var long_kid = String()
    for _ in range(129):
        long_kid += "k"
    var kid_ok = _header(JsonValue.from_string("k1"))
    _check(
        _refusal(v, _seg('["RS256"]') + "." + claims + "." + sig),
        Refusal.MALFORMED,
        "malformed",
        "malformed token: the header is not an object",
    )
    var bad_kids = List[JsonValue]()
    bad_kids.append(JsonValue.from_string(""))
    bad_kids.append(JsonValue.from_string(long_kid))
    bad_kids.append(JsonValue.from_i64(7))
    for i in range(len(bad_kids)):
        _check(
            _refusal(v, _header(bad_kids[i]) + "." + claims + "." + sig),
            Refusal.MALFORMED,
            "malformed",
            "malformed token: " + no_kid,
        )
    _check(
        _refusal(v, kid_ok + "." + _seg("not json") + "." + sig),
        Refusal.MALFORMED,
        "malformed",
        "malformed token: the payload is not JSON",
    )
    _check(
        _refusal(v, kid_ok + "." + _seg("[1]") + "." + sig),
        Refusal.MALFORMED,
        "malformed",
        "malformed token: the payload is not an object",
    )
    assert_equal(v.cache.source.fetches, 0)


# Proves a kid of 128 bytes is usable and the same token with a signature part that is not base64url is `malformed`
# for it. Catches the kid limit off by one, and a signature part decoded leniently.
def test_a_signature_that_is_not_base64url_is_malformed() raises:
    var v = _static()
    var token = _header(JsonValue.from_string("k1")) + "." + _seg(good_claims(STATIC_ISSUER).serialize()) + ".***"
    _check(
        _refusal(v, token),
        Refusal.MALFORMED,
        "malformed",
        "malformed token: a part is not unpadded base64url",
    )
    var kid = String()
    for _ in range(128):
        kid += "k"
    var edge = _header(JsonValue.from_string(kid)) + "." + _seg(good_claims(STATIC_ISSUER).serialize()) + "." + _seg("s")
    _check(_refusal(v, edge), Refusal.UNKNOWN_KEY, "unknown_key", "no signing key has this kid")


# Proves claims that are absent or of the wrong type are refused by name, not read as empty: a missing `ref` or
# `environment` when the allow-list names them, an `aud` that is absent or not text, a `jti` that is empty, over 256
# bytes or not text, an `nbf` that is not a number, an absent `iss`; and a `jti` of exactly 256 bytes is accepted.
# Catches a missing claim let through, a `jti` limit off by one, a claim of the wrong type read as absent-and-fine.
def test_claims_that_are_absent_or_mistyped_are_refused() raises:
    var long = String()
    for _ in range(257):
        long += "j"
    var edge = String()
    for _ in range(256):
        edge += "j"
    var cases = List[JsonValue]()
    var names = List[String]()
    cases.append(without_member(good_claims(STATIC_ISSUER), "ref"))
    names.append("ref")
    cases.append(without_member(good_claims(STATIC_ISSUER), "environment"))
    names.append("environment")
    cases.append(without_member(good_claims(STATIC_ISSUER), "aud"))
    names.append("aud")
    cases.append(with_member(good_claims(STATIC_ISSUER), "aud", JsonValue.from_i64(7)))
    names.append("aud")
    cases.append(with_member(good_claims(STATIC_ISSUER), "jti", JsonValue.from_string("")))
    names.append("jti")
    cases.append(with_member(good_claims(STATIC_ISSUER), "jti", JsonValue.from_string(long)))
    names.append("jti")
    cases.append(with_member(good_claims(STATIC_ISSUER), "jti", JsonValue.from_i64(7)))
    names.append("jti")
    cases.append(without_member(good_claims(STATIC_ISSUER), "jti"))
    names.append("jti")
    cases.append(with_member(good_claims(STATIC_ISSUER), "nbf", JsonValue.from_string("soon")))
    names.append("nbf")
    cases.append(without_member(good_claims(STATIC_ISSUER), "iss"))
    names.append("iss")
    cases.append(without_member(good_claims(STATIC_ISSUER), "iat"))
    names.append("iat")
    cases.append(without_member(good_claims(STATIC_ISSUER), "repository_id"))
    names.append("repository_id")
    cases.append(without_member(good_claims(STATIC_ISSUER), "job_workflow_ref"))
    names.append("job_workflow_ref")
    cases.append(without_member(good_claims(STATIC_ISSUER), "event_name"))
    names.append("event_name")
    cases.append(without_member(good_claims(STATIC_ISSUER), "runner_environment"))
    names.append("runner_environment")
    for i in range(len(cases)):
        var v = _static()
        _check(
            _refusal(v, mint(test_keys()[0], cases[i])),
            Refusal.MISSING_CLAIM,
            "missing_claim",
            _missing(names[i]),
        )
    var v = _static()
    _check_who(
        _accepted(v, mint(test_keys()[0], with_member(good_claims(STATIC_ISSUER), "jti", JsonValue.from_string(edge)))), edge
    )


def _allow_list(lists: String) -> String:
    return (
        String('[remote_operator]\nissuer = "')
        + String(STATIC_ISSUER)
        + '"\naudience = "'
        + String(AUDIENCE)
        + '"\nrepository_id = "4242"\njob_workflow_ref = ["'
        + String(WORKFLOW)
        + '"]\n'
        + lists
    )


# Proves an allow-list with only `refs`, or only `environments`, decides on that claim alone: the other claim need not
# be in the token. A token with no `nbf` is as good as one with it, and an `aud` list of one wrong audience is the wrong
# audience. Catches a check on a claim the allow-list does not list (a token with no `environment` refused by a refs-only
# list), a required `nbf`, an audience list accepted whatever it names.
def test_an_allow_list_decides_on_the_claims_it_lists_only() raises:
    var by_ref = _verifier(_allow_list('refs = ["refs/heads/main"]\n'))
    var by_env = _verifier(_allow_list('environments = ["canary"]\n'))
    var no_env = without_member(good_claims(STATIC_ISSUER, "a"), "environment")
    _check_who(_accepted(by_ref, mint(test_keys()[0], no_env)), "a", environment="none")
    var no_ref = without_member(without_member(good_claims(STATIC_ISSUER, "b"), "ref"), "nbf")
    _check_who(_accepted(by_env, mint(test_keys()[0], no_ref)), "b", git_ref="none")
    var list = JsonValue.empty_array()
    list.push(JsonValue.from_string("someone-else"))
    var wrong_aud = with_member(good_claims(STATIC_ISSUER, "c"), "aud", list^)
    _check(
        _refusal(by_ref, mint(test_keys()[0], wrong_aud)),
        Refusal.AUDIENCE,
        "audience",
        "aud does not match",
    )
    var empty_aud = with_member(good_claims(STATIC_ISSUER, "d"), "aud", JsonValue.empty_array())
    _check(
        _refusal(by_ref, mint(test_keys()[0], empty_aud)),
        Refusal.AUDIENCE,
        "audience",
        "aud does not match",
    )


# The allow-list of the canary deploy, whose job runs from a `workflow_run` of the release workflow on main: its token
# says `workflow_run`.
comptime _CANARY = """
[remote_operator]
issuer = "https://token.actions.githubusercontent.com"
audience = "hostkeeper-test"
repository_id = "1234567"
repository = "example-org/example-repo"
job_workflow_ref = ["example-org/example-repo/.github/workflows/ci-check.yml@refs/heads/main"]
environments = ["canary"]
event_names = ["workflow_run"]
"""
comptime _CANARY_ISSUER = "https://token.actions.githubusercontent.com"
comptime _CANARY_WORKFLOW = "example-org/example-repo/.github/workflows/ci-check.yml@refs/heads/main"


def _canary_claims(jti: String) raises -> JsonValue:
    var c = good_claims(_CANARY_ISSUER, jti)
    c = with_member(c, "repository_id", JsonValue.from_string("1234567"))
    c = with_member(c, "job_workflow_ref", JsonValue.from_string(_CANARY_WORKFLOW))
    return with_member(c, "event_name", JsonValue.from_string("workflow_run"))


# Proves the canary allow-list accepts the token of a `workflow_run` job of `ci-check.yml` on main in the `canary`
# environment, and refuses the same token as a `pull_request_target` (which runs fork code with secrets), as a `push`,
# of a `ci-check.yml` of another branch, and of another environment. Catches an event list that does not take
# `workflow_run`, one that takes any event, a workflow pin that does not include the ref.
def test_the_canary_allow_list_takes_a_workflow_run_and_not_a_pull_request_target() raises:
    var v = _verifier(_CANARY)
    _check_who(
        _accepted(v, mint(test_keys()[0], _canary_claims("ok"))),
        "ok",
        repository_id="1234567",
        workflow=_CANARY_WORKFLOW,
    )
    var event = "event_name does not match"
    _check(
        _refusal(
            v,
            mint(
                test_keys()[0],
                with_member(_canary_claims("a"), "event_name", JsonValue.from_string("pull_request_target")),
            ),
        ),
        Refusal.EVENT,
        "event",
        event,
    )
    _check(
        _refusal(
            v,
            mint(test_keys()[0], with_member(_canary_claims("b"), "event_name", JsonValue.from_string("push"))),
        ),
        Refusal.EVENT,
        "event",
        event,
    )
    var topic = "example-org/example-repo/.github/workflows/ci-check.yml@refs/heads/topic"
    _check(
        _refusal(
            v,
            mint(
                test_keys()[0],
                with_member(_canary_claims("c"), "job_workflow_ref", JsonValue.from_string(topic)),
            ),
        ),
        Refusal.WORKFLOW,
        "workflow",
        "job_workflow_ref does not match",
    )
    _check(
        _refusal(
            v,
            mint(
                test_keys()[0],
                with_member(_canary_claims("d"), "environment", JsonValue.from_string("release")),
            ),
        ),
        Refusal.ENVIRONMENT,
        "environment",
        "environment does not match",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
