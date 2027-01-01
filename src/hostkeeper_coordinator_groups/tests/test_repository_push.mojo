# =============================================================================
# test_repository_push.mojo -- the set of repositories the coordinator sends a host, and the rules that decide whether it is sent.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/repository_push_tests.rs: a_host_that_announces_the_feature_is_sent_the_set_its_services_name,
# no_set_goes_to_a_host_that_did_not_announce_the_feature_or_to_one_offered_none, a_host_is_sent_nothing_while_a_repository_it_needs_is_unregistered,
# the_set_is_sent_until_the_report_holds_its_digest_in_force_or_refused, and repositories_v1_is_acted_on (which the Rust runs from the
# gRPC tests; here it is a test of its own). The report rules and the dropped report are test_repository_report.mojo's; what a host
# needs, the cap of eight and what `Hosts.Get` shows are test_repository_needed.mojo's.
#
# Differences: the answer over gRPC (`grpc/tests/repositories.rs`) is step H11's; the call is `repository_set`, over the fleet's
# seams.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_not_equal, assert_true

from hostkeeper_proto.agent import RepositoriesReport
from proto_codec import encode_json

from hostkeeper_release.registry import check_repository_set

from hostkeeper_coordinator_fleet.testing_releases import komira, repository

from hostkeeper_coordinator_groups.testing_repositories import (
    ask,
    beat_running,
    beats,
    beats_saying,
    digest_of,
    hex,
    names_of,
    put,
    refusal,
    refusing,
    report,
    rig_on,
    said,
    seeded_fake,
    set_for,
)
from hostkeeper_coordinator_groups.repository_push import hear_repositories
from hostkeeper_coordinator_fleet.testing import who
from hostkeeper_coordinator_groups.testing import GroupsRig


def _told(rig: GroupsRig) raises -> Bool:
    return Bool(set_for(rig, "d1"))


# Proves: a host that announces `repositories-v1` whose services name `komira` is sent the set of the registry's `komira`: the
# registry's generation, the digest of the set by the rule the daemon checks it by, and the entry with its keyring; one that sent no
# report yet is sent it too.
# Catches: a set that is not sent, one whose digest the daemon would recompute differently, or one that leaves a keyring out.
def test_a_host_that_announces_the_feature_is_sent_the_set_its_services_name() raises:
    var rig = rig_on(seeded_fake())
    _ = put(rig, komira(1))
    beats_saying(rig, Optional[RepositoriesReport]())
    var set = set_for(rig, "d1").value().copy()
    assert_equal(set.generation, 1)
    assert_equal(len(set.entries), 1)
    assert_equal(encode_json(set.entries[0]), encode_json(komira(1)))
    assert_equal(set.digest, digest_of(komira(1)))
    check_repository_set(set.entries)


# Proves: a host is sent no set when it did not announce the feature (its report is not read either), when it announced it over the
# heartbeat and never reported, when no service of the host's names a repository, and for a host never heard; the registry the rig
# starts from, `komira` at generation 0, is sent.
# Catches: a push to a daemon that cannot write it, or one the coordinator did not offer.
def test_no_set_goes_to_a_host_that_did_not_announce_the_feature_or_to_one_offered_none() raises:
    var rig = rig_on(seeded_fake())
    _ = put(rig, komira(1))
    assert_false(_told(rig), "never heard")
    var plain = beat_running("web", "db")
    plain.agent_features = names_of("heartbeat-v2")
    var quiet = said(Optional[RepositoriesReport]())
    quiet.features = List[String]()
    hear_repositories(rig.c, who("d1", "daemon"), quiet^)
    ask(rig, "d1", "daemon", plain^)
    assert_false(_told(rig), "did not announce it")

    beats(rig)
    assert_false(_told(rig), "announced over the heartbeat, never reported")

    var empty = rig_on(seeded_fake())
    beats_saying(empty, Optional[RepositoriesReport]())
    var seeded = set_for(empty, "d1").value().copy()
    assert_equal(seeded.generation, 0)
    assert_equal(len(seeded.entries), 1)
    assert_equal(seeded.entries[0].name, "komira")

    # A host of a role no service runs on, announcing no service, needs no repository.
    var idle = rig_on(seeded_fake())
    _ = put(idle, komira(1))
    hear_repositories(idle.c, who("i1", "frontend"), said(Optional[RepositoriesReport]()))
    ask(idle, "i1", "frontend", beat_running())
    assert_false(Bool(set_for(idle, "i1")), "needs nothing")


# Proves: a host whose service names a repository the registry lacks is sent none, though another it names is registered; once the
# missing one is put the set holds both.
# Catches: a partial set, which the daemon would take as the whole configuration.
def test_a_host_is_sent_nothing_while_a_repository_it_needs_is_unregistered() raises:
    var rig = rig_on(seeded_fake(), 'repository = "other"')
    _ = put(rig, komira(1))
    beats_saying(rig, Optional[RepositoriesReport]())
    assert_false(_told(rig))
    _ = put(rig, repository("other", "https://o.example.com/", names_of("stable"), 2))
    var set = set_for(rig, "d1").value().copy()
    assert_equal(len(set.entries), 2)
    assert_equal(set.entries[0].name, "komira")
    assert_equal(set.entries[1].name, "other")


# Proves: the set is not sent again when the host's report holds its digest in force or refused, and is sent when the report holds
# another digest in force or refused (a set of an earlier registry), when the host reports the digest of the set again after a key
# rotation changed it, and when the same digest is put again at a higher generation (it stays unsent).
# Catches: a set resent at every heartbeat, a refused set resent forever, a rotation that is never sent.
def test_the_set_is_sent_until_the_report_holds_its_digest_in_force_or_refused() raises:
    var rig = rig_on(seeded_fake())
    _ = put(rig, komira(1))
    var first = digest_of(komira(1))
    beats_saying(rig, Optional[RepositoriesReport](report(0, "")))
    assert_true(_told(rig))

    beats_saying(rig, Optional[RepositoriesReport](report(1, first)))
    assert_false(_told(rig), "in force")
    beats_saying(rig, Optional[RepositoriesReport](refusing(refusal(first, "no"))))
    assert_false(_told(rig), "refused")
    beats_saying(rig, Optional[RepositoriesReport](refusing(refusal(hex("c"), "no"))))
    assert_true(_told(rig), "another set was refused")

    beats_saying(rig, Optional[RepositoriesReport](report(1, first)))
    _ = put(rig, komira(2))
    var rotated = set_for(rig, "d1").value().copy()
    assert_equal(rotated.generation, 2)
    assert_equal(rotated.digest, digest_of(komira(2)))
    assert_not_equal(rotated.digest, first)

    beats_saying(rig, Optional[RepositoriesReport](report(2, rotated.digest)))
    _ = put(rig, komira(2))
    assert_false(_told(rig), "the same set at a higher generation")


# Proves: `repositories-v1` is acted on: a host that announces it is sent the set its services name, and the same host that does not
# announce it is sent none.
# Catches: `repositories-v1` advertised and not acted on.
def test_repositories_v1_is_acted_on() raises:
    var rig = rig_on(seeded_fake())
    _ = put(rig, komira(1))
    beats_saying(rig, Optional[RepositoriesReport]())
    assert_true(_told(rig))
    var silent = beat_running("web", "db")
    silent.agent_features = names_of("heartbeat-v2")
    ask(rig, "d1", "daemon", silent^)
    assert_false(_told(rig))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
