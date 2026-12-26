# =============================================================================
# test_open.mojo -- Verifier.verify_open: the caller judges who the token's run is.
# =============================================================================
#
# The port of crates/hostkeeper-oidc/src/open_tests.rs: the allow-list's repository, workflow, ref and environment
# rules are not matched, the caller's RunJudge is asked about the token's run before the `jti` is spent, and every
# rule that does not name the run still holds. The Rust judge was a closure; here it is a struct that records what it
# was asked.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_oidc import AllowList, Refusal, RunJudge, Verified, Verifier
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
    without_member,
)

comptime _V = Verifier[FakeKeys, SpentInMemory, SettableClock]


struct _Admit(RunJudge):
    """A judge that admits every run and records what it was asked."""

    var asked: Int
    var repository: String

    def __init__(out self):
        self.asked = 0
        self.repository = String()

    def admits(mut self, who: Verified) raises Refusal:
        self.asked += 1
        if who.repository:
            self.repository = who.repository.value()


struct _Refuse(RunJudge):
    """A judge that refuses every run with the refusal `kind`."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def admits(mut self, who: Verified) raises Refusal:
        raise Refusal(self.kind)


def _verifier() raises -> _V:
    var keys = List[TestKey]()
    keys.append(test_keys()[0].copy())
    return _V(
        AllowList.parse(config_text(STATIC_ISSUER)),
        FakeKeys.always(jwks_of(keys)),
        30,
        SettableClock(NOW),
        SpentInMemory(),
    )


def _token(claims: JsonValue) raises -> String:
    return mint(test_keys()[0], claims)


def _open[J: RunJudge](mut v: _V, token: String, mut judge: J) raises -> Verified:
    """What `token` says of its run when `judge` admits it; raises with the refusal's text when it is refused."""
    try:
        return v.verify_open(token, judge)
    except e:
        raise Error(String("refused: ") + String(e))


def _open_refusal[J: RunJudge](mut v: _V, token: String, mut judge: J) raises -> Refusal:
    var caught = Optional[Refusal]()
    try:
        _ = v.verify_open(token, judge)
    except e:
        caught = Optional[Refusal](e)
    if not caught:
        raise Error(String("the token was accepted: ") + token)
    return caught.take()


def _file_refusal(mut v: _V, token: String) raises -> Refusal:
    var caught = Optional[Refusal]()
    try:
        _ = v.verify(token)
    except e:
        caught = Optional[Refusal](e)
    if not caught:
        raise Error(String("the token was accepted: ") + token)
    return caught.take()


def _file_accepted(mut v: _V, token: String) raises -> Verified:
    try:
        return v.verify(token)
    except e:
        raise Error(String("refused: ") + String(e))


def _stranger() raises -> JsonValue:
    """The claims of a run the allow-list file does not name: another repository, workflows, ref and environment."""
    var c = good_claims(STATIC_ISSUER, "stranger")
    c = with_member(c, "repository_id", JsonValue.from_string("999"))
    c = with_member(c, "repository", JsonValue.from_string("example-org/other"))
    c = with_member(
        c,
        "job_workflow_ref",
        JsonValue.from_string("example-org/other/.github/workflows/x.yml@refs/heads/dev"),
    )
    c = with_member(
        c,
        "workflow_ref",
        JsonValue.from_string("example-org/other/.github/workflows/y.yml@refs/heads/dev"),
    )
    c = with_member(c, "ref", JsonValue.from_string("refs/heads/dev"))
    return with_member(c, "environment", JsonValue.from_string("prod"))


# Proves a token of a repository, workflow, ref and environment the allow-list file does not name is checked all the
# same and says its run: the file mode refuses it as `repository`, the open mode asks the judge once, with the run,
# and returns every claim of the run, with no services and no host groups (the caller decides who may set what).
# Catches the file's identity rules applied in the open mode, the judge not asked, asked twice, or asked before the
# token is verified, and services read from the entry.
def test_a_run_the_file_does_not_name_is_judged_by_the_caller() raises:
    var v = _verifier()
    var stranger = _token(_stranger())
    assert_equal(_file_refusal(v, stranger).kind, Refusal.REPOSITORY)
    var judge = _Admit()
    var who = _open(v, stranger, judge)
    assert_equal(judge.asked, 1)
    assert_equal(judge.repository, "example-org/other")
    assert_equal(who.repository.value(), "example-org/other")
    assert_equal(who.repository_id, "999")
    assert_equal(who.workflow_ref.value(), "example-org/other/.github/workflows/y.yml@refs/heads/dev")
    assert_equal(who.job_workflow_ref, "example-org/other/.github/workflows/x.yml@refs/heads/dev")
    assert_equal(who.git_ref.value(), "refs/heads/dev")
    assert_equal(who.environment.value(), "prod")
    assert_false(Bool(who.services))
    assert_false(Bool(who.host_groups))
    assert_equal(who.entry, 0)


# Proves a token the caller refuses is refused as the caller says and its `jti` is not spent: the same token is
# admitted when the caller admits it, and refused `replayed` the time after. Catches the id spent before the caller
# is asked, so that a token a stranger minted for this audience leaves a trace.
def test_a_token_the_caller_refuses_is_not_spent() raises:
    var v = _verifier()
    var t = _token(good_claims(STATIC_ISSUER, "once"))
    var refuse = _Refuse(Refusal.WORKFLOW)
    var refused = _open_refusal(v, t, refuse)
    assert_equal(refused.kind, Refusal.WORKFLOW)
    assert_equal(refused.name(), "workflow")
    assert_equal(String(refused), "job_workflow_ref does not match")
    assert_equal(v.remembered(), 0)
    var admit = _Admit()
    var who = _open(v, t, admit)
    assert_equal(who.jti, "once")
    assert_equal(who.repository.value(), "example-org/example-repo")
    assert_equal(who.job_workflow_ref, WORKFLOW)
    assert_equal(v.remembered(), 1)
    var again = _open_refusal(v, t, admit)
    assert_equal(again.kind, Refusal.REPLAYED)
    assert_equal(again.name(), "replayed")
    # The Rust verifier asks the caller before it spends the id, so the replayed token is judged again.
    assert_equal(admit.asked, 2)


def _the_other_rule(claim: String, var value: JsonValue, kind: Int, name: String, text: String) raises:
    var v = _verifier()
    var judge = _Admit()
    var got = _open_refusal(v, _token(with_member(good_claims(STATIC_ISSUER, "x"), claim, value^)), judge)
    assert_equal(got.kind, kind)
    assert_equal(got.name(), name)
    assert_equal(String(got), text)
    assert_equal(judge.asked, 0)


# Proves the rules that do not name the run hold in the open check: the signature, issuer, audience, event, runner and
# the signed times (the judge is not asked of any, and nothing is spent), and a token with no `job_workflow_ref` is a
# missing claim. Catches an open check that skips them, which would hand the judge a run no issuer vouched for.
def test_the_other_rules_still_hold() raises:
    _the_other_rule(
        "iss", JsonValue.from_string(String(STATIC_ISSUER) + "/"), Refusal.ISSUER, "issuer", "iss does not match"
    )
    var signed = _verifier()
    var not_asked = _Admit()
    var header = JsonValue.empty_object()
    header.set_member("alg", JsonValue.from_string("RS256"))
    header.set_member("kid", JsonValue.from_string(test_keys()[0].kid))
    var forged = mint_with(test_keys()[1], header, good_claims(STATIC_ISSUER, "forged"))
    var bad = _open_refusal(signed, forged, not_asked)
    assert_equal(bad.kind, Refusal.BAD_SIGNATURE)
    assert_equal(bad.name(), "signature")
    assert_equal(String(bad), "the signature does not hold")
    assert_equal(not_asked.asked, 0)
    assert_equal(signed.remembered(), 0)
    _the_other_rule("aud", JsonValue.from_string("elsewhere"), Refusal.AUDIENCE, "audience", "aud does not match")
    _the_other_rule(
        "event_name", JsonValue.from_string("pull_request"), Refusal.EVENT, "event", "event_name does not match"
    )
    _the_other_rule(
        "runner_environment",
        JsonValue.from_string("self-hosted"),
        Refusal.RUNNER,
        "runner",
        "runner_environment does not match",
    )
    _the_other_rule("exp", JsonValue.from_i64(1), Refusal.EXPIRED, "expired", "the token has expired")
    var v = _verifier()
    var judge = _Admit()
    var got = _open_refusal(v, _token(without_member(good_claims(STATIC_ISSUER, "y"), "job_workflow_ref")), judge)
    assert_equal(got.kind, Refusal.MISSING_CLAIM)
    assert_equal(got.name(), "missing_claim")
    assert_equal(String(got), "claim job_workflow_ref is absent or has the wrong type")


# Proves a token missing the claims only a caller reads still verifies, with those left empty. Catches a claim the
# file mode needs (`ref`, `environment`) required in the open mode.
def test_the_claims_of_the_run_may_be_absent() raises:
    var v = _verifier()
    var c = good_claims(STATIC_ISSUER, "bare")
    var _names: List[String] = ["repository", "workflow_ref", "environment", "ref"]
    for name in _names:
        c = without_member(c, name)
    var judge = _Admit()
    var who = _open(v, _token(c), judge)
    assert_false(Bool(who.repository))
    assert_false(Bool(who.workflow_ref))
    assert_false(Bool(who.environment))
    assert_false(Bool(who.git_ref))
    assert_equal(who.job_workflow_ref, WORKFLOW)
    assert_equal(judge.asked, 1)


# Proves the file mode names the run too: a token it admits carries the repository claims. Catches the claims of the
# run left out of the file mode's answer.
def test_the_file_mode_names_the_run_as_well() raises:
    var v = _verifier()
    var who = _file_accepted(v, _token(good_claims(STATIC_ISSUER, "file")))
    assert_equal(who.repository.value(), "example-org/example-repo")
    assert_equal(who.repository_id, "4242")
    assert_equal(who.workflow_ref.value(), WORKFLOW_REF)
    assert_equal(who.environment.value(), "canary")
    assert_equal(who.sha.value(), "0123456789abcdef0123456789abcdef01234567")
    assert_equal(who.jti, "file")
    assert_true(who.entry == 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
