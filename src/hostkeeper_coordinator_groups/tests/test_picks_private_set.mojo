# =============================================================================
# test_picks_private_set.mojo -- the pick of an entry that names a channel of a private repository, over the coordinator.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/picks_private_tests.rs that run through the registry and the operator's set:
# a_private_repository_entry_is_picked_only_for_a_daemon_that_reads_private_repositories and
# a_public_repository_entry_is_unaffected.
#
# Not ported: an_artifact_entry_in_the_coordinator_store_needs_the_same_daemon and an_artifact_entry_with_no_location_is_not_private,
# which read the pure pick over entries with locations and are in hostkeeper_decide's test_picks.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.release import Target, TargetList

from hostkeeper_wire import HostId, Platform, ServiceBeat, Version

from hostkeeper_decide.picks import Pick, pick

from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.testing import beat_of, new_daemon, web_db_services, who
from hostkeeper_coordinator_fleet.testing_releases import list_of, repository_entry

from hostkeeper_coordinator_groups.repository_push import PRIVATE_FEATURE
from hostkeeper_coordinator_groups.service_set import Setter
from hostkeeper_coordinator_groups.testing import operator
from hostkeeper_coordinator_groups.testing_group_farm import new_farm
from hostkeeper_coordinator_groups.testing_host_groups import World, hear_installers
from hostkeeper_coordinator_groups.testing_ci import sets_with
from hostkeeper_coordinator_groups.testing_prerequisites import Scratch
from hostkeeper_coordinator_groups.testing_repositories import private, put, put_private, repository

comptime URI: StaticString = "https://priv.example.com/apt"


def _priv_world(mut scratch: Scratch) raises -> World:
    """A world whose `web` names the repository `priv`, put as a private repository of the group `daemon`."""
    var world = new_farm()
    world.rig.c.core.services = web_db_services('repository = "priv"\nstages = [100]')
    var suites = List[String]()
    suites.append(String("daemon"))
    put_private(world.rig, scratch, private("priv", String(URI), suites^, 1, String()))
    return world^


def _set(mut world: World, version: String, channel: String) raises:
    """Sets `web` at `version` as the operator does, with a release whose one entry is the repository channel `channel`."""
    var targets = Dict[String, TargetList]()
    var entries = List[Target]()
    entries.append(repository_entry("web", channel))
    targets["linux-x86_64"] = list_of(entries^)
    _ = sets_with(
        world,
        Setter.of_operator(operator()),
        String('{"service":"web","version":"', version, '"}'),
        Optional[Dict[String, TargetList]](targets^),
    )


def _beats(mut world: World, host: String, private_reader: Bool) raises:
    """The host `host` heartbeats as a Linux daemon of `target-v1` listing `apt`, also announcing `private-repository-v1` when
    `private_reader`."""
    var features = new_daemon()
    if private_reader:
        features.append(String(PRIVATE_FEATURE))
    var identity = who(host, "daemon")
    hear_installers(world.rig.c.core, identity.copy(), List[String](), features.copy())
    var beat = beat_of(features^, List[ServiceBeat]())
    beat.platform = Platform.LINUX_X86_64
    var seams = world.group_seams()
    _ = heartbeat_with_orders(world.rig.c.core, seams, identity^, beat^, TrustedRootSaid())


def _picked(world: World, host: String, version_text: String) raises -> String:
    """What the pick finds for `host` of `web` at `version_text`."""
    var fleet = world.rig.c.core.fleet_state().fleet.copy()
    var found = pick(fleet, String("web"), Version.parse(version_text), HostId.parse(host))
    if found.kind == Pick.ENTRY:
        return String("entry")
    if found.kind == Pick.NO_TARGET:
        return String("no_target")
    return String("other ", found.kind)


# Proves: a repository entry naming a channel of a private repository is picked for a daemon that announced
# `private-repository-v1` and `Pick::NoTarget` for one that did not; the registry's change of a repository from private to public (a
# new `Put`) lifts it at the next heartbeat.
# Catches: an older daemon ordered an entry it cannot install, or a private channel remembered after the repository stopped being
# private.
def test_a_private_repository_entry_is_picked_only_for_a_daemon_that_reads_private_repositories() raises:
    var scratch = Scratch()
    var world = _priv_world(scratch)
    _set(world, "2.0", "priv-daemon")
    _beats(world, "d1", True)
    _beats(world, "d2", False)
    assert_equal(_picked(world, "d1", "2.0"), "entry")
    assert_equal(_picked(world, "d2", "2.0"), "no_target")

    var suites = List[String]()
    suites.append(String("daemon"))
    _ = put(world.rig, repository("priv", String(URI), suites^, 1))
    _beats(world, "d2", False)

    assert_equal(_picked(world, "d2", "2.0"), "entry")


# Proves: a release with no private entry is picked as before for a daemon without the feature, and a public registry (`komira`) has no
# private channel.
# Catches: the rule applied to every pick.
# (The registry of the world holds `komira` from the start, and `web` comes from it.)
def test_a_public_repository_entry_is_unaffected() raises:
    var world = new_farm()
    world.rig.c.core.services = web_db_services("stages = [100]")
    _set(world, "2.0", "komira-testing")
    _beats(world, "d2", False)

    assert_equal(_picked(world, "d2", "2.0"), "entry")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
