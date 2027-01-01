# =============================================================================
# test_repository_push_group.mojo -- the repositories a host is sent in group mode: the ones named by the packages of its group.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/repository_push_group_tests.rs (one test). The Rust's `Farm` is the groups' `World` here:
# a coordinator with a host group, hosts enrolled into it (or into none), and the seams of a coordinator that places hosts by group.
# `Hosts.Get` is read from `show_repositories`, since `get_host` is step H11's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import RepositoriesReport
from proto_codec import encode_json

from hostkeeper_coordinator_fleet.testing import beat_of, runs, web_db_services, who
from hostkeeper_coordinator_fleet.testing_releases import komira

from hostkeeper_coordinator_groups.repository_push import hear_repositories, repository_set
from hostkeeper_coordinator_groups.repository_report import FEATURE
from hostkeeper_coordinator_groups.testing_host_groups import SELF, World, packages_of
from hostkeeper_coordinator_groups.testing_repositories import ask_over, names_of, put, said, seeded_fake, shown_over
from hostkeeper_wire import HostId, ServiceBeat


# Proves: with a host group in the store, a host is sent the repository that a package of its group names (`web`, of the rollout
# file, names `komira`; the file's roles `daemon` and `storage` do not include the group `alpha`), the entry of the registry's
# repository `komira`; a host in no group is sent none; the host shows the repository as named.
# Catches: a host placed by group that is never sent the repository of the package it is ordered to install, because the set was
# made from the rollout file's roles.
def test_a_host_in_a_group_is_sent_the_repositories_of_its_groups_packages() raises:
    var world = World()
    world.rig.c.core.services = web_db_services()
    _ = world.put("alpha", packages_of(SELF, "web"))
    world.enrolled.enroll("m1", "storage", "alpha")
    world.enrolled.enroll("m2", "storage", "")
    _ = put(world.rig, komira(2))
    var seams = world.group_seams()
    for host in names_of("m1", "m2"):
        var running = List[ServiceBeat]()
        running.append(runs("hostkeeper", "1.0"))
        ask_over(
            world.rig,
            seams,
            host,
            "storage",
            beat_of(names_of("heartbeat-v2", String(FEATURE)), running^),
            names_of("hostkeeper"),
        )
        hear_repositories(world.rig.c, who(host, "storage"), said(Optional[RepositoriesReport]()))

    var set = repository_set(world.rig.c, seams, HostId.parse("m1")).value().copy()
    assert_equal(len(set.entries), 1)
    assert_equal(encode_json(set.entries[0]), encode_json(komira(2)))
    assert_false(Bool(repository_set(world.rig.c, seams, HostId.parse("m2"))), "a host in no group is placed nothing")
    var shown = shown_over(world.rig, seams, "m1").value().copy()
    assert_true(shown.named == names_of("komira"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
