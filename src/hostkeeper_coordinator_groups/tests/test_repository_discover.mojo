# =============================================================================
# test_repository_discover.mojo -- `Discover` of `Repositories`: what a read of a repository's descriptor and key shows, and what it
# refuses.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/repository_discover_tests.rs: discover_reports_platforms_channels_and_computed_fingerprints,
# discover_refuses_a_descriptor_whose_fingerprints_differ_from_its_keyring, discover_refuses_a_redirect_a_404_and_an_oversize_body,
# the bound half of the_bound_and_the_deadline_are_the_ones_the_coordinator_is_given, and discover_refuses_what_is_no_request. A new
# behaviour test adds the subkeys of a key. The `Add` tests are test_repository_add.mojo's.
#
# Not ported: the deadline half of the bound-and-deadline test and the cases of a connection that never answers and a silent origin
# (they ran on tokio's paused clock against a stream that never writes; the deadline here is the one the client gives the request,
# whose test is in test_origin_https.mojo, and the read of it by the discovery is shown by `withins`); the TLS server of the Rust is
# the fake origin of testing_repositories.mojo, so the cases of a certificate are the client's, in test_origin_https.mojo;
# the_discovery_flags_default_to_the_documented_values_and_are_bounded is the command line's, which is not ported.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.repositories import DiscoverRepositoryRequest, RepositoriesRefusal

from hostkeeper_release.keyring import keyring_keys, keyring_sha256
from hostkeeper_release.registry import MAX_KEYRING


from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_groups.operator_repositories import repositories_add, repositories_discover
from hostkeeper_coordinator_groups.repository_origin import NoOrigin
from hostkeeper_coordinator_groups.seams import ReadError
from hostkeeper_coordinator_groups.testing import GroupsRig, caller
from hostkeeper_coordinator_groups.testing_repositories import (
    BASE,
    FakeOrigin,
    add_of,
    descriptor_text,
    discover_of,
    fingerprint,
    keyring,
    keyring_with_subkey,
    names_of,
    rig_on,
    seeded_fake,
    serve_repository,
    state_of,
)

comptime _R = RepositoriesRefusal


def _discover(rig: GroupsRig, mut origin: FakeOrigin, request: DiscoverRepositoryRequest) -> Int:
    try:
        _ = repositories_discover(rig.c, origin, caller(), request)
    except refused:
        return refused.number
    return -1


# Proves: `Discover` answers what the descriptor says (name, description, channels), the platforms (the Linux one its apt format
# names and the Mac's), the macOS packages it maps, the fingerprint and user ids computed from the keyring it names, and the SHA-256
# of the descriptor and of the keyring; no key is reported pinned; and it reads exactly the descriptor and the keyring, once each,
# with no credential, and changes nothing.
# Catches: a fingerprint taken from the descriptor instead of the keyring, a platform list that ignores the formats, or a read that
# sends a credential to a public repository.
def test_discover_reports_platforms_channels_and_computed_fingerprints() raises:
    var fake = seeded_fake()
    var rig = rig_on(fake)
    var origin = FakeOrigin()
    serve_repository(origin, 1)
    var before = state_of(fake)
    var found = repositories_discover(rig.c, origin, caller(), discover_of(BASE)).discovery.value().copy()
    var ring = keyring(1)
    assert_equal(found.name, "origin")
    assert_equal(found.description, "an origin")
    assert_true(found.channels == names_of("testing", "stable"))
    assert_true(found.platforms == names_of("linux-x86_64", "macos-arm64"))
    assert_true(found.macos_packages == names_of("hello"))
    assert_true(found.fingerprints == names_of(fingerprint(ring)))
    assert_equal(len(found.user_ids), 0)
    assert_equal(found.keyring_sha256, keyring_sha256(ring))
    assert_equal(found.descriptor_sha256, keyring_sha256(origin.replies[0].body))
    assert_false(found.pinned)
    assert_equal(len(origin.heard), 2)
    assert_equal(origin.heard[0], "origin.example.com/hostkeeper-repository.json")
    assert_equal(origin.heard[1], "origin.example.com/apt/key.gpg")
    assert_false(origin.sent_any_credential())
    assert_true(state_of(fake).same_as(before))


# Proves: a descriptor that claims a fingerprint the keyring does not hold is refused `descriptor_invalid`, as is one that is no
# descriptor, a higher version, and a keyring that is no keyring; none changes anything.
# Catches: a descriptor's claim trusted over the keyring's bytes.
def test_discover_refuses_a_descriptor_whose_fingerprints_differ_from_its_keyring() raises:
    var rig = rig_on(seeded_fake())
    var origin = FakeOrigin()
    serve_repository(origin, 1)
    origin.serve_text("/hostkeeper-repository.json", descriptor_text(fingerprint(keyring(2))))
    assert_equal(_discover(rig, origin, discover_of(BASE)), _R.REPOSITORIES_REFUSAL_DESCRIPTOR_INVALID)
    origin.serve_text("/hostkeeper-repository.json", "{}")
    assert_equal(_discover(rig, origin, discover_of(BASE)), _R.REPOSITORIES_REFUSAL_DESCRIPTOR_INVALID)
    origin.serve_text("/hostkeeper-repository.json", '{"version":2}')
    assert_equal(_discover(rig, origin, discover_of(BASE)), _R.REPOSITORIES_REFUSAL_DESCRIPTOR_INVALID)
    origin.serve_text("/hostkeeper-repository.json", descriptor_text(fingerprint(keyring(1))))
    var broken = List[UInt8]()
    broken.append(1)
    broken.append(2)
    broken.append(3)
    origin.serve("/apt/key.gpg", broken^)
    assert_equal(_discover(rig, origin, discover_of(BASE)), _R.REPOSITORIES_REFUSAL_DESCRIPTOR_INVALID)


# Proves: the fingerprints `Discover` computes are each primary key's, then its subkeys' in the keyring's order, and a descriptor may
# claim any of them.
# Catches: a subkey left out of the fingerprints the operator confirms, or a descriptor that names one refused.
def test_discover_lists_the_subkeys_of_a_key_and_accepts_a_descriptor_naming_one() raises:
    var rig = rig_on(seeded_fake())
    var origin = FakeOrigin()
    var ring = keyring_with_subkey(1, 2)
    var keys = keyring_keys(ring)
    var subkey = keys[0].subkeys[0].copy()
    origin.serve("/apt/key.gpg", ring^)
    origin.serve_text("/hostkeeper-repository.json", descriptor_text(subkey))
    var found = repositories_discover(rig.c, origin, caller(), discover_of(BASE)).discovery.value().copy()
    assert_true(found.fingerprints == names_of(keys[0].fingerprint, subkey))


# Proves: a read the coordinator cannot make is `discovery_failed`, whatever the cause: a redirect, a 404, a 500, no
# `Content-Length`, a descriptor over the bound, a keyring over 64 KiB or missing, a refused connection, a read that is too slow and
# no origin client.
# Catches: a redirect followed off the repository, a body read past its bound, or a failure answered as a valid repository.
def test_discover_refuses_a_redirect_a_404_and_an_oversize_body() raises:
    var rig = rig_on(seeded_fake())
    for which in range(7):
        var origin = FakeOrigin()
        var target = String("/hostkeeper-repository.json")
        if which == 0:
            origin.answer_status(target, 302)
        elif which == 1:
            origin.answer_status(target, 404)
        elif which == 2:
            origin.answer_status(target, 500)
        elif which == 3:
            origin.fail_with(target, ReadError(ReadError.NO_LENGTH))
        elif which == 4:
            origin.serve(target, List[UInt8](length=65_537, fill=UInt8(120)))
        elif which == 5:
            origin.fail_with(target, ReadError(ReadError.CONNECT))
        else:
            origin.fail_with(target, ReadError(ReadError.TIMED_OUT))
        assert_equal(_discover(rig, origin, discover_of(BASE)), _R.REPOSITORIES_REFUSAL_DISCOVERY_FAILED)
    # The keyring: missing, and one over the bound of a keyring.
    var no_keyring = FakeOrigin()
    serve_repository(no_keyring, 1)
    no_keyring.answer_status("/apt/key.gpg", 404)
    assert_equal(_discover(rig, no_keyring, discover_of(BASE)), _R.REPOSITORIES_REFUSAL_DISCOVERY_FAILED)
    var big = FakeOrigin()
    serve_repository(big, 1)
    big.serve("/apt/key.gpg", List[UInt8](length=MAX_KEYRING + 1, fill=UInt8(107)))
    assert_equal(_discover(rig, big, discover_of(BASE)), _R.REPOSITORIES_REFUSAL_DISCOVERY_FAILED)
    # No origin client at all.
    var none = NoOrigin()
    var number = -1
    try:
        _ = repositories_discover(rig.c, none, caller(), discover_of(BASE))
    except refused:
        number = refused.number
    assert_equal(number, _R.REPOSITORIES_REFUSAL_DISCOVERY_FAILED)


# Proves: the descriptor's size bound and the deadline are the coordinator's own settings: a descriptor of 100 bytes is refused with
# a bound of 50, and is read with a bound of its length; the read is made within the deadline the coordinator is given, and the
# keyring within the bound of a keyring.
# Catches: `--repository-descriptor-max-bytes` and `--repository-discover-secs` that do not reach the read.
def test_the_bound_and_the_deadline_are_the_ones_the_coordinator_is_given() raises:
    var rig = rig_on(seeded_fake())
    var origin = FakeOrigin()
    serve_repository(origin, 1)
    var length = len(origin.replies[0].body)
    rig.c = rig.c^.with_discovery(20, length - 1)
    assert_equal(_discover(rig, origin, discover_of(BASE)), _R.REPOSITORIES_REFUSAL_DISCOVERY_FAILED)
    rig.c = rig.c^.with_discovery(7, length)
    assert_equal(_discover(rig, origin, discover_of(BASE)), -1)
    assert_equal(origin.maxes[len(origin.maxes) - 2], length)
    assert_equal(origin.maxes[len(origin.maxes) - 1], MAX_KEYRING)
    assert_equal(origin.withins[len(origin.withins) - 2], 7)
    assert_equal(origin.withins[len(origin.withins) - 1], 7)


# Proves: a URL that is no repository base (`http://`, a trailing `/`, a query), a private request with no credential file, a public
# one that names one, and an access that is neither are `invalid_request`; CI's token and none are `forbidden` and `unauthorized`,
# for `Discover` and `Add`; and no request reached the origin.
# Catches: a URL the origin client cannot judge handed to it, or a credential sent where it was not asked for.
def test_discover_refuses_what_is_no_request() raises:
    var rig = rig_on(seeded_fake())
    var origin = FakeOrigin()
    serve_repository(origin, 1)
    var bases = names_of("http://origin.example.com", "https://origin.example.com/", "https://origin.example.com?x=1", "")
    for i in range(len(bases)):
        assert_equal(_discover(rig, origin, discover_of(bases[i])), _R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    var pairs = names_of("hosts", "", "public", "/x", "", "/x", "secret", "")
    for i in range(0, len(pairs), 2):
        assert_equal(
            _discover(rig, origin, discover_of(BASE, pairs[i], pairs[i + 1])), _R.REPOSITORIES_REFUSAL_INVALID_REQUEST
        )
    for round in range(2):
        var who = Caller.ci()
        var wanted = _R.REPOSITORIES_REFUSAL_FORBIDDEN
        if round == 1:
            who = Caller.anonymous()
            wanted = _R.REPOSITORIES_REFUSAL_UNAUTHORIZED
        var number = -1
        try:
            _ = repositories_discover(rig.c, origin, who, discover_of(BASE))
        except refused:
            number = refused.number
        assert_equal(number, wanted)
        number = -1
        try:
            var found = repositories_discover(rig.c, origin, caller(), discover_of(BASE))
            _ = repositories_add(rig.c, origin, who, add_of("x", found.discovery.value()))
        except refused:
            number = refused.number
        assert_equal(number, wanted)
    # The two reads above that were made are the two of the `Discover` used to build the `Add`s.
    assert_equal(len(origin.heard), 4)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
