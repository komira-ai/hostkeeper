# =============================================================================
# test_macos_pick.mojo -- the pick of a Mac for a release that names its `.pkg` by version, over the coordinator.
# =============================================================================
#
# The port of a_mac_is_picked_the_resolved_entry_only_if_its_daemon_reads_the_coordinator of
# crates/hostkeeper-coordinator/src/macos_resolve_tests.rs: a Mac whose daemon announced `private-repository-v1` is picked the
# resolved entry of a release that names its `.pkg` by version (its location in the `coordinator` store); a Mac whose daemon did
# not is picked nothing (`no_target`, the rule for an entry the coordinator serves). The resolution is the fleet package's
# test_macos_resolve.mojo.
#
# Not ported: nothing of the test. Difference from the Rust: the pick is read from the fleet's picks, as the groups package's
# test_picks_private_set.mojo reads it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_proto.release import Target, TargetList
from hostkeeper_wire import HostId, Platform, ServiceBeat, Version

from hostkeeper_decide.picks import Pick, pick

from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.testing import beat_of, heartbeat_request, new_daemon, web_db_services, who
from hostkeeper_coordinator_fleet.testing_releases import list_of, macos_entry

from hostkeeper_coordinator_groups.repository_push import PRIVATE_FEATURE
from hostkeeper_coordinator_groups.service_set import Setter
from hostkeeper_coordinator_groups.testing import operator
from hostkeeper_coordinator_groups.testing_ci import sets_with
from hostkeeper_coordinator_groups.testing_host_groups import World
from hostkeeper_coordinator_groups.testing_group_farm import new_farm


def _set(mut world: World, version: String, channel: String) raises:
    """Sets `web` at `version` as the operator does, with a release whose one entry is the `.pkg` of the channel `channel`, by
    version."""
    var targets = Dict[String, TargetList]()
    var entries = List[Target]()
    entries.append(macos_entry("web", channel, version))
    targets["macos-arm64"] = list_of(entries^)
    _ = sets_with(
        world,
        Setter.of_operator(operator()),
        String('{"service":"web","version":"', version, '"}'),
        Optional[Dict[String, TargetList]](targets^),
    )


def _beats(mut world: World, host: String, private_reader: Bool) raises:
    """The Mac `host` heartbeats as a daemon of `target-v1` that lists `macos-pkg`, also announcing `private-repository-v1` when
    `private_reader`."""
    var features = new_daemon()
    if private_reader:
        features.append(String(PRIVATE_FEATURE))
    var identity = who(host, "daemon")
    var installers = List[String]()
    installers.append(String("macos-pkg"))
    _ = world.rig.c.core.hear_installers(
        identity.host_id.copy(),
        heartbeat_request(features.copy(), installers^, List[ProtoServiceBeat](), Optional[UInt64]()),
    )
    var beat = beat_of(features^, List[ServiceBeat]())
    beat.platform = Platform.DARWIN_ARM64
    var seams = world.group_seams()
    _ = heartbeat_with_orders(world.rig.c.core, seams, identity^, beat^, TrustedRootSaid())


def _found(world: World, host: String, version_text: String) raises -> String:
    """The store and the JSON of the entry the pick finds for `host` of `web` at `version_text`, or what it found instead."""
    var fleet = world.rig.c.core.fleet_state().fleet.copy()
    var found = pick(fleet, String("web"), Version.parse(version_text), HostId.parse(host))
    if found.kind == Pick.ENTRY:
        var entry = found.entry.value().copy()
        return String(entry.stores[0], " ", entry.target_json)
    if found.kind == Pick.NO_TARGET:
        return String("NoTarget")
    return String("other ", found.kind)


# Proves: a Mac whose daemon announced `private-repository-v1` is picked the resolved entry of a release that names its `.pkg` by
# version (its location in the `coordinator` store); a Mac whose daemon did not is picked nothing (`no_target`, the rule for an
# entry the coordinator serves).
# Catches: a Mac ordered a `.pkg` it cannot fetch, or one that is ordered no `.pkg` though the repository holds it.
def test_a_mac_is_picked_the_resolved_entry_only_if_its_daemon_reads_the_coordinator() raises:
    """A Mac is picked the resolved entry only if its daemon reads the coordinator."""
    var world = new_farm()
    world.rig.c.core.services = web_db_services("stages = [100]")
    _set(world, "2.0", "komira-testing")
    _beats(world, "m1", True)
    _beats(world, "m2", False)
    var m1 = _found(world, "m1", "2.0")
    assert_true(m1.startswith("coordinator "))
    assert_true("repositories/komira/pkg/web/2.0/web-2.0-macos-arm64.pkg" in m1)
    assert_equal(_found(world, "m2", "2.0"), "NoTarget")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
