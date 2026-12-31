# =============================================================================
# test_group_converge.mojo -- the convergence by host group.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-coordinator/src/group_converge_tests.rs that reach `aggregate` alone, and new
# behaviour tests of `scope_of`, `pair_convergence` and `group_has_hosts`, which the Rust file asserts through a `Farm` (a
# coordinator over an enrollment store, its heartbeats, its `Releases.Converge`, `WaitConverged`, `GetRelease` and status):
#
#   - ported: several_convergences_are_one_by_the_worst_state_with_everything_kept.
#   - covered here at the level of the function the Rust test reaches through the Farm: a_convergence_with_no_group_is_every_groups_that_lists_the_package,
#     a_convergence_that_names_a_group_is_that_groups_alone (`scope_of`), a_group_with_no_hosts_is_converged and
#     a_pair_with_no_desired_version_is_left_out_of_the_verdict (`pair_convergence`).
#   - not ported, deferred to the unit that holds the coordinator's `Core`: the_write_record_is_the_groups_when_one_group_is_meant,
#     a_release_is_read_for_a_group_that_lists_the_package, a_wait_ends_by_the_groups_it_reaches,
#     the_status_has_a_service_for_each_pair_of_a_group_and_a_package and get_answers_each_packages_convergence_in_the_group
#     (the stores under the coordinator's locks, the wait, `Releases.Status` and `GET`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Platform, Version

from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupDesired, HostGroup, HostGroups
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy

from hostkeeper_decide.consts import MAX_COUNT, QUIET_START
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.marks import Marks
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.settings import FailedHosts, GroupName, GroupScope
from hostkeeper_decide.testing import beat, desired, id, native, version

from hostkeeper_coordinator_fleet.converge_types import (
    Convergence,
    HaltNote,
    HostCounts,
    PickCounts,
    RoleCounts,
    State,
)
from hostkeeper_coordinator_fleet.group_converge import (
    Scope,
    Unreached,
    aggregate,
    group_has_hosts,
    pair_convergence,
    scope_of,
)
from hostkeeper_coordinator_fleet.testing import COMMIT

comptime NOW = 1_000


def _counts(role: String, at_desired: Int) -> RoleCounts:
    return RoleCounts(role, at_desired, 0, 0, 0)


def _part(wanted: Optional[String], state: State) raises -> Convergence:
    var out = Convergence(False, state, String("unknown"))
    if wanted:
        out.desired = Optional[Version](version(wanted.value()))
    return out^


def _names(roles: List[RoleCounts]) -> String:
    var out = String()
    for i in range(len(roles)):
        if i > 0:
            out += ","
        out += roles[i].role + ":" + String(roles[i].at_desired)
    return out^


def _state_of(states: List[State]) raises -> State:
    var parts = List[Convergence]()
    for i in range(len(states)):
        parts.append(_part(Optional[String]("2.0"), states[i]))
    return aggregate(parts, False, Optional[String](), String("unknown")).state


# Proves: several convergences are one: halted wins over blocked over in progress over converged, none at all is in progress with
# no version, the roles follow one another, the halt is the first, the counts of hosts not counted and of picks are summed, the
# hosts in repair of each follow one another, and the version named is the first group's, or the first that differs from the
# version a wait is for.
# Catches: a verdict that calls a farm converged while one group is not, or that loses the halt, the roles, the counts or the
# hosts in repair of one group.
def test_several_convergences_are_one_by_the_worst_state_with_everything_kept() raises:
    """Several convergences are one by the worst state with everything kept."""
    assert_true(_state_of([State.CONVERGED, State.CONVERGED]) == State.CONVERGED)
    assert_true(_state_of([State.CONVERGED, State.IN_PROGRESS]) == State.IN_PROGRESS)
    assert_true(_state_of([State.IN_PROGRESS, State.BLOCKED]) == State.BLOCKED)
    assert_true(_state_of([State.BLOCKED, State.HALTED, State.CONVERGED]) == State.HALTED)
    var none = aggregate(List[Convergence](), True, Optional[String](), String("unknown"))
    assert_true(none.state == State.IN_PROGRESS)
    assert_false(Bool(none.desired))
    assert_true(none.quiet)

    var first = _part(Optional[String]("2.0"), State.CONVERGED)
    first.roles.append(_counts("alpha", 2))
    var more = HostCounts.none()
    more.missing = 1
    more.deferred = 2
    first.hosts = Optional[HostCounts](more^)
    var picked = PickCounts()
    picked.picked = 3
    picked.no_target = 1
    picked.dropped.append("a1")
    first.picks = Optional[PickCounts](picked^)
    first.in_repair.append("a2")
    var second = _part(Optional[String]("3.0"), State.HALTED)
    second.roles.append(_counts("beta", 1))
    second.hosts = Optional[HostCounts](HostCounts(4, 1, 2, 3, 1))
    var later = PickCounts()
    later.picked = 1
    later.no_build_for_host = 2
    later.installer_dropped = 1
    later.dropped.append("b1")
    second.picks = Optional[PickCounts](later^)
    second.in_repair.append("b2")
    second.in_repair.append("b3")
    second.halt = Optional[HaltNote](HaltNote("b1", "c", version("3.0")))
    var parts = List[Convergence]()
    parts.append(first.copy())
    parts.append(second.copy())
    var sum = aggregate(parts, False, Optional[String](), String("unknown"))
    assert_equal(sum.desired.value().as_str(), "2.0")
    assert_equal(_names(sum.roles), "alpha:2,beta:1")
    assert_equal(sum.halt.value().node_id, "b1")
    assert_equal(sum.hosts.value(), HostCounts(5, 1, 2, 3, 3))
    var picks = sum.picks.value().copy()
    assert_equal(picks.picked, 4)
    assert_equal(picks.no_target, 1)
    assert_equal(picks.no_build_for_host, 2)
    assert_equal(picks.installer_dropped, 1)
    assert_equal(len(picks.dropped), 2)
    assert_equal(picks.dropped[0], "a1")
    assert_equal(picks.dropped[1], "b1")
    assert_equal(len(sum.in_repair), 3)
    assert_equal(sum.in_repair[0], "a2")
    assert_equal(sum.in_repair[2], "b3")
    assert_equal(sum.commit, "unknown")
    var waiting = aggregate(parts, False, Optional[String]("2.0"), String("unknown"))
    assert_equal(waiting.desired.value().as_str(), "3.0")
    # Every part differs from the version waited for: the first part's is the one named.
    var other = aggregate(parts, False, Optional[String]("9.0"), String("unknown"))
    assert_equal(other.desired.value().as_str(), "2.0")


def _groups(names: List[String], packages: List[List[String]]) raises -> HostGroups:
    var held = OrderedMap[HostGroup]()
    for i in range(len(names)):
        _ = held.insert(names[i], HostGroup(packages[i].copy(), Policy(), 1, "alice", 1800000000, OrderedMap[GroupDesired]()))
    return HostGroups(held^)


def _refusal(groups: HostGroups, defined: Bool, host_group: String, package: String) raises -> String:
    """Why a call that holds groups reaches no pair; empty when it reaches one."""
    try:
        _ = scope_of(True, groups, defined, host_group, package)
    except why:
        return String(why)
    return String()


def _wants() raises -> SMap[Desired]:
    var wants = SMap[Desired]()
    wants.put("web", desired("2.0", 0, 0))
    return wants^


# Proves: which pairs a call reads: a coordinator without host groups reads the rollout file's definition whatever is named; with
# none named, every group that lists the package (the package is known when the rollout file defines it or any group lists it);
# with one named, that group alone, when it lists the package.
# Catches: an unknown group read as the rollout file's, and a package no group lists read as known.
def test_a_convergence_names_the_groups_it_reads_by_what_the_call_names() raises:
    """A call reads the groups by what it names."""
    var groups = _groups(["alpha", "beta"], [["hostkeeper", "web"], ["hostkeeper"]])
    var plain = scope_of(False, groups, True, "alpha", "web")
    assert_true(plain.kind == Scope.SERVICE)
    var all = scope_of(True, groups, False, "", "web")
    assert_true(all.kind == Scope.ALL)
    var defined = scope_of(True, groups, True, "", "db")
    assert_true(defined.kind == Scope.ALL)
    var one = scope_of(True, groups, False, "alpha", "web")
    assert_true(one == Scope(Scope.ONE, "alpha"))
    assert_equal(String(one), "one(alpha)")
    assert_equal(String(plain), "service")
    assert_equal(String(all), "all")
    assert_equal(_refusal(groups, False, "", "nobody-knows"), "unknown_service")
    assert_equal(_refusal(groups, True, "beta", "web"), "not_in_host_group")
    assert_equal(_refusal(groups, True, "gamma", "web"), "not_in_host_group")
    assert_equal(_refusal(groups, True, "Bad Name", "web"), "not_in_host_group")
    assert_equal(_refusal(groups, True, "", "web"), "")
    assert_true(Unreached.NOT_IN_HOST_GROUP != Unreached.UNKNOWN_SERVICE)


def _group_def(group: String) raises -> ServiceDef:
    """The package `web` made for the group `group`, which runs on the hosts of the role named for it."""
    var def_ = ServiceDef("web", [group])
    def_.scope = Optional[GroupScope](GroupScope(GroupName.parse(group), Optional[Int](), MAX_COUNT, FailedHosts.CONTINUE, False))
    return def_^


def _want() raises -> Optional[Desired]:
    return Optional[Desired](desired("2.0", 0, 0))


# Proves: a group with no hosts is converged, whatever the quiet start says: the fleet has heard of none, the enrollment store
# holds none and the convergence names none in repair; a group the fleet has heard a host of, a store that holds one, or one that
# cannot be read has hosts, and its package waits for them.
# Catches: a group with no hosts never converged, and one with hosts converged for what it has not got.
def test_a_group_with_no_hosts_is_converged() raises:
    """A group with no hosts is converged."""
    var def_ = _group_def("alpha")
    var fleet = Fleet(0, QUIET_START)
    var ops = OpsState()
    var empty = pair_convergence(def_, _want(), fleet, ops, NOW, String(COMMIT), Optional[Bool](True))
    assert_true(empty.state == State.CONVERGED)
    var held = pair_convergence(def_, _want(), fleet, ops, NOW, String(COMMIT), Optional[Bool](False))
    assert_true(held.state == State.IN_PROGRESS)
    var unreadable = pair_convergence(def_, _want(), fleet, ops, NOW, String(COMMIT), Optional[Bool]())
    assert_true(unreadable.state == State.IN_PROGRESS)
    var heard = Fleet(0, QUIET_START)
    heard.note_node(id("a1"), Node("alpha", Platform.LINUX_X86_64, NOW))
    var known = pair_convergence(def_, _want(), heard, ops, NOW, String(COMMIT), Optional[Bool](True))
    assert_true(known.state == State.IN_PROGRESS)
    assert_true(group_has_hosts(heard, GroupName.parse("alpha"), Optional[Bool](True)))
    assert_false(group_has_hosts(heard, GroupName.parse("beta"), Optional[Bool](True)))
    assert_true(group_has_hosts(heard, GroupName.parse("beta"), Optional[Bool](False)))
    assert_true(group_has_hosts(heard, GroupName.parse("beta"), Optional[Bool]()))


# Proves: a pair with no desired version is in progress and is not made converged for having no hosts, and a package of the
# rollout file (made for no group) is the convergence of `convergence_of` as it is.
# Catches: a package nobody desires read converged because its group is empty.
def test_a_pair_with_no_desired_version_is_left_out_of_the_verdict() raises:
    """A pair with no desired version is not converged."""
    var def_ = _group_def("alpha")
    var fleet = Fleet(0, QUIET_START)
    var ops = OpsState()
    var unset = pair_convergence(def_, Optional[Desired](), fleet, ops, NOW, String(COMMIT), Optional[Bool](True))
    assert_true(unset.state == State.IN_PROGRESS)
    assert_false(Bool(unset.desired))
    var plain = ServiceDef("web", ["daemon"])
    var rollout = pair_convergence(plain, _want(), fleet, ops, NOW, String(COMMIT), Optional[Bool](True))
    assert_true(rollout.state == State.IN_PROGRESS)
    assert_equal(rollout.commit, "unknown")


# Proves: a group every host of which is cordoned for repair has hosts, none counted: its package is never converged, and names
# the hosts in repair.
# Catches: a group read as empty for having no counted host.
def test_a_group_every_host_of_which_is_cordoned_is_not_converged() raises:
    """A group every host of which is cordoned is not converged."""
    var def_ = _group_def("alpha")
    var fleet = Fleet(0, QUIET_START)
    fleet.record_named_in("web", id("a1"), "alpha", beat("2.0"), NOW)
    var marks = Marks()
    _ = marks.cordoned_for_repair.add("a1")
    _ = marks.in_maintenance.add("a1")
    fleet.set_marks(marks^)
    var c = pair_convergence(def_, _want(), native(fleet, _wants()), OpsState(), NOW, String(COMMIT), Optional[Bool](True))
    assert_true(c.state == State.IN_PROGRESS)
    assert_equal(len(c.in_repair), 1)
    assert_equal(c.in_repair[0], "a1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
