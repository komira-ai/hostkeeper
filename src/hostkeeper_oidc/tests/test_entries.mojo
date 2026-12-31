# =============================================================================
# test_entries.mojo -- tokens against an allow-list of several entries.
# =============================================================================
#
# The port of the verifier tests of crates/hostkeeper-oidc/src/tests_entries.rs: each token is admitted by the entry
# it matches and gets that entry's services and host groups, an entry cannot lend another its repository, workflow,
# ref, environment or event, and only the admitting entry spends the `jti`. The refusals are asserted by kind and by
# name; their texts are in test_verify_claims.mojo. The reading of the file is in test_allow_list_forms.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal

from json import JsonValue

from hostkeeper_oidc import AllowList, Refusal, Verified, Verifier
from hostkeeper_oidc.testing import FakeKeys, SettableClock, SpentInMemory
from hostkeeper_testkit import (
    TestKey,
    AUDIENCE,
    NOW,
    STATIC_ISSUER,
    WORKFLOW,
    good_claims,
    jwks_of,
    mint,
    test_keys,
    with_member,
)

comptime _V = Verifier[FakeKeys, SpentInMemory, SettableClock]
comptime _OTHER_WORKFLOW = "komira-ai/jobscheduler/.github/workflows/release.yml@refs/heads/main"


def _entry(header: String, id: String, workflow: String, extra: String) -> String:
    return (
        header
        + '\nissuer = "'
        + String(STATIC_ISSUER)
        + '"\naudience = "'
        + String(AUDIENCE)
        + '"\nrepository_id = "'
        + id
        + '"\njob_workflow_ref = ["'
        + workflow
        + '"]\nrefs = ["refs/heads/main"]\n'
        + extra
        + "\n"
    )


def _two_entries() -> String:
    return _entry("[[remote_operator]]", "4242", WORKFLOW, "") + _entry(
        "[[remote_operator]]",
        "777",
        _OTHER_WORKFLOW,
        'services = ["jobscheduler", "jobscheduler-worker"]',
    )


def _verifier(text: String) raises -> _V:
    """A verifier for the allow-list `text` over a source serving `k1`."""
    var keys = List[TestKey]()
    keys.append(test_keys()[0].copy())
    return _V(AllowList.parse(text), FakeKeys.always(jwks_of(keys)), 30, SettableClock(NOW), SpentInMemory())


def _first(jti: String) raises -> JsonValue:
    """The claims of a token from the first entry's repository."""
    return good_claims(STATIC_ISSUER, jti)


def _second(jti: String) raises -> JsonValue:
    """The claims of a token from the second entry's repository, workflow and ref."""
    var c = with_member(_first(jti), "repository_id", JsonValue.from_string("777"))
    c = with_member(c, "job_workflow_ref", JsonValue.from_string(_OTHER_WORKFLOW))
    return with_member(c, "ref", JsonValue.from_string("refs/heads/main"))


def _token(claims: JsonValue) raises -> String:
    return mint(test_keys()[0], claims)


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


def _list(items: Optional[List[String]]) -> String:
    """`items` as `none` for absent, else `[a, b]`."""
    if not items:
        return String("none")
    var out = String("[")
    var held = items.value().copy()
    for i in range(len(held)):
        if i > 0:
            out += ", "
        out += held[i]
    return out + "]"


def _replace(text: String, frm: String, to: String) raises -> String:
    var at = text.find(frm).or_else(-1)
    if at < 0:
        raise Error(frm + " is not in the text")
    var bytes = text.byte_length()
    return String(text[byte=0:at]) + to + String(text[byte = at + frm.byte_length() : bytes])


# Proves the single `[remote_operator]` table verifies as it always did: the token of the old form is admitted by
# entry 0 and says no services (None, which the coordinator reads as its legacy service). Catches an entry number
# or a services list invented for the one-table form.
def test_the_single_table_form_is_one_entry_that_names_no_services() raises:
    var v = _verifier(_entry("[remote_operator]", "4242", WORKFLOW, ""))
    var who = _accepted(v, _token(_first("a")))
    assert_equal(who.entry, 0)
    assert_equal(_list(who.services), "none")


# Proves a `services` list in the single table is carried to the verified token, and an empty list is carried as
# naming no service. Catches `services = []` read as the legacy service, or a list dropped.
def test_an_entry_may_name_its_services() raises:
    var some = _verifier(_entry("[remote_operator]", "4242", WORKFLOW, 'services = ["a", "b"]'))
    assert_equal(_list(_accepted(some, _token(_first("a"))).services), "[a, b]")
    var none = _verifier(_entry("[remote_operator]", "4242", WORKFLOW, "services = []"))
    assert_equal(_list(_accepted(none, _token(_first("a"))).services), "[]")


# Proves two entries admit a token of each, with its own entry number and services: the second's list does not leak
# to the first, and the first's absence of one does not widen the second. Catches the services of the wrong entry
# attached.
def test_each_token_gets_the_services_of_its_own_entry() raises:
    var v = _verifier(_two_entries())
    var a = _accepted(v, _token(_first("a")))
    assert_equal(a.entry, 0)
    assert_equal(_list(a.services), "none")
    var b = _accepted(v, _token(_second("b")))
    assert_equal(b.entry, 1)
    assert_equal(_list(b.services), "[jobscheduler, jobscheduler-worker]")


# Proves a token of entry B cannot obtain entry A's services: B's repository with A's workflow and A's repository with
# B's workflow are refused with the first entry's reason, B's repository and workflow at a ref only A lists is refused,
# the same token on B's own ref is admitted by B, and a token that matches neither is refused `repository`. Catches
# an entry whose repository and workflow are matched independently across entries.
def test_a_token_of_one_entry_cannot_borrow_the_other() raises:
    var text = _entry("[[remote_operator]]", "4242", WORKFLOW, "") + _replace(
        _entry("[[remote_operator]]", "777", _OTHER_WORKFLOW, ""),
        'refs = ["refs/heads/main"]',
        'refs = ["refs/heads/b"]',
    )
    var v = _verifier(text)
    var b_with_a_workflow = with_member(
        with_member(_first("1"), "repository_id", JsonValue.from_string("777")),
        "job_workflow_ref",
        JsonValue.from_string(WORKFLOW),
    )
    assert_equal(_refusal(v, _token(b_with_a_workflow)).kind, Refusal.REPOSITORY)
    var a_with_b_workflow = with_member(_first("2"), "job_workflow_ref", JsonValue.from_string(_OTHER_WORKFLOW))
    assert_equal(_refusal(v, _token(a_with_b_workflow)).kind, Refusal.WORKFLOW)
    # B's repository and workflow on A's ref: B's entry refuses the ref, A's the repository.
    assert_equal(_refusal(v, _token(_second("3"))).kind, Refusal.REPOSITORY)
    var on_b = with_member(_second("4"), "ref", JsonValue.from_string("refs/heads/b"))
    var who = _accepted(v, _token(on_b))
    assert_equal(who.entry, 1)
    assert_equal(_list(who.services), "none")
    var neither = with_member(_first("5"), "repository_id", JsonValue.from_string("5"))
    var refusal = _refusal(v, _token(neither))
    assert_equal(refusal.kind, Refusal.REPOSITORY)
    assert_equal(refusal.name(), "repository")


def _run(id: String, workflow: String, values: List[String], jti: String) raises -> String:
    """A token of repository `id` and `workflow` whose environment, ref and event are `values` (in that order)."""
    var c = with_member(_first(jti), "repository_id", JsonValue.from_string(id))
    c = with_member(c, "job_workflow_ref", JsonValue.from_string(workflow))
    c = with_member(c, "environment", JsonValue.from_string(values[0]))
    c = with_member(c, "ref", JsonValue.from_string(values[1]))
    c = with_member(c, "event_name", JsonValue.from_string(values[2]))
    return _token(c)


# Proves a token of one entry cannot borrow the other's environment, ref or event: entry A allows only environment
# `canary`, ref `refs/heads/main` and `push`; entry B only `release`, `refs/heads/b` and `workflow_dispatch`. A token of
# B's repository and workflow with any one of A's three values (the rest B's own) is refused, and so is A's with one of
# B's; with all of its own entry's values each is admitted by that entry. Catches the three rules matched across
# entries (the union of the two lists).
def test_no_entry_lends_its_environment_ref_or_event() raises:
    var a = _entry("[[remote_operator]]", "4242", WORKFLOW, 'environments = ["canary"]\nevent_names = ["push"]')
    var b = _replace(
        _entry(
            "[[remote_operator]]",
            "777",
            _OTHER_WORKFLOW,
            'environments = ["release"]\nevent_names = ["workflow_dispatch"]',
        ),
        'refs = ["refs/heads/main"]',
        'refs = ["refs/heads/b"]',
    )
    var v = _verifier(a + b)
    var own_a: List[String] = ["canary", "refs/heads/main", "push"]
    var own_b: List[String] = ["release", "refs/heads/b", "workflow_dispatch"]
    assert_equal(_accepted(v, _run("4242", WORKFLOW, own_a, "a")).entry, 0)
    assert_equal(_accepted(v, _run("777", _OTHER_WORKFLOW, own_b, "b")).entry, 1)
    for i in range(3):
        var b_with_a = own_b.copy()
        b_with_a[i] = own_a[i]
        _ = _refusal(v, _run("777", _OTHER_WORKFLOW, b_with_a, String("b-with-a") + String(i)))
        var a_with_b = own_a.copy()
        a_with_b[i] = own_b[i]
        _ = _refusal(v, _run("4242", WORKFLOW, a_with_b, String("a-with-b") + String(i)))


# Proves a token refused by every entry does not spend its `jti`, and the admitted one does: the same admitted token
# is then `replayed`. Catches the id spent by an entry that did not admit the token.
def test_only_the_admitting_entry_spends_the_jti() raises:
    var v = _verifier(_two_entries())
    var refused = _token(with_member(_second("shared"), "event_name", JsonValue.from_string("schedule")))
    assert_equal(_refusal(v, refused).kind, Refusal.REPOSITORY)
    var good = _token(_second("shared"))
    var who = _accepted(v, good)
    assert_equal(who.jti, "shared")
    assert_equal(who.entry, 1)
    assert_equal(who.repository_id, "777")
    assert_equal(who.job_workflow_ref, _OTHER_WORKFLOW)
    assert_equal(_list(who.services), "[jobscheduler, jobscheduler-worker]")
    assert_equal(_refusal(v, good).kind, Refusal.REPLAYED)


# Proves each token gets the `host_groups` of its own entry; one entry's list does not leak to the other. Catches
# the host groups of the wrong entry attached, or a list that survives into the next token.
def test_each_token_gets_the_host_groups_of_its_own_entry() raises:
    var text = _entry("[[remote_operator]]", "4242", WORKFLOW, 'host_groups = ["canary"]') + _entry(
        "[[remote_operator]]", "777", _OTHER_WORKFLOW, ""
    )
    var v = _verifier(text)
    var a = _accepted(v, _token(_first("a")))
    assert_equal(a.entry, 0)
    assert_equal(_list(a.host_groups), "[canary]")
    var b = _accepted(v, _token(_second("b")))
    assert_equal(b.entry, 1)
    assert_equal(_list(b.host_groups), "none")


# Proves a `host_groups` of the single table reaches the verified token as the file wrote it: absent is None, `[]` is
# Some of none, a list is in order, and a name is carried as written. Catches an absent key read as an empty list.
def test_an_entry_may_name_its_host_groups() raises:
    var absent = _verifier(_entry("[remote_operator]", "4242", WORKFLOW, ""))
    assert_equal(_list(_accepted(absent, _token(_first("a"))).host_groups), "none")
    var none = _verifier(_entry("[remote_operator]", "4242", WORKFLOW, "host_groups = []"))
    assert_equal(_list(_accepted(none, _token(_first("a"))).host_groups), "[]")
    var some = _verifier(_entry("[remote_operator]", "4242", WORKFLOW, 'host_groups = ["Canary", "fleet-2", "a--b"]'))
    assert_equal(_list(_accepted(some, _token(_first("a"))).host_groups), "[Canary, fleet-2, a--b]")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
