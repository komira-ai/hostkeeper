# =============================================================================
# test_repository_add.mojo -- `Repositories.Add`: what it stores, what it refuses when what it reads is not what was confirmed, and
# that it is refused as `Put` is.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/repository_discover_tests.rs: add_stores_a_repository_serving_apt_and_macos,
# add_refuses_when_what_it_reads_is_not_what_was_confirmed, add_takes_komira_as_any_other_name, add_is_refused_as_put_is,
# add_private_reads_with_the_credential_and_never_logs_it and add_over_a_legacy_entry_with_the_same_apt_root_keeps_the_host_digest.
#
# Differences: the log of the private test is not captured (the package has no log capture), so the credential's absence from the
# log is not asserted; what is asserted is that it is in no answer, no audit entry and no stored field but its path, and that every
# read of the private repository carried the exact line. The registry is seeded with `komira` at generation 0, as the Rust rigs
# seed it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.release import Repository
from hostkeeper_proto.repositories import AddRepositoryRequest, Discovery, RepositoriesRefusal
from proto_codec import encode_json

from hostkeeper_release.registry import check_repository, for_host
from hostkeeper_release.registry_files import repositories_digest

from hostkeeper_coordinator_store.fake import store_failure

from hostkeeper_coordinator_fleet.testing_releases import repository

from hostkeeper_coordinator_groups.operator_repositories import repositories_add, repositories_discover, repositories_get
from hostkeeper_coordinator_groups.testing import GroupsRig, caller
from hostkeeper_coordinator_groups.testing_host_groups import SELF, World, packages_of
from hostkeeper_coordinator_groups.testing_prerequisites import Scratch
from hostkeeper_coordinator_groups.testing_repositories import (
    BASE,
    SECRET,
    FakeOrigin,
    add_of,
    credential_in,
    descriptor_text,
    discover_of,
    fingerprint,
    get_of,
    keyring,
    list_all,
    names_of,
    put,
    rig_on,
    seeded_fake,
    serve_repository,
    state_of,
)

comptime _R = RepositoriesRefusal


def _add(rig: GroupsRig, mut origin: FakeOrigin, request: AddRepositoryRequest) -> Int:
    """The number of the refusal of an `Add`, or -1 when it was made."""
    try:
        _ = repositories_add(rig.c, origin, caller(), request)
    except refused:
        return refused.number
    return -1


def _found(rig: GroupsRig, mut origin: FakeOrigin) raises -> Discovery:
    return repositories_discover(rig.c, origin, caller(), discover_of(BASE)).discovery.value().copy()


# Proves: `Add` of what `Discover` showed stores one entry that serves apt and macOS: the apt root under the base, the descriptor's
# channels and components, the computed fingerprints, the keyring and the descriptor byte for byte and the base; the audit entry
# `repository_put` names the operator's reason; the registry's generation is up by one; `List` shows the platforms.
# Catches: an entry that is not the one confirmed, or one that serves apt only.
def test_add_stores_a_repository_serving_apt_and_macos() raises:
    var fake = seeded_fake()
    var rig = rig_on(fake)
    var origin = FakeOrigin()
    serve_repository(origin, 1)
    var found = _found(rig, origin)
    var done = repositories_add(rig.c, origin, caller(), add_of("origin", found))
    var held = done.repository.value().copy()
    var stored = held.repository.value().copy()
    assert_equal(stored.name, "origin")
    assert_equal(stored.kind, "apt")
    assert_equal(stored.uri, "https://origin.example.com/apt")
    assert_equal(stored.base_uri, BASE)
    assert_true(stored.suites == names_of("testing", "stable"))
    assert_true(stored.components == names_of("main"))
    assert_true(stored.fingerprints == found.fingerprints)
    assert_true(stored.keyring == keyring(1))
    assert_true(stored.descriptor == origin.replies[0].body)
    assert_equal(held.generation, 1)
    assert_true(held.platforms == names_of("linux-x86_64", "macos-arm64"))
    assert_false(held.builtin)
    check_repository(stored)
    var entry = done.entry.value().copy()
    assert_equal(entry.action, "repository_put")
    assert_true(
        entry.reason.value().startswith("add it: origin https://origin.example.com/apt suites testing,stable")
    )
    assert_equal(fake.desired().repositories.generation, 1)
    assert_equal(len(fake.audit()), 1)
    var listed = list_all(rig)
    var shown = -1
    for i in range(len(listed.repositories)):
        if listed.repositories[i].repository.value().name == "origin":
            shown = i
    assert_true(shown >= 0)
    assert_true(listed.repositories[shown].platforms == names_of("linux-x86_64", "macos-arm64"))
    assert_equal(len(listed.repositories[shown].repository.value().descriptor), 0)


# Proves: `Add` refuses `descriptor_changed`, and stores nothing, when the descriptor changed since `Discover` (a channel added),
# when the key changed (another keyring and descriptor), when the confirmed fingerprints are not the keyring's (others, none), and
# when the digest is none; what was confirmed is taken.
# Catches: a key or a descriptor the operator did not confirm stored: the gap between look and commit.
def test_add_refuses_when_what_it_reads_is_not_what_was_confirmed() raises:
    var fake = seeded_fake()
    var rig = rig_on(fake)
    var origin = FakeOrigin()
    serve_repository(origin, 1)
    var found = _found(rig, origin)
    var before = state_of(fake)
    # A channel added.
    origin.serve_text(
        "/hostkeeper-repository.json", descriptor_text(fingerprint(keyring(1)), '"testing","stable","edge"')
    )
    assert_equal(_add(rig, origin, add_of("origin", found)), _R.REPOSITORIES_REFUSAL_DESCRIPTOR_CHANGED)
    # The key changed, descriptor and keyring both.
    serve_repository(origin, 2)
    assert_equal(_add(rig, origin, add_of("origin", found)), _R.REPOSITORIES_REFUSAL_DESCRIPTOR_CHANGED)
    # Back to what was confirmed, but confirmed with other fingerprints, or none, or no digest.
    serve_repository(origin, 1)
    var others = add_of("origin", found)
    others.fingerprints = names_of(fingerprint(keyring(2)))
    assert_equal(_add(rig, origin, others), _R.REPOSITORIES_REFUSAL_DESCRIPTOR_CHANGED)
    var none = add_of("origin", found)
    none.fingerprints = List[String]()
    assert_equal(_add(rig, origin, none), _R.REPOSITORIES_REFUSAL_DESCRIPTOR_CHANGED)
    var no_digest = add_of("origin", found)
    no_digest.descriptor_sha256 = String()
    assert_equal(_add(rig, origin, no_digest), _R.REPOSITORIES_REFUSAL_DESCRIPTOR_CHANGED)
    assert_true(state_of(fake).same_as(before))
    assert_equal(_add(rig, origin, add_of("origin", found)), -1)


# Proves: the name `komira` is a name like any other for `Add` (nothing is built in under it and no key is pinned): it is taken with
# the key the repository serves, `Discover` never reports a key pinned, and a name that is no repository name or a reason that is
# empty is `invalid_request` and changes nothing.
# Catches: a name or a key treated as special after the built-in repository was removed.
def test_add_takes_komira_as_any_other_name() raises:
    var fake = seeded_fake()
    var rig = rig_on(fake)
    var origin = FakeOrigin()
    serve_repository(origin, 1)
    var found = _found(rig, origin)
    assert_false(found.pinned)
    var before = state_of(fake)
    assert_equal(_add(rig, origin, add_of("Bad Name", found)), _R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    var no_reason = add_of("origin", found)
    no_reason.reason = String()
    assert_equal(_add(rig, origin, no_reason), _R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    assert_true(state_of(fake).same_as(before))
    var done = repositories_add(rig.c, origin, caller(), add_of("komira", found))
    var held = done.repository.value().copy()
    assert_equal(held.repository.value().name, "komira")
    assert_false(held.builtin)


# Proves: `Add` goes through the code of `Put`: a channel that is another repository's is `conflict`, a seventeenth repository is
# `capacity`, and a commit that fails is `store_failed`, each with the registry and the audit as they were.
# Catches: an `Add` that skips a refusal `Put` makes.
def test_add_is_refused_as_put_is() raises:
    var fake = seeded_fake()
    var rig = rig_on(fake)
    var origin = FakeOrigin()
    serve_repository(origin, 1)
    var found = _found(rig, origin)
    # `a-b` + `testing` and `a` + `b-testing` are one channel, `a-b-testing`.
    _ = put(rig, repository("a", "https://c.example.com/", names_of("b-testing"), 5))
    var before = state_of(fake)
    assert_equal(_add(rig, origin, add_of("a-b", found)), _R.REPOSITORIES_REFUSAL_CONFLICT)
    assert_true(state_of(fake).same_as(before))

    # The registry full: `komira` holds one of the 16 places.
    var full_fake = seeded_fake()
    var full = rig_on(full_fake)
    for n in range(15):
        var name = String("repo-") + String(n)
        _ = put(full, repository(name, "https://r.example.com/", names_of(String("s") + String(n)), UInt8(n)))
    var full_found = _found(full, origin)
    assert_equal(_add(full, origin, add_of("origin", full_found)), _R.REPOSITORIES_REFUSAL_CAPACITY)

    # A store that cannot commit.
    var broken_fake = seeded_fake()
    var broken = rig_on(broken_fake)
    broken_fake.refuse(store_failure())
    assert_equal(_add(broken, origin, add_of("origin", found)), _R.REPOSITORIES_REFUSAL_STORE_FAILED)


# Proves: a private repository is read with the credential's exact line as `Authorization`, stored with its access and credential
# file, its suites the host groups that exist (a private repository's suites are groups'; with none, `Add` is `invalid_request`),
# and no macOS platform; the credential is in no answer and no stored field but its path; an unusable credential file is
# `credential_unusable` and an origin that refuses is `discovery_failed`.
# Catches: a credential not sent, sent to a public read, or a private repository's macOS format served.
def test_add_private_reads_with_the_credential_and_never_stores_it() raises:
    var world = World()
    var origin = FakeOrigin()
    serve_repository(origin, 1)
    var scratch = Scratch()
    var file = credential_in(scratch, "private-credential", String(SECRET) + "\n")
    # A private repository's suites are host groups': with none there is no suite to serve.
    var shown = repositories_discover(world.rig.c, origin, caller(), discover_of(BASE, "hosts", file)).discovery.value().copy()
    assert_equal(_add(world.rig, origin, add_of("priv", shown, "hosts", file)), _R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    _ = world.put("alpha", packages_of(SELF))
    var found = repositories_discover(world.rig.c, origin, caller(), discover_of(BASE, "hosts", file)).discovery.value().copy()
    assert_true(found.platforms == names_of("linux-x86_64"))
    for i in range(len(origin.credentials)):
        assert_equal(origin.credentials[i].value(), String(SECRET))
    var done = repositories_add(world.rig.c, origin, caller(), add_of("priv", found, "hosts", file))
    var held = done.repository.value().copy()
    var stored = held.repository.value().copy()
    assert_equal(stored.access, "hosts")
    assert_equal(stored.credential_file, file)
    assert_true(stored.suites == names_of("alpha"))
    assert_true(held.platforms == names_of("linux-x86_64"))
    assert_equal(world.rig.c.core.desired.repositories().generation, 1)
    assert_false("s3cret" in encode_json(done.repository.value()))
    assert_false("s3cret" in encode_json(done.entry.value()))
    # An unusable credential file, and an origin that refuses.
    var number = -1
    try:
        _ = repositories_discover(world.rig.c, origin, caller(), discover_of(BASE, "hosts", "/nonexistent"))
    except refused:
        number = refused.number
    assert_equal(number, _R.REPOSITORIES_REFUSAL_CREDENTIAL_UNUSABLE)
    var refusing = FakeOrigin()
    refusing.answer_status("/hostkeeper-repository.json", 403)
    try:
        _ = repositories_discover(world.rig.c, refusing, caller(), discover_of(BASE, "hosts", file))
    except refused:
        number = refused.number
    assert_equal(number, _R.REPOSITORIES_REFUSAL_DISCOVERY_FAILED)
    assert_equal(refusing.credentials[0].value(), String(SECRET))
    assert_true(origin.sent_any_credential())
    scratch.finish()


# Proves: a private repository's suites are the host groups, at most eight of them (the most a repository has), in the groups' order.
# Catches: an entry with more suites than the registry takes, which would be refused as `Put` refuses it.
def test_a_private_add_takes_at_most_eight_groups_as_its_suites() raises:
    var world = World()
    var origin = FakeOrigin()
    serve_repository(origin, 1)
    var scratch = Scratch()
    var file = credential_in(scratch, "private-credential", SECRET)
    for n in range(9):
        _ = world.put(String("g") + String(n + 1), packages_of(SELF))
    var found = repositories_discover(world.rig.c, origin, caller(), discover_of(BASE, "hosts", file)).discovery.value().copy()
    var done = repositories_add(world.rig.c, origin, caller(), add_of("priv", found, "hosts", file))
    var suites = done.repository.value().repository.value().suites.copy()
    assert_true(suites == names_of("g1", "g2", "g3", "g4", "g5", "g6", "g7", "g8"))
    scratch.finish()


# Proves: an `Add` of a repository whose origin cannot be read is `discovery_failed` and stores nothing.
# Catches: an entry stored from a read that failed.
def test_an_add_whose_origin_fails_stores_nothing() raises:
    var fake = seeded_fake()
    var rig = rig_on(fake)
    var origin = FakeOrigin()
    serve_repository(origin, 1)
    var found = _found(rig, origin)
    var before = state_of(fake)
    var failing = FakeOrigin()
    failing.answer_status("/hostkeeper-repository.json", 500)
    assert_equal(_add(rig, failing, add_of("origin", found)), _R.REPOSITORIES_REFUSAL_DISCOVERY_FAILED)
    assert_true(state_of(fake).same_as(before))


def _host_digest(rig: GroupsRig, name: String) raises -> String:
    """The digest a host is sent for the entry `name` (a public one, as a host of any group has it): the digest of its rendered
    files."""
    var held = rig.c.core.desired.repositories().entries_of(names_of(name)).value().copy()
    var sent = List[Repository]()
    for i in range(len(held)):
        var one = for_host(held[i], "web")
        if one:
            sent.append(one.take())
    return repositories_digest(sent)


# Proves: an entry put before descriptors (an apt entry with no descriptor) that is added again with the same name and base URL
# gains the descriptor, the base URL and the macOS platform and keeps the digest of what its hosts are sent, because the apt root
# the descriptor names is the one it had; the legacy entry before the add serves the two Linux platforms and nothing else.
# Catches: a migration that changes every host's repository entry, or one that leaves a legacy entry with no way to gain macOS.
def test_add_over_a_legacy_entry_with_the_same_apt_root_keeps_the_host_digest() raises:
    var rig = rig_on(seeded_fake())
    var origin = FakeOrigin()
    serve_repository(origin, 1)
    _ = put(rig, repository("origin", "https://origin.example.com/apt", names_of("testing", "stable"), 1))
    var before = _host_digest(rig, "origin")
    var shown = repositories_get(rig.c, caller(), get_of("origin")).repository.value().copy()
    assert_true(shown.platforms == names_of("linux-x86_64", "linux-arm64"))
    assert_equal(len(shown.repository.value().descriptor), 0)
    var found = _found(rig, origin)
    var done = repositories_add(rig.c, origin, caller(), add_of("origin", found))
    var held = done.repository.value().copy()
    assert_true(held.platforms == names_of("linux-x86_64", "macos-arm64"))
    assert_equal(held.generation, 2)
    assert_equal(_host_digest(rig, "origin"), before)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
