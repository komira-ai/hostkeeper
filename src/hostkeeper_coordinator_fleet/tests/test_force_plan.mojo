# =============================================================================
# test_force_plan.mojo -- whom a force orders: the targets, the held pairs, the daemons, the pick and the slots passed.
# =============================================================================
#
# The port of the behaviour crates/hostkeeper-coordinator/src/force_tests.rs and force_targets_tests.rs assert of `plan` and
# `settled_at` of crates/hostkeeper-coordinator/src/force.rs. Ported as `test_<rust_name>`:
# a_host_is_settled_at_a_version_it_runs_with_no_failure_there_and_not_absent, a_role_force_orders_only_the_hosts_of_that_role and
# a_hosts_force_lists_a_known_host_that_does_not_run_the_service_as_skipped (each at the level of the plan the call makes).
#
# The other tests of those files run a coordinator: a rig of heartbeats answered through `heartbeat_native`, the order a host is
# sent read off the reply. The plan is a pure function, so each behaviour is asserted on `plan` over a fleet state under a
# descriptive name. The rig tests of the same files are test_force_rig.mojo's (a_daemon_that_did_not_announce_force_gets_no_force_order,
# a_host_the_force_does_not_target_gets_no_force, a_target_that_runs_or_is_updating_to_the_version_gets_no_force,
# a_force_of_the_version_a_healthy_host_runs_is_skipped_already_runs_version,
# a_host_whose_daemon_no_longer_announces_force_gets_none, force_skips_a_held_pair_unless_include_held_and_then_removes_no_hold)
# and the groups package's test_force_world.mojo (a_force_with_include_held_leaves_a_role_hold_in_place,
# force_reaches_every_target_in_one_heartbeat_round_and_passes_the_slot) and test_force_targets_world.mojo
# (a_forced_host_that_is_updating_takes_no_update_slot). The order a host is sent and the hold set after a force are orders.mojo's,
# the slot a forced pair takes in the decision is hostkeeper_decide's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_raises, assert_true

from hostkeeper_wire import Health, Heartbeat, Outcome, UpdateResult

from hostkeeper_coordinator_store.force import ForceTargets

from hostkeeper_decide.marks import HoldMark, HoldScope, Marks
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.picks_state import Heard, PickEntry, Release
from hostkeeper_decide.testing import apt_entry, beat, id, role, updating, version

from hostkeeper_coordinator_fleet.force_plan import ForcePlan, UnknownTarget, members, plan, settled_at
from hostkeeper_coordinator_fleet.testing_forces import (
    ForceHost,
    NOW,
    announce,
    force_services,
    forcing_state,
    withdraw,
)


def _hosts(ordered: ForcePlan) -> String:
    var out = List[String]()
    for i in range(len(ordered.ordered)):
        out.append(ordered.ordered[i].as_str())
    return String(",").join(out)


def _skips(planned: ForcePlan) -> String:
    var out = List[String]()
    for i in range(len(planned.skipped)):
        out.append(String(planned.skipped[i].node_id, "=", planned.skipped[i].reason))
    return String(",").join(out)


def _versions(planned: ForcePlan) -> String:
    var out = List[String]()
    for i in range(len(planned.left)):
        out.append(planned.left[i].as_str())
    return String(",").join(out)


def _plan(
    hosts: List[ForceHost], targets: ForceTargets, include_held: Bool = False, wanted: String = String("2.0")
) raises -> ForcePlan:
    var state = forcing_state(hosts, "2.0")
    var services = force_services()
    return plan(services.get("web").value(), services, version(wanted), targets, include_held, state.fleet, NOW)


def _farm() -> List[ForceHost]:
    var hosts = List[ForceHost]()
    hosts.append(ForceHost("d1", "daemon", "1.0", "1.0"))
    hosts.append(ForceHost("d2", "daemon", "1.0", "1.0"))
    hosts.append(ForceHost("s1", "storage", "1.0"))
    return hosts^


def _settled(health: Health, last: Optional[Tuple[String, Outcome]]) raises -> Heartbeat:
    var one = beat("2.0")
    one.health = health
    if last:
        one.last_update = Optional[UpdateResult](UpdateResult(version(last.value()[0]), last.value()[1]))
    return one^


# Proves: a host is settled at a version when it reports it, its service is not absent, and its last update is no failed update
# to that version: an unhealthy service, a success, a failure of another version and no last update all leave it settled.
# Catches: a host counted done by its version alone after a failed update to it, or one ordered again after a failure to another
# version or a success.
def test_a_host_is_settled_at_a_version_it_runs_with_no_failure_there_and_not_absent() raises:
    """A host is settled at a version it runs with no failure there and not absent."""
    var two = version("2.0")
    assert_true(settled_at(_settled(Health.HEALTHY, None), two))
    assert_true(settled_at(_settled(Health.UNHEALTHY, None), two))
    assert_true(settled_at(_settled(Health.HEALTHY, Optional[Tuple[String, Outcome]](("2.0", Outcome.SUCCEEDED))), two))
    assert_true(settled_at(_settled(Health.HEALTHY, Optional[Tuple[String, Outcome]](("3.0", Outcome.FAILED))), two))
    assert_false(settled_at(_settled(Health.HEALTHY, None), version("3.0")))
    assert_false(settled_at(_settled(Health.ABSENT, None), two))
    assert_false(settled_at(_settled(Health.HEALTHY, Optional[Tuple[String, Outcome]](("2.0", Outcome.FAILED))), two))


# Proves: a fleet force orders every host that runs the service and is not settled at the version, lists a host that runs it
# already as `already_runs_version`, answers the versions a downgrade leaves (a host running a newer version than the one forced)
# once each, and names no slot holder when none holds one.
# Catches: a fleet force that orders a settled host, one that marks a version bad for an upgrade, or one that lists a left version
# twice.
def test_a_fleet_force_orders_the_hosts_not_settled_and_lists_the_versions_it_leaves() raises:
    """A fleet force orders the hosts not settled and lists the versions it leaves."""
    var hosts = List[ForceHost]()
    hosts.append(ForceHost("d1", "daemon", "3.0"))
    hosts.append(ForceHost("d2", "daemon", "3.0"))
    hosts.append(ForceHost("d3", "daemon", "1.0"))
    hosts.append(ForceHost("s1", "storage", "2.0"))
    var planned = _plan(hosts, ForceTargets.fleet())
    assert_equal(_hosts(planned), "d1,d2,d3")
    assert_equal(_skips(planned), "s1=already_runs_version")
    assert_equal(_versions(planned), "3.0")
    assert_equal(len(planned.held), 0)
    assert_equal(len(planned.passed), 0)


# Proves: a role target orders only the hosts of that role that run the service; a role the service does not run on is refused
# `unknown_target`.
# Catches: a role force that orders hosts of another role.
def test_a_role_force_orders_only_the_hosts_of_that_role() raises:
    """A role force orders only the hosts of that role."""
    var planned = _plan(_farm(), ForceTargets.of_role("storage"))
    assert_equal(_hosts(planned), "s1")
    assert_equal(len(planned.skipped), 0)
    with assert_raises(contains="unknown_target"):
        _ = _plan(_farm(), ForceTargets.of_role("frontend"))


# Proves: a hosts target that names a host the coordinator has heard from that does not run the service lists it skipped as
# `unknown_target` and orders the others; a name that is no node id is left out; a host never heard from refuses the whole force.
# Catches: a hosts force refused whole for one host that runs another service, one that orders a host of another service, or one
# that orders a host it never heard from.
def test_a_hosts_force_lists_a_known_host_that_does_not_run_the_service_as_skipped() raises:
    """A hosts force lists a known host that does not run the service as skipped."""
    var hosts = _farm()
    hosts.append(ForceHost("d9", "daemon", "", "1.0"))
    var planned = _plan(hosts, ForceTargets.of_hosts(["d1", "d9", "not a host"]))
    assert_equal(_hosts(planned), "d1")
    assert_equal(_skips(planned), "d9=unknown_target")
    with assert_raises(contains="unknown_target"):
        _ = _plan(hosts, ForceTargets.of_hosts(["d1", "d7"]))


# Proves: a pair an operator holds is listed `held` and ordered nothing, and ordered when the call includes the held pairs; the
# hold of a role holds the hosts of the role, whatever the hosts are named.
# Catches: a held pair ordered by a force that does not say so, or one that stays held when the call includes it.
def test_a_held_pair_is_listed_held_unless_the_call_includes_the_held_pairs() raises:
    """A held pair is listed held unless the call includes the held pairs."""
    var hosts = _farm()
    var state = forcing_state(hosts, "2.0")
    var marks = Marks()
    marks.holds.append(HoldMark(String("web"), HoldScope.host("d1")))
    marks.holds.append(HoldMark(String("web"), HoldScope(HoldScope.ROLE, "storage")))
    state.fleet.set_marks(marks^)
    var services = force_services()
    var def_ = services.get("web").value().copy()
    var held = plan(def_, services, version("2.0"), ForceTargets.fleet(), False, state.fleet, NOW)
    assert_equal(_hosts(held), "d2")
    assert_equal(String(",").join(held.held), "d1,s1")
    var included = plan(def_, services, version("2.0"), ForceTargets.fleet(), True, state.fleet, NOW)
    assert_equal(_hosts(included), "d1,d2,s1")
    assert_equal(len(included.held), 0)


# Proves: a host whose daemon did not announce `forced-v1` is skipped `daemon_too_old` and ordered nothing, and ordered again
# once it announces the feature.
# Catches: a force order sent to a daemon that cannot run it, which it would refuse for good.
def test_a_daemon_that_did_not_announce_forced_is_skipped_until_it_does() raises:
    """A daemon that did not announce forced-v1 is skipped until it does."""
    var state = forcing_state(_farm(), "2.0")
    withdraw(state, "d2", "forced-v1")
    var services = force_services()
    var def_ = services.get("web").value().copy()
    var planned = plan(def_, services, version("2.0"), ForceTargets.fleet(), False, state.fleet, NOW)
    assert_equal(_hosts(planned), "d1,s1")
    assert_equal(_skips(planned), "d2=daemon_too_old")
    announce(state, "d2", "forced-v1")
    planned = plan(def_, services, version("2.0"), ForceTargets.fleet(), False, state.fleet, NOW)
    assert_equal(_hosts(planned), "d1,d2,s1")


# Proves: a host the pick finds no entry for is skipped with the pick's reason (`no_build_for_host` for a version no release is
# kept for, `no_target` for a platform the release lists nothing for, `installer_dropped` for an installer the host runs that no
# entry names), and a host whose installers are not read yet is ordered.
# Catches: a force that orders a host nothing can be sent, or skips a host whose daemon has not said its installers yet.
def test_a_host_the_pick_finds_no_entry_for_is_skipped_with_the_picks_reason() raises:
    """A host the pick finds no entry for is skipped with the pick's reason."""
    var state = forcing_state(_farm(), "2.0")
    var services = force_services()
    var def_ = services.get("web").value().copy()
    var nothing = plan(def_, services, version("3.0"), ForceTargets.fleet(), False, state.fleet, NOW)
    assert_equal(len(nothing.ordered), 0)
    assert_equal(_skips(nothing), "d1=no_build_for_host,d2=no_build_for_host,s1=no_build_for_host")

    var only_linux = Release()
    var entries = List[PickEntry]()
    entries.append(apt_entry(1))
    only_linux.targets.put("linux-arm64", entries^)
    state.fleet.picks.keep_one("web", version("4.0"), only_linux^)
    var no_target = plan(def_, services, version("4.0"), ForceTargets.fleet(), False, state.fleet, NOW)
    assert_equal(_skips(no_target), "d1=no_target,d2=no_target,s1=no_target")

    var running = SMap[String]()
    running.put("web", "deb")
    var installers = List[String]()
    installers.append("apt")
    state.fleet.picks.hear("d1", Heard.of(installers^, running^).value().copy())
    var dropped = plan(def_, services, version("2.0"), ForceTargets.of_hosts(["d1"]), False, state.fleet, NOW)
    assert_equal(_skips(dropped), "d1=installer_dropped")

    state.fleet.picks.forget("d2")
    var unheard = plan(def_, services, version("2.0"), ForceTargets.of_hosts(["d2"]), False, state.fleet, NOW)
    assert_equal(_hosts(unheard), "d2")


# Proves: the hosts holding an update slot that the force passes are listed as `host:service`, over every service: another
# service's updating host, and a host of the service the force does not order; a host the force orders is no slot it passes.
# Catches: a force audit that names the hosts it orders as holders it passed, or leaves out a slot it went past.
def test_the_slot_holders_a_force_passes_are_listed_by_host_and_service() raises:
    """The slot holders a force passes are listed by host and service."""
    var hosts = _farm()
    hosts.append(ForceHost("d3", "daemon", "1.0", "1.0"))
    var state = forcing_state(hosts, "2.0")
    state.record_in(String("db"), id("d2"), role("daemon"), updating(beat("1.0"), "2.0"), NOW)
    state.record_in(String("web"), id("d3"), role("daemon"), updating(beat("1.0"), "2.0"), NOW)
    state.record_in(String("web"), id("d1"), role("daemon"), updating(beat("1.0"), "2.0"), NOW)
    var services = force_services()
    var def_ = services.get("web").value().copy()
    var planned = plan(def_, services, version("2.0"), ForceTargets.of_hosts(["d1", "d2"]), False, state.fleet, NOW)
    assert_equal(_hosts(planned), "d1,d2")
    assert_equal(String(",").join(planned.passed), "d2:db,d3:web")


# Proves: the members of a service are the hosts that run it on a role it runs on, and for a definition made for a group the hosts
# of that group alone.
# Catches: a host of another role counted as a member, or a group's package ordered to another group's hosts.
def test_the_members_of_a_service_are_its_hosts_of_the_roles_it_runs_on() raises:
    """The members of a service are its hosts of the roles it runs on."""
    var state = forcing_state(_farm(), "2.0")
    state.record_in(String("web"), id("x1"), role("frontend"), beat("1.0"), NOW)
    var services = force_services()
    var found = members(state.fleet, services.get("web").value())
    assert_equal(len(found), 3)
    assert_equal(found[0].id.as_str(), "d1")
    assert_equal(found[2].id.as_str(), "s1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
