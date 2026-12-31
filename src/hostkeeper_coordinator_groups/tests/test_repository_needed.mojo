# =============================================================================
# test_repository_needed.mojo -- which repositories a host needs, the most a set holds, and what `Hosts.Get` shows of them.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/repository_push_tests.rs: a_host_needs_the_repositories_of_its_assigned_and_announced_services,
# a_set_of_eight_repositories_is_sent_and_a_ninth_stops_it and hosts_show_what_the_coordinator_sends_and_what_the_daemon_reported.
#
# Differences: `Hosts.Get` (`get_host`) is step H11's, so what it shows is read from `show_repositories` over a blank host of the
# fleet as it is; the exclusion is the operations state's, as `Hosts.Exclude` writes it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import RepositoriesReport

from hostkeeper_coordinator_fleet.testing_releases import komira, repository

from hostkeeper_coordinator_groups.testing_repositories import (
    ask,
    beat_running,
    beats_saying,
    digest_of,
    exclude,
    hex,
    names_of,
    put,
    refusal,
    report,
    rig_on,
    seeded_fake,
    set_for,
    shown_of,
)
from hostkeeper_coordinator_groups.testing import GroupsRig


def _names(rig: GroupsRig) raises -> List[String]:
    """The names of the repositories of the set `d1` is sent."""
    var set = set_for(rig, "d1").value().copy()
    var out = List[String]()
    for i in range(len(set.entries)):
        out.append(set.entries[i].name.copy())
    return out^


# Proves: the services that need a repository are those assigned to the host and not excluded from it, and those it announced: with
# `web` excluded and no longer run by the host it needs `db`'s repository alone, while an excluded service it still runs stays
# needed; a service of another role that the host runs is needed too; the same repository named by two services is one entry.
# Catches: a set that names a repository no service of the host uses, or leaves one it uses out.
def test_a_host_needs_the_repositories_of_its_assigned_and_announced_services() raises:
    var rig = rig_on(
        seeded_fake(),
        'repository = "web-repo"\n\n[[service]]\nname = "solo"\nroles = ["frontend"]\nrepository = "solo-repo"',
    )
    _ = put(rig, komira(1))
    _ = put(rig, repository("web-repo", "https://w.example.com/", names_of("stable"), 2))
    _ = put(rig, repository("solo-repo", "https://s.example.com/", names_of("stable"), 3))
    beats_saying(rig, Optional[RepositoriesReport]())
    assert_true(_names(rig) == names_of("komira", "web-repo"))

    exclude(rig, "web", "d1")
    assert_true(_names(rig) == names_of("komira", "web-repo"), "still run by the host, so still needed")
    ask(rig, "d1", "daemon", beat_running("db"))
    assert_true(_names(rig) == names_of("komira"))

    # `solo` runs on frontends: a daemon that announces it is sent its repository.
    ask(rig, "d1", "daemon", beat_running("db", "solo"))
    assert_true(_names(rig) == names_of("komira", "solo-repo"))


# Proves: a host needing 8 repositories is sent them, and one needing 9 is sent none: the set is at most what a daemon takes.
# Catches: a set the daemon must refuse for its size, sent at every heartbeat.
def test_a_set_of_eight_repositories_is_sent_and_a_ninth_stops_it() raises:
    for count in range(7, 9):
        var extra = String()
        for i in range(count):
            extra += String('\n\n[[service]]\nname = "s') + String(i) + '"\nroles = ["daemon"]\nrepository = "r' + String(i) + '"'
        var rig = rig_on(seeded_fake(), extra)
        _ = put(rig, komira(1))
        for i in range(count):
            _ = put(rig, repository(String("r") + String(i), "https://r.example.com/", names_of("stable"), 5))
        beats_saying(rig, Optional[RepositoriesReport]())
        var set = set_for(rig, "d1")
        if count == 7:
            assert_equal(len(set.value().entries), 8)
        else:
            assert_false(Bool(set))


# Proves: `Hosts.Get` shows a host that announced the feature the repositories it names, those the registry lacks, the digest of the
# set it is sent, the generation the daemon reported, whether the set is in force, and the reason of a refusal of that set; a host
# that did not announce it shows none.
# Catches: a host page that does not say why a host has no repositories.
def test_hosts_show_what_the_coordinator_sends_and_what_the_daemon_reported() raises:
    var rig = rig_on(seeded_fake(), 'repository = "other"')
    _ = put(rig, komira(1))
    beats_saying(rig, Optional[RepositoriesReport]())
    var first = shown_of(rig, "d1").value().copy()
    assert_true(first.named == names_of("komira", "other"))
    assert_true(first.unregistered == names_of("other"))
    assert_equal(first.digest, "")
    assert_equal(first.generation, 0)
    assert_false(first.current)
    var other = repository("other", "https://o.example.com/", names_of("stable"), 2)
    _ = put(rig, other)
    var both = digest_of(komira(1), other)
    var second = shown_of(rig, "d1").value().copy()
    assert_true(second.named == names_of("komira", "other"))
    assert_equal(len(second.unregistered), 0)
    assert_equal(second.digest, both)
    assert_false(second.current)
    beats_saying(rig, Optional[RepositoriesReport](report(2, both)))
    var current = shown_of(rig, "d1").value().copy()
    assert_true(current.current)
    assert_equal(current.generation, 2)
    assert_equal(current.refused, "")

    var refused = report(1, hex("d"))
    refused.refused = Optional(refusal(both, "the key is absent"))
    beats_saying(rig, Optional[RepositoriesReport](refused^))
    var shown = shown_of(rig, "d1").value().copy()
    assert_false(shown.current)
    assert_equal(shown.generation, 1)
    assert_equal(shown.refused, "the key is absent")

    var plain = beat_running("web")
    plain.agent_features = names_of("heartbeat-v2")
    ask(rig, "d2", "daemon", plain.copy())
    assert_false(Bool(shown_of(rig, "d2")))
    # A host that stops announcing the feature is shown none, whatever it reported before.
    ask(rig, "d1", "daemon", plain^)
    assert_false(Bool(shown_of(rig, "d1")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
