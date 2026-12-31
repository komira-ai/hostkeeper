# =============================================================================
# test_repositories_refusals.mojo -- every refusal of `Repositories` is the value that names its cause and changes nothing.
# =============================================================================
#
# Ports every_refusal_changes_nothing_and_says_its_cause of crates/hostkeeper-coordinator/src/operator_repositories_tests.rs, in
# three tests (the callers, the `Put`, the `Get` and `Remove`) so that each file and each test stays small.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.release import Repository
from hostkeeper_proto.repositories import (
    GetRepositoryRequest,
    ListRepositoriesRequest,
    PutRepositoryRequest,
    RemoveRepositoryRequest,
    RepositoriesRefusal,
)

from hostkeeper_coordinator_store.fake import Fake

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing_releases import komira, repository

from hostkeeper_coordinator_groups.operator_repositories import (
    RepositoriesRefused,
    repositories_get,
    repositories_list,
    repositories_put,
    repositories_remove,
)
from hostkeeper_coordinator_groups.testing import GroupsRig, caller
from hostkeeper_coordinator_groups.testing_repositories import (
    REASON,
    Standing,
    fingerprint,
    get_of,
    keyring,
    names_of,
    put,
    put_of,
    remove_of,
    rig_on,
    seeded_fake,
    state_of,
)

comptime _R = RepositoriesRefusal
comptime NONE: Int = -1


def _put(rig: GroupsRig, who: Caller, request: PutRepositoryRequest) -> Int:
    try:
        _ = repositories_put(rig.c, who, request)
    except refused:
        return refused.number
    return NONE


def _get(rig: GroupsRig, who: Caller, request: GetRepositoryRequest) -> Int:
    try:
        _ = repositories_get(rig.c, who, request)
    except refused:
        return refused.number
    return NONE


def _remove(rig: GroupsRig, who: Caller, request: RemoveRepositoryRequest) -> Int:
    try:
        _ = repositories_remove(rig.c, who, request)
    except refused:
        return refused.number
    return NONE


def _list(rig: GroupsRig, who: Caller) -> Int:
    try:
        _ = repositories_list(rig.c, who, ListRepositoriesRequest())
    except refused:
        return refused.number
    return NONE


def _rig(fake: Fake) raises -> GroupsRig:
    """A rig whose registry holds `komira`, `spare` (which a service names) and `a`."""
    var rig = rig_on(fake, 'repository = "spare"')
    _ = put(rig, repository("spare", "https://spare.example.com/", names_of("x"), 2))
    _ = put(rig, repository("a", "https://a.example.com/", names_of("b-c"), 5))
    return rig^


def _same(fake: Fake, before: Standing) -> Bool:
    return state_of(fake).same_as(before)


# Proves: a refusal is written as its number.
# Catches: a refusal that cannot be logged.
def test_a_refusal_is_written_as_its_number() raises:
    assert_equal(String(RepositoriesRefused(3)), "repositories refusal 3")
    assert_equal(RepositoriesRefused(7).refusal().number(), 7)


# Proves: every method of `Repositories` is `forbidden` for a CI token and `unauthorized` for no token, before the request is
# looked at.
# Catches: a call a CI token or an anonymous caller can make, or one that changes something before it judges the caller.
def test_every_method_refuses_a_ci_token_and_no_token() raises:
    var fake = seeded_fake()
    var rig = _rig(fake)
    var before = state_of(fake)
    for round in range(2):
        var who = Caller.ci()
        var wanted = _R.REPOSITORIES_REFUSAL_FORBIDDEN
        if round == 1:
            who = Caller.anonymous()
            wanted = _R.REPOSITORIES_REFUSAL_UNAUTHORIZED
        assert_equal(_put(rig, who, put_of(komira(1))), wanted)
        assert_equal(_get(rig, who, get_of("komira")), wanted)
        assert_equal(_list(rig, who), wanted)
        assert_equal(_remove(rig, who, remove_of("spare")), wanted)
        assert_true(_same(fake, before))


# Proves: a `Put` is `invalid_request` for a reason that is empty, blank, holds a control character or is 257 bytes, for no
# repository, and for a kind, a URI, a suite, a component, a fingerprint, a name or a keyring of the wrong size; `keyring_invalid`
# for bytes that are no keyring, a fingerprint the keyring lacks, and a key none of whose fingerprints is listed; `conflict` for a
# channel that is another repository's (`a-b` + `c` and `a` + `b-c` are one channel, `a-b-c`); none changes the registry or the
# audit.
# Catches: a refusal that changes the registry or writes an audit entry, a keyring fault answered as another value.
def test_a_put_that_breaks_a_rule_is_refused_and_changes_nothing() raises:
    var fake = seeded_fake()
    var rig = _rig(fake)
    var before = state_of(fake)
    var me = caller()
    var reasons = names_of("", "  ", "line\nbreak", "x" * 257)
    for i in range(len(reasons)):
        var request = put_of(komira(1))
        request.reason = reasons[i].copy()
        assert_equal(_put(rig, me, request), _R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
        assert_true(_same(fake, before))
    assert_equal(
        _put(rig, me, PutRepositoryRequest(Optional[Repository](), String(REASON))),
        _R.REPOSITORIES_REFUSAL_INVALID_REQUEST,
    )
    assert_true(_same(fake, before))
    for which in range(8):
        var bad = komira(1)
        if which == 0:
            bad.kind = "rpm"
        elif which == 1:
            bad.uri = "http://packages.example.com/"
        elif which == 2:
            bad.suites = names_of("Stable")
        elif which == 3:
            bad.components = List[String]()
        elif which == 4:
            bad.fingerprints = names_of("abc")
        elif which == 5:
            bad.name = "Komira"
        elif which == 6:
            bad.keyring = List[UInt8]()
        else:
            bad.keyring = List[UInt8](length=64 * 1024 + 1, fill=0)
        assert_equal(_put(rig, me, put_of(bad)), _R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
        assert_true(_same(fake, before))
    var not_a_keyring = komira(1)
    not_a_keyring.keyring = List[UInt8]()
    not_a_keyring.keyring.append(1)
    not_a_keyring.keyring.append(2)
    not_a_keyring.keyring.append(3)
    assert_equal(_put(rig, me, put_of(not_a_keyring)), _R.REPOSITORIES_REFUSAL_KEYRING_INVALID)
    var wrong_print = komira(1)
    wrong_print.fingerprints = names_of(fingerprint(keyring(9)))
    assert_equal(_put(rig, me, put_of(wrong_print)), _R.REPOSITORIES_REFUSAL_KEYRING_INVALID)
    var unlisted = komira(1)
    unlisted.keyring.extend(keyring(8))
    assert_equal(_put(rig, me, put_of(unlisted)), _R.REPOSITORIES_REFUSAL_KEYRING_INVALID)
    var clashing = repository("a-b", "https://c.example.com/", names_of("c"), 6)
    assert_equal(_put(rig, me, put_of(clashing)), _R.REPOSITORIES_REFUSAL_CONFLICT)
    assert_true(_same(fake, before))


# Proves: `Get` and `Remove` are `invalid_request` for a name that is no repository name and for a `Remove` with no reason,
# `unknown_repository` for a name not held, and `in_use` for the repositories a service names (`spare`, and `komira`, which the
# services name by default); none changes the registry or the audit.
# Catches: a removal of a repository a service names, a refusal that changes something.
def test_a_get_or_remove_that_breaks_a_rule_is_refused_and_changes_nothing() raises:
    var fake = seeded_fake()
    var rig = _rig(fake)
    var before = state_of(fake)
    var me = caller()
    var bad_names = names_of("Bad Name", "")
    for i in range(len(bad_names)):
        assert_equal(_get(rig, me, get_of(bad_names[i])), _R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
        assert_equal(_remove(rig, me, remove_of(bad_names[i])), _R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    var no_reason = remove_of("spare")
    no_reason.reason = String()
    assert_equal(_remove(rig, me, no_reason), _R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    assert_equal(_get(rig, me, get_of("absent")), _R.REPOSITORIES_REFUSAL_UNKNOWN_REPOSITORY)
    assert_equal(_remove(rig, me, remove_of("absent")), _R.REPOSITORIES_REFUSAL_UNKNOWN_REPOSITORY)
    assert_equal(_remove(rig, me, remove_of("spare")), _R.REPOSITORIES_REFUSAL_IN_USE)
    assert_equal(_remove(rig, me, remove_of("komira")), _R.REPOSITORIES_REFUSAL_IN_USE)
    assert_true(_same(fake, before))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
