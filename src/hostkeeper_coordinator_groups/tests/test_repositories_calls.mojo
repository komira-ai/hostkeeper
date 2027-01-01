# =============================================================================
# test_repositories_calls.mojo -- `Repositories` Put, Get, List and Remove: what they answer and audit, a rotation of a key, the
# repositories a service names that the registry lacks, a commit that fails, and a restart.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/operator_repositories_tests.rs: put_get_list_and_remove_round_trip_and_are_audited,
# a_coordinator_with_no_repository_lists_none, a_put_of_a_name_the_registry_holds_rotates_its_key,
# list_names_the_repositories_services_name_that_the_registry_lacks, a_seventeenth_repository_is_capacity_and_a_replacement_is_not,
# a_commit_that_fails_changes_nothing_and_a_resend_lands, and the fake's half of a_restart_keeps_the_registry_on_the_fake_and_on_the_files.
# The refusals of every call are test_repositories_refusals.mojo's.
#
# Not ported: the files' half of the restart test (the repositories file next to the state file is the files backend's, which the
# Mojo coordinator does not have), and the test of the CLI's discovery flags.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.release import Repository
from hostkeeper_proto.repositories import RemoveRepositoryRequest, RepositoriesRefusal
from proto_codec import encode_json

from hostkeeper_release.keyring import keyring_sha256

from hostkeeper_coordinator_store.fake import Fake, audit_failure, store_failure

from hostkeeper_coordinator_fleet.testing_releases import komira, repository

from hostkeeper_coordinator_groups.operator_repositories import repositories_get, repositories_put, repositories_remove
from hostkeeper_coordinator_groups.testing import GroupsRig, caller
from hostkeeper_coordinator_groups.testing_repositories import (
    REASON,
    fingerprint,
    get_of,
    keyring,
    list_all,
    names_of,
    put,
    put_of,
    registered,
    remove_of,
    rig_on,
    seeded_fake,
    state_of,
)

comptime _R = RepositoriesRefusal


def _refused(rig: GroupsRig, request: RemoveRepositoryRequest) -> Int:
    try:
        _ = repositories_remove(rig.c, caller(), request)
    except refused:
        return refused.number
    return -1


def _put_number(rig: GroupsRig, repository: Repository) -> Int:
    """The number of the refusal of a `Put` of `repository`, or -1 when it was made."""
    try:
        _ = repositories_put(rig.c, caller(), put_of(repository))
    except refused:
        return refused.number
    return -1


def _get_number(rig: GroupsRig, name: String) -> Int:
    """The number of the refusal of a `Get` of `name`, or -1 when it was made."""
    try:
        _ = repositories_get(rig.c, caller(), get_of(name))
    except refused:
        return refused.number
    return -1


def _last_entry(rig: GroupsRig) raises -> Tuple[String, String]:
    """The newest audit entry: its action and reason."""
    var all = rig.c.core.ops.audit_after(0)
    var last = all[len(all) - 1].copy()
    return (last.action.copy(), last.reason.or_else(String()))


# Proves: `Put` replaces `komira` at generation 1 and answers it with its keyring and the audit entry `repository_put` whose
# reason is the operator's, then the name, URI, suites and fingerprints; `Get` answers it with its keyring, `List` without it but
# with its SHA-256, the registry's generation and the services of the rollout file that name it; a second repository raises the
# generation to 2; `Remove` of it answers generation 3 and the entry `repository_remove` with its name, and `List` shows the one
# left.
# Catches: a registry that is not changed by a put, a keyring in the list, a generation that does not move on a remove, a change
# with no audit entry or one that does not say what changed.
def test_put_get_list_and_remove_round_trip_and_are_audited() raises:
    var rig = rig_on(seeded_fake())
    # The registry the rig starts from holds `komira` at generation 0, as an `Add` of it leaves.
    var fresh = list_all(rig)
    assert_equal(fresh.generation, 0)
    assert_equal(len(fresh.unregistered), 0)
    assert_equal(len(fresh.repositories), 1)
    var added = fresh.repositories[0].copy()
    assert_false(added.builtin)
    assert_equal(added.generation, 0)
    assert_true(added.services == names_of("db", "web"))
    assert_true(added.platforms == names_of("linux-x86_64", "linux-arm64", "macos-arm64"))

    var done = put(rig, komira(1))
    var held = done.repository.value().copy()
    assert_equal(encode_json(held.repository.value()), encode_json(komira(1)))
    assert_equal(held.generation, 1)
    assert_equal(held.keyring_sha256, keyring_sha256(komira(1).keyring))
    assert_true(held.services == names_of("db", "web"))
    var entry = done.entry.value().copy()
    assert_equal(entry.action, "repository_put")
    assert_equal(
        entry.reason.value(),
        String(REASON)
        + ": komira https://packages.example.com/apt suites testing,stable fingerprints "
        + fingerprint(komira(1).keyring),
    )
    assert_equal(_last_entry(rig)[0], "repository_put")

    var got = repositories_get(rig.c, caller(), get_of("komira"))
    assert_equal(encode_json(got.repository.value()), encode_json(held))

    var listed = list_all(rig)
    assert_equal(listed.generation, 1)
    assert_equal(len(listed.unregistered), 0)
    var bare = held.copy()
    var bare_repository = bare.repository.value().copy()
    bare_repository.keyring = List[UInt8]()
    bare_repository.descriptor = List[UInt8]()
    bare.repository = Optional[Repository](bare_repository^)
    assert_equal(len(listed.repositories), 1)
    assert_equal(encode_json(listed.repositories[0]), encode_json(bare))

    var spare = repository("spare", "https://spare.example.com/", names_of("x"), 2)
    assert_equal(put(rig, spare).repository.value().generation, 2)
    var removed = repositories_remove(rig.c, caller(), remove_of("spare"))
    assert_equal(removed.generation, 3)
    assert_equal(removed.entry.value().action, "repository_remove")
    assert_equal(_last_entry(rig)[1], "retired: spare")
    var after = list_all(rig)
    assert_equal(after.generation, 3)
    assert_equal(len(after.repositories), 1)


# Proves: a coordinator that was given no repository lists none, with no repository built in: the generation is 0, and `Get` and
# `Remove` of `komira` are `unknown_repository`.
# Catches: a repository answered from the coordinator's code instead of the registry.
def test_a_coordinator_with_no_repository_lists_none() raises:
    var fake = Fake()
    var rig = GroupsRig(fake.copy())
    rig.at(2000)
    var listed = list_all(rig)
    assert_equal(listed.generation, 0)
    assert_equal(len(listed.repositories), 0)
    assert_equal(len(listed.unregistered), 0)
    assert_equal(_get_number(rig, "komira"), _R.REPOSITORIES_REFUSAL_UNKNOWN_REPOSITORY)
    assert_equal(_refused(rig, remove_of("komira")), _R.REPOSITORIES_REFUSAL_UNKNOWN_REPOSITORY)
    assert_true(fake.desired().repositories.generation == 0)
    assert_equal(len(fake.desired().repositories.entries), 0)


# Proves: a `Put` of a name the registry holds with another keyring and fingerprints replaces it (a key rotation): `Get` answers the
# new keyring and the generation of the put, the other repositories keep theirs, and the generation went up by one.
# Catches: a rotation that keeps the old key, or that moves another repository's generation.
def test_a_put_of_a_name_the_registry_holds_rotates_its_key() raises:
    var rig = rig_on(seeded_fake())
    _ = put(rig, komira(1))
    _ = put(rig, repository("spare", "https://spare.example.com/", names_of("x"), 2))
    _ = put(rig, komira(3))
    var rotated = registered(rig, "komira")
    assert_equal(encode_json(rotated.repository.value()), encode_json(komira(3)))
    assert_equal(rotated.generation, 3)
    assert_equal(registered(rig, "spare").generation, 2)
    assert_equal(list_all(rig).generation, 3)


# Proves: `List` names the repositories the rollout file's services name that the registry lacks, each once and in order, and none
# once they are put.
# Catches: an unregistered repository that is not shown, which is why a host is sent none.
def test_list_names_the_repositories_services_name_that_the_registry_lacks() raises:
    var rig = rig_on(seeded_fake(), 'repository = "other"')
    # The registry holds `komira`, so only the repository it does not hold is lacking.
    assert_true(list_all(rig).unregistered == names_of("other"))
    _ = put(rig, repository("other", "https://o.example.com/", names_of("x"), 2))
    assert_equal(len(list_all(rig).unregistered), 0)


# Proves: a new name at 16 repositories is `capacity` and a replacement at 16 is taken, with the registry unchanged by the
# refusal.
# Catches: a cap that is not held, or one that counts a replacement.
def test_a_seventeenth_repository_is_capacity_and_a_replacement_is_not() raises:
    var fake = seeded_fake()
    var rig = rig_on(fake)
    # `komira` holds one of the 16 places.
    for n in range(15):
        var name = String("repo-") + String(n)
        _ = put(rig, repository(name, "https://r.example.com/", names_of(String("s") + String(n)), UInt8(n)))
    var before = state_of(fake)
    var new = repository("repo-new", "https://r.example.com/", names_of("new"), 1)
    assert_equal(_put_number(rig, new), _R.REPOSITORIES_REFUSAL_CAPACITY)
    assert_true(state_of(fake).same_as(before))
    _ = put(rig, repository("repo-3", "https://r.example.com/", names_of("s3"), 77))


# Proves: a commit that fails is `store_failed` and one whose audit line cannot be kept is `audit_unavailable`, for `Put` and for
# `Remove`, and each leaves the registry in memory and in the store as it was; once the store takes commits again the same call
# lands.
# Catches: a registry that stands in memory after a commit that failed.
def test_a_commit_that_fails_changes_nothing_and_a_resend_lands() raises:
    var fake = seeded_fake()
    var rig = rig_on(fake)
    _ = put(rig, repository("spare", "https://spare.example.com/", names_of("x"), 2))
    var before = state_of(fake)
    for round in range(2):
        var wanted = _R.REPOSITORIES_REFUSAL_STORE_FAILED
        if round == 0:
            fake.refuse(store_failure())
        else:
            wanted = _R.REPOSITORIES_REFUSAL_AUDIT_UNAVAILABLE
            fake.refuse(audit_failure())
        assert_equal(_put_number(rig, komira(1)), wanted)
        assert_equal(_refused(rig, remove_of("spare")), wanted)
        assert_true(state_of(fake).same_as(before))
        assert_equal(list_all(rig).generation, 1)
    fake.heal()
    _ = put(rig, komira(1))
    assert_equal(list_all(rig).generation, 2)


# Proves: a coordinator started again on what the store holds has the registry, its generation and each repository's generation, and
# its next `Put` is the generation after.
# Catches: a registry that is kept in memory only.
def test_a_restart_keeps_the_registry_on_the_fake() raises:
    var fake = seeded_fake()
    var rig = rig_on(fake)
    _ = put(rig, komira(1))
    _ = put(rig, repository("spare", "https://spare.example.com/", names_of("x"), 2))
    rig.restart()
    var listed = list_all(rig)
    assert_equal(listed.generation, 2)
    assert_equal(len(listed.repositories), 2)
    assert_equal(listed.repositories[0].generation, 1)
    assert_equal(listed.repositories[1].generation, 2)
    var next = put(rig, komira(3))
    assert_equal(next.repository.value().generation, 3)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
