# =============================================================================
# test_group_uninstall.mojo -- the uninstall intents a change of a host group writes and cancels.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/group_uninstall_tests.rs: who is asked to uninstall what, the generations that order a
# host's uninstalls, and the intents a change takes back. Every test of the file is ported under its Rust name;
# `cancel_all_uninstalls`, which the Rust file does not test on its own (a host put in no group is covered by the host-group
# calls' tests, which run the coordinator), is asserted in one new test.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, HostId, Platform

from hostkeeper_coordinator_store.assignment import ServiceAssignments
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.testing import id

from hostkeeper_coordinator_fleet.group_uninstall import (
    Wanted,
    cancel_all_uninstalls,
    cancel_uninstalls,
    listed_by,
    order_uninstalls,
)


def _names(list: String) -> List[String]:
    """The names of `list`, comma separated."""
    var out = List[String]()
    for name in list.split(","):
        out.append(String(name))
    return out^


def _fleet_of(hosts: List[String], services: List[String]) raises -> Fleet:
    """A fleet of the hosts `hosts`, each last heard listing the services of the same position of `services` (comma separated)."""
    var fleet = Fleet(0, QUIET_START)
    for i in range(len(hosts)):
        var node = Node(String("web"), Platform.LINUX_X86_64, 5)
        if services[i].byte_length() > 0:
            var listed = _names(services[i])
            for j in range(len(listed)):
                node.announced.put(listed[j], Health.HEALTHY)
        fleet.note_node(id(hosts[i]), node^)
    return fleet^


def _held(state: OpsState, package: String) -> ServiceAssignments:
    return state.assignments.get(package).value().copy()


def _generations(entries: ServiceAssignments) -> String:
    """The intents of `entries` as `host=generation` words."""
    var out = String()
    for i in range(len(entries.uninstall)):
        if i != 0:
            out += " "
        out += String(entries.uninstall.key_at(i), "=", entries.uninstall.value_at(i))
    return out^


def _entry(service: String, node: String) -> AuditEntry:
    var entry = AuditEntry.new("coordinator", "uninstall_cancelled")
    entry.service = Optional[String](service)
    entry.node_id = Optional[String](node)
    entry.host_group = Optional[String]("alpha")
    return entry^


# Proves: of the packages asked about, in the order given, each is paired with the hosts among those named whose last heartbeat
# lists it, in the order of the hosts; a package no named host lists is left out, and a host the fleet never heard from lists
# nothing.
# Catches: an uninstall ordered of a host that never listed the package (a hand-installed one is never touched, and a host that
# has none has nothing to uninstall).
def test_only_the_packages_a_host_listed_are_paired_with_it() raises:
    """Only the packages a host listed are paired with it."""
    var fleet = _fleet_of(_names("d1,d2,d3"), _lists())
    var hosts = List[HostId]()
    hosts.append(id("d1"))
    hosts.append(id("d2"))
    hosts.append(id("d3"))
    hosts.append(id("unheard"))
    var wanted = listed_by(fleet, _names("cfg,svc,never"), hosts)
    assert_equal(len(wanted), 2)
    assert_equal(wanted[0].package, "cfg")
    assert_equal(len(wanted[0].hosts), 1)
    assert_equal(wanted[0].hosts[0], "d1")
    assert_equal(wanted[1].package, "svc")
    assert_equal(len(wanted[1].hosts), 2)
    assert_equal(wanted[1].hosts[0], "d1")
    assert_equal(wanted[1].hosts[1], "d2")


def _lists() -> List[String]:
    """What `d1`, `d2` and `d3` list."""
    var out = List[String]()
    out.append("svc,cfg")
    out.append("svc")
    out.append("other")
    return out^


def _wanted() -> List[Wanted]:
    var out = List[Wanted]()
    out.append(Wanted("cfg", _names("d1")))
    out.append(Wanted("svc", _names("d1,d2")))
    return out^


# Proves: the intents are written one generation above the highest any package has been given, the first package of the order the
# lowest and each next one more, each package's own counter raised to its generation, and every one of its hosts given that
# generation.
# Catches: two packages given one order id, or an intent a later `Unassign` cannot be told from, or a package listed after the one
# it configures uninstalled after it.
def test_each_package_is_given_a_generation_above_every_one_given_before() raises:
    """Each package is given a generation above every one given before."""
    var state = OpsState()
    var old = ServiceAssignments()
    old.uninstall_generation = 7
    _ = state.assignments.insert("old", old^)
    var wanted = _wanted()
    order_uninstalls(state, wanted)
    assert_equal(_held(state, "cfg").uninstall_generation, UInt64(8))
    assert_equal(_held(state, "svc").uninstall_generation, UInt64(9))
    assert_equal(_generations(_held(state, "cfg")), "d1=8")
    assert_equal(_generations(_held(state, "svc")), "d1=9 d2=9")
    assert_equal(_held(state, "old").uninstall_generation, UInt64(7))

    var fresh = OpsState()
    var first = List[Wanted]()
    first.append(Wanted("cfg", _names("d1")))
    order_uninstalls(fresh, first)
    assert_equal(_held(fresh, "cfg").uninstall_generation, UInt64(1))
    order_uninstalls(fresh, List[Wanted]())
    assert_equal(len(fresh.assignments), 1)


# Proves: cancelling drops the intents of the hosts named for the packages named, answers one `uninstall_cancelled` entry by the
# coordinator for each (naming the group of the change), packages first and hosts in order, keeps the counter of a package whose
# last intent went, and touches neither a host not named, a package not named, nor a package that has no entry.
# Catches: a package put back in a group that is still uninstalled from its hosts, or a cancelled intent that leaves no audit
# entry.
def test_cancelling_drops_the_named_intents_and_answers_one_entry_each() raises:
    """Cancelling drops the named intents and answers one entry each."""
    var state = OpsState()
    var wanted = List[Wanted]()
    wanted.append(Wanted("cfg", _names("d1,d2")))
    wanted.append(Wanted("svc", _names("d1")))
    order_uninstalls(state, wanted)
    var entries = cancel_uninstalls(state, "alpha", _names("svc,cfg,none"), _names("d1,d3"))
    assert_equal(len(entries), 2)
    assert_true(entries[0] == _entry("svc", "d1"))
    assert_true(entries[1] == _entry("cfg", "d1"))
    assert_equal(_generations(_held(state, "cfg")), "d2=1")
    var svc = ServiceAssignments()
    svc.uninstall_generation = 2
    assert_true(_held(state, "svc") == svc)
    assert_false(state.assignments.contains("none"))


# Proves: a host put in no group has every intent of its own cancelled, as one `uninstall_cancelled` entry by the coordinator
# naming no group for each, packages in order; another host's intents stand, and a package left with no intent and no counter
# is dropped from the state.
# Catches: a host moved out of every group that is still ordered to uninstall, or an assignment that holds nothing kept in the
# ops file.
def test_a_host_put_in_no_group_has_every_intent_of_its_own_cancelled() raises:
    """A host put in no group has every intent of its own cancelled."""
    var state = OpsState()
    var wanted = List[Wanted]()
    wanted.append(Wanted("cfg", _names("d1")))
    wanted.append(Wanted("svc", _names("d1,d2")))
    order_uninstalls(state, wanted)
    var empty = ServiceAssignments()
    _ = state.assignments.insert("empty", empty^)
    var entries = cancel_all_uninstalls(state, _names("d1,d9"))
    assert_equal(len(entries), 2)
    var cfg = AuditEntry.new("coordinator", "uninstall_cancelled")
    cfg.service = Optional[String]("cfg")
    cfg.node_id = Optional[String]("d1")
    var svc = AuditEntry.new("coordinator", "uninstall_cancelled")
    svc.service = Optional[String]("svc")
    svc.node_id = Optional[String]("d1")
    assert_true(entries[0] == cfg)
    assert_true(entries[1] == svc)
    assert_equal(_generations(_held(state, "svc")), "d2=2")
    assert_equal(_held(state, "cfg").uninstall_generation, UInt64(1))
    assert_false(state.assignments.contains("empty"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
