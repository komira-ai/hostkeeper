# =============================================================================
# test_intents.mojo -- the uninstall intents at a host's heartbeat.
# =============================================================================
#
# New behaviour tests of crates/hostkeeper-coordinator/src/intents.rs (`settle`), which the Rust crate tests through the
# coordinator's rig (assignment_tests.rs, uninstall_tests.rs): an intent stands until the host reports the service gone from
# the services it lists, or the service is assigned to the host again; either way the coordinator clears it, as its own
# change, audited; a clear that cannot be written leaves the intent standing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, Platform

from hostkeeper_coordinator_store.assignment import ServiceAssignments
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import OpsStore, ops_on_fake

from hostkeeper_decide.consts import HEARTBEAT_V2, QUIET_START
from hostkeeper_decide.host import Node
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import FailedHosts, GroupName, GroupScope
from hostkeeper_decide.testing import beat, id, role

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.intents import settle


def _state_of(services: String, lists_all: Bool, announced: List[String]) raises -> FleetState:
    """A fleet that heard `d1`, a daemon that lists `announced` (and every service it runs when `lists_all`)."""
    var state = FleetState(0, QUIET_START)
    var node = Node(String("daemon"), Platform.LINUX_X86_64, 1)
    if lists_all:
        node.features.append(String(HEARTBEAT_V2))
    for i in range(len(announced)):
        node.announced.put(announced[i], Health.HEALTHY)
    state.note_node(id("d1"), node^)
    state.record_in("web", id("d1"), role("daemon"), beat("1.0"), 1)
    return state^


def _intent() -> OpsState:
    """An ops state in which `d1` is to uninstall `web`, and another host `d2` too."""
    var state = OpsState()
    var entries = ServiceAssignments()
    _ = entries.uninstall.insert(String("d1"), 1)
    _ = entries.uninstall.insert(String("d2"), 1)
    entries.uninstall_generation = 1
    _ = state.assignments.insert(String("web"), entries^)
    return state^


def _web() raises -> Services:
    return Services.parse('[[service]]\nname = "web"\nroles = ["daemon"]\n')


# Proves: a host that lists every service it runs and no longer lists the service is reported gone: its intent is cleared as
# the coordinator's `uninstalled` entry for the host, the other hosts' intents stand, the host is forgotten for the service,
# and the fleet's marks are read again.
# Catches: an intent that stands for ever once the host has uninstalled, one cleared for another host, and a host that holds
# an update slot of a service it no longer runs.
def test_an_intent_ends_when_the_host_no_longer_lists_the_service() raises:
    """An intent ends when the host no longer lists the service."""
    var fake = Fake()
    var store = ops_on_fake(fake, _intent())
    var state = _state_of("", True, List[String]())
    settle(store, Services(), state, id("d1"))
    var held = store.state().assignments.get(String("web")).value().copy()
    assert_false(held.uninstall.contains("d1"))
    assert_true(held.uninstall.contains("d2"))
    assert_false(Bool(state.fleet.get_in("web", id("d1"))))
    assert_equal(len(fake.audit()), 1)
    var line = fake.audit()[0].copy()
    assert_equal(line.by, "coordinator")
    assert_equal(line.action, "uninstalled")
    assert_equal(line.detail.service.value(), "web")
    assert_equal(line.detail.node_id.value(), "d1")
    assert_false(Bool(line.detail.host_group))
    assert_equal(state.fleet.uninstall_order("web", id("d2")).value(), "uninstall-1")
    assert_false(Bool(state.fleet.uninstall_order("web", id("d1"))))


# Proves: a host that lists the service still, and one whose agent cannot list every service it runs (no `heartbeat-v2`),
# keep their intents.
# Catches: an uninstall dropped before the host has done it, and a host that cannot say a service is gone treated as having
# uninstalled it.
def test_an_intent_stands_while_the_host_lists_the_service_or_cannot_say() raises:
    """An intent stands while the host lists the service or cannot say."""
    var fake = Fake()
    var store = ops_on_fake(fake, _intent())
    var lists = List[String]()
    lists.append("web")
    var listing = _state_of("", True, lists^)
    settle(store, Services(), listing, id("d1"))
    var silent = _state_of("", False, List[String]())
    settle(store, Services(), silent, id("d1"))
    assert_true(store.state().assignments.get(String("web")).value().uninstall.contains("d1"))
    assert_equal(len(fake.audit()), 0)
    assert_true(Bool(listing.fleet.get_in("web", id("d1"))))


# Proves: a service the rollout file assigns to the host again cancels its intent, as the coordinator's
# `uninstall_cancelled` entry, and does not forget the host for the service.
# Catches: an assignment that does not cancel the uninstall (the host would be told to remove what it is assigned), and a
# cancelled host forgotten.
def test_an_intent_is_cancelled_when_the_service_is_assigned_again() raises:
    """An intent is cancelled when the service is assigned again."""
    var fake = Fake()
    var store = ops_on_fake(fake, _intent())
    var lists = List[String]()
    var state = _state_of("", True, lists^)
    settle(store, _web(), state, id("d1"))
    assert_false(store.state().assignments.get(String("web")).value().uninstall.contains("d1"))
    assert_equal(fake.audit()[0].action, "uninstall_cancelled")
    assert_true(Bool(state.fleet.get_in("web", id("d1"))))


# Proves: the last intent of a service cleared leaves no assignments of it in the ops state.
# Catches: an empty record of assignments that stays in the file.
def test_the_last_intent_cleared_leaves_no_record() raises:
    """The last intent cleared leaves no record."""
    var state_of_ops = OpsState()
    var entries = ServiceAssignments()
    _ = entries.uninstall.insert(String("d1"), 1)
    _ = state_of_ops.assignments.insert(String("web"), entries^)
    var fake = Fake()
    var store = ops_on_fake(fake, state_of_ops^)
    var state = _state_of("", True, List[String]())
    settle(store, Services(), state, id("d1"))
    assert_false(store.state().assignments.contains(String("web")))


# Proves: a clear that cannot be written leaves the intent standing, in memory and in the backend, writes no entry, and
# leaves the host in the fleet, to be settled at its next heartbeat.
# Catches: an intent dropped in memory that the file still holds, and a host forgotten for a service whose intent stands.
def test_a_clear_that_cannot_be_written_leaves_the_intent_standing() raises:
    """A clear that cannot be written leaves the intent standing."""
    var fake = Fake()
    var store = ops_on_fake(fake, _intent())
    var state = _state_of("", True, List[String]())
    fake.fail()
    settle(store, Services(), state, id("d1"))
    assert_true(store.state().assignments.get(String("web")).value().uninstall.contains("d1"))
    assert_equal(len(fake.audit()), 0)
    assert_true(Bool(state.fleet.get_in("web", id("d1"))))
    fake.heal()
    settle(store, Services(), state, id("d1"))
    assert_false(store.state().assignments.get(String("web")).value().uninstall.contains("d1"))


# Proves: an intent of another service for another host is left alone when the host's heartbeat ends one of its own, and a
# service the rollout file defines for a host group is audited with the group.
# Catches: a service's intent cleared for a host that has none there, and an entry that does not name the group it was made
# under.
def test_only_the_intents_of_the_host_are_settled_and_a_group_is_named() raises:
    """Only the intents of the host are settled and a group is named."""
    var state_of_ops = _intent()
    var other = ServiceAssignments()
    _ = other.uninstall.insert(String("d2"), 1)
    _ = state_of_ops.assignments.insert(String("db"), other^)
    var fake = Fake()
    var store = ops_on_fake(fake, state_of_ops^)
    var state = _state_of("", True, List[String]())
    var def_ = ServiceDef("web", List[String]())
    def_.scope = Optional[GroupScope](
        GroupScope(GroupName.parse(String("farm")), Optional[Int](), 1, FailedHosts.CONTINUE, False)
    )
    var defs = List[ServiceDef]()
    defs.append(def_^)
    settle(store, Services.from_defs(defs^), state, id("d1"))
    assert_true(store.state().assignments.get(String("db")).value().uninstall.contains("d2"))
    assert_equal(len(fake.audit()), 1)
    assert_equal(fake.audit()[0].detail.host_group.value(), "farm")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
