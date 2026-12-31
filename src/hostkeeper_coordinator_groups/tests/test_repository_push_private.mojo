# =============================================================================
# test_repository_push_private.mojo -- the private repositories a host is sent: the set is made for the host's group, a private
# entry reaches only a daemon that announced `private-repository-v1`, and the digest is the digest of the host's own set.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/repository_push_private_tests.rs (four tests): the group's suite and no credential, an
# older daemon, an entry of other groups left out, and the digest a host shows. `Hosts.Get` is read from `show_repositories` over a
# blank host, since `get_host` is step H11's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_not_equal, assert_true

from hostkeeper_proto.agent import RepositoriesReport
from hostkeeper_proto.release import Repository
from proto_codec import encode_json

from hostkeeper_release.registry import check_repository_set

from hostkeeper_coordinator_fleet.testing import who
from hostkeeper_coordinator_fleet.testing_releases import komira

from hostkeeper_coordinator_groups.repository_push import hear_repositories
from hostkeeper_coordinator_groups.repository_report import FEATURE, PRIVATE_FEATURE
from hostkeeper_coordinator_groups.testing import GroupsRig
from hostkeeper_coordinator_groups.testing_prerequisites import Scratch
from hostkeeper_coordinator_groups.testing_repositories import (
    beats_as,
    digest_of,
    names_of,
    private,
    put_private,
    report,
    rig_on,
    said,
    seeded_fake,
    set_for,
    shown_of,
)

comptime URI: StaticString = "https://priv.example.com/apt"
comptime FILE: StaticString = "/etc/hostkeeper/credentials/priv"


def _priv_rig() raises -> GroupsRig:
    """A rig whose `web` names the repository `priv`; `db` names `komira`; `solo`, of the role `frontend`, names `priv` too."""
    return rig_on(
        seeded_fake(),
        'repository = "priv"\n\n[[service]]\nname = "solo"\nroles = ["frontend"]\nrepository = "priv"',
    )


def _priv_for(group: String) raises -> Repository:
    """`priv` as a host of `group` is sent it."""
    var out = private("priv", URI, names_of("x"), 1, FILE)
    out.suites = names_of(group)
    out.credential_file = String()
    return out^


def _both() -> List[String]:
    return names_of(String(FEATURE), String(PRIVATE_FEATURE))


# Proves: a daemon that announced `private-repository-v1` is sent the private entry its service names with its own group (the role
# of its certificate) as the one suite and no credential file, beside the public entry, and the digest is that of this set; the same
# entry sent to a host of another group lists that group.
# Catches: a private entry sent with the suites of other groups or with the credential file, or a digest the daemon would compute
# differently.
def test_a_private_entry_is_sent_with_the_hosts_group_as_its_suite_and_no_credential() raises:
    var rig = _priv_rig()
    var scratch = Scratch()
    put_private(rig, scratch, komira(2))
    put_private(rig, scratch, private("priv", URI, names_of("daemon", "storage"), 1, FILE))
    beats_as(rig, "d1", "daemon", _both(), names_of("web", "db"))
    beats_as(rig, "d2", "storage", _both(), names_of("web", "db"))

    var first = set_for(rig, "d1").value().copy()
    assert_equal(len(first.entries), 2)
    assert_equal(encode_json(first.entries[0]), encode_json(komira(2)))
    assert_equal(encode_json(first.entries[1]), encode_json(_priv_for("daemon")))
    assert_equal(first.digest, digest_of(first.entries[0], first.entries[1]))
    check_repository_set(first.entries)
    var second = set_for(rig, "d2").value().copy()
    assert_equal(encode_json(second.entries[1]), encode_json(_priv_for("storage")))
    assert_not_equal(first.digest, second.digest, "the digest is per host")
    scratch.finish()


# Proves: a daemon that announced `repositories-v1` but not `private-repository-v1` is sent the public entries only; with only a
# private entry to send it is sent no set.
# Catches: a private entry pushed to a daemon that cannot mirror it.
def test_a_daemon_that_did_not_announce_the_private_feature_is_sent_no_private_entry() raises:
    var rig = _priv_rig()
    var scratch = Scratch()
    put_private(rig, scratch, komira(2))
    put_private(rig, scratch, private("priv", URI, names_of("daemon", "frontend"), 1, FILE))
    beats_as(rig, "d1", "daemon", names_of(String(FEATURE)), names_of("web", "db"))
    var set = set_for(rig, "d1").value().copy()
    assert_equal(len(set.entries), 1)
    assert_equal(encode_json(set.entries[0]), encode_json(komira(2)))
    assert_equal(set.digest, digest_of(komira(2)))

    beats_as(rig, "i1", "frontend", names_of(String(FEATURE)), names_of("solo"))
    assert_false(Bool(set_for(rig, "i1")), "only a private entry is named")
    scratch.finish()


# Proves: a private entry whose suites do not list the host's group is left out of its set and the rest is sent; a host whose set
# would be empty is sent none; the host shows the repository as named, with no digest.
# Catches: a host sent a group's private repository it is not in, or one that stops getting its public repositories because a
# private one is not for it.
def test_a_private_entry_of_other_groups_is_left_out_and_the_rest_is_sent() raises:
    var rig = _priv_rig()
    var scratch = Scratch()
    put_private(rig, scratch, komira(2))
    put_private(rig, scratch, private("priv", URI, names_of("storage"), 1, FILE))
    beats_as(rig, "d1", "daemon", _both(), names_of("web", "db"))
    var set = set_for(rig, "d1").value().copy()
    assert_equal(len(set.entries), 1)
    assert_equal(encode_json(set.entries[0]), encode_json(komira(2)))

    beats_as(rig, "i1", "frontend", _both(), names_of("solo"))
    assert_false(Bool(set_for(rig, "i1")), "nothing left to send")
    var shown = shown_of(rig, "i1").value().copy()
    assert_true(shown.named == names_of("priv"))
    assert_equal(len(shown.unregistered), 0)
    assert_equal(shown.digest, "")
    assert_false(shown.current)
    scratch.finish()


# Proves: `Hosts.Get` shows the digest of the host's own set, and the host is current when its daemon reports that digest.
# Catches: a host page that shows the registry's digest instead of the host's.
def test_hosts_show_the_digest_of_their_own_set() raises:
    var rig = _priv_rig()
    var scratch = Scratch()
    put_private(rig, scratch, komira(2))
    put_private(rig, scratch, private("priv", URI, names_of("daemon"), 1, FILE))
    beats_as(rig, "d1", "daemon", _both(), names_of("web", "db"))
    var digest = digest_of(komira(2), _priv_for("daemon"))
    var before = shown_of(rig, "d1").value().copy()
    assert_equal(before.digest, digest)
    assert_false(before.current)
    var request = said(Optional[RepositoriesReport](report(2, digest)))
    request.features = _both()
    hear_repositories(rig.c, who("d1", "daemon"), request)
    assert_true(shown_of(rig, "d1").value().current)
    assert_false(Bool(set_for(rig, "d1")), "its set is in force")
    scratch.finish()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
