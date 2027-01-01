# =============================================================================
# test_group_reach.mojo -- which host groups a call about one package reaches.
# =============================================================================
#
# No Rust test of its own: crates/hostkeeper-coordinator/src/group_reach.rs is tested through the calls that use it
# (group_calls_tests.rs: `a_resume_without_a_group_needs_exactly_one_group_to_list_the_package`, the pause and minimum-version
# tests, ported in test_group_rollouts.mojo, test_group_advance.mojo and test_group_assign.mojo). These tests drive the functions
# over groups held in memory: a group that is named, none named, a name that is no group name, a package no group lists, the
# definition of a package only a group lists, the `GroupReach` seam of a force, and a role scope that names no group.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import ReleasesRefusal
from hostkeeper_proto.rollouts import RolloutsRefusal

from hostkeeper_decide.services import Services

from hostkeeper_coordinator_fleet.force_targets import ForceRefused
from hostkeeper_coordinator_fleet.group_force import GroupReach

from hostkeeper_coordinator_store.holds import HoldScope
from hostkeeper_coordinator_store.host_groups import GroupDesired, GroupName, HostGroup
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy

from hostkeeper_coordinator_groups.group_reach import (
    GroupsReach,
    Missed,
    Unique,
    listing,
    lists,
    package_def_of,
    reach,
    reach_one,
    releases_refusal,
    rollouts_refusal,
)


def _group(*packages: String) -> HostGroup:
    var listed = List[String]()
    for p in packages:
        listed.append(String(p))
    return HostGroup(listed^, Policy(), 1, "alice", 1800000000, OrderedMap[GroupDesired]())


def _groups() -> OrderedMap[HostGroup]:
    """Alpha lists `web` and `cfg`, beta lists `web`, gamma lists `db`."""
    var out = OrderedMap[HostGroup]()
    _ = out.insert("gamma", _group("db", "hostkeeper"))
    _ = out.insert("alpha", _group("web", "cfg", "hostkeeper"))
    _ = out.insert("beta", _group("web", "hostkeeper"))
    return out^


def _missed(groups: OrderedMap[HostGroup], package: String, named: String) -> Optional[Missed]:
    try:
        _ = reach(groups, OpsState(), Services(), package, named)
    except e:
        return Optional[Missed](e)
    return Optional[Missed]()


def _names(reached: List[GroupName]) -> String:
    var out = String()
    for i in range(len(reached)):
        out += reached[i].as_str() + ";"
    return out


# Proves: the groups that list a package are named in name order, and a group lists exactly the packages of its list.
# Catches: a listing in the order the groups were put in, or one that names a group that does not list the package.
def test_the_groups_that_list_a_package_are_named_in_name_order() raises:
    assert_equal(_names(listing(_groups(), "web")), "alpha;beta;")
    assert_equal(_names(listing(_groups(), "db")), "gamma;")
    assert_equal(_names(listing(_groups(), "nothing")), "")
    assert_true(lists(_group("web"), "web"))
    assert_false(lists(_group("web"), "we"))


# Proves: a call that names no group reaches every group that lists the package in name order, each with the definition of the
# package in it; one that names a group reaches that group alone.
# Catches: a call that reaches a group that does not list the package, or the first group only.
def test_a_call_reaches_every_group_that_lists_the_package_or_the_one_it_names() raises:
    var all = reach(_groups(), OpsState(), Services(), "web", "")
    assert_equal(len(all), 2)
    assert_equal(all[0].name.as_str(), "alpha")
    assert_equal(all[1].name.as_str(), "beta")
    assert_equal(all[0].def_.name, "web")
    assert_equal(all[0].def_.scope.value().group.as_str(), "alpha")
    var one = reach(_groups(), OpsState(), Services(), "web", "beta")
    assert_equal(len(one), 1)
    assert_equal(one[0].name.as_str(), "beta")


# Proves: a name that is no group name is `BAD_NAME`; a group that does not exist, a group that does not list the package and a
# package no group lists are `NOT_LISTED`; each is the refusal of its call's enum.
# Catches: a bad name read as a group that does not list the package, or the other way round.
def test_a_call_that_reaches_no_group_says_why() raises:
    assert_true(_missed(_groups(), "web", "Bad Name").value() == Missed.BAD_NAME)
    assert_true(_missed(_groups(), "web", "delta").value() == Missed.NOT_LISTED)
    assert_true(_missed(_groups(), "web", "gamma").value() == Missed.NOT_LISTED)
    assert_true(_missed(_groups(), "nothing", "").value() == Missed.NOT_LISTED)
    assert_false(Bool(_missed(_groups(), "web", "alpha")))
    assert_equal(releases_refusal(Missed.BAD_NAME), ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
    assert_equal(releases_refusal(Missed.NOT_LISTED), ReleasesRefusal.RELEASES_REFUSAL_NOT_IN_HOST_GROUP)
    assert_equal(rollouts_refusal(Unique.of_missed(Missed.BAD_NAME)), RolloutsRefusal.ROLLOUTS_REFUSAL_INVALID_REQUEST)
    assert_equal(rollouts_refusal(Unique.of_missed(Missed.NOT_LISTED)), RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_IN_HOST_GROUP)
    assert_equal(rollouts_refusal(Unique.of_ambiguous()), RolloutsRefusal.ROLLOUTS_REFUSAL_AMBIGUOUS_HOST_GROUP)
    assert_equal(String(Missed.BAD_NAME), "bad_name")
    assert_equal(String(Unique.of_ambiguous()), "ambiguous")
    assert_equal(String(Unique.of_missed(Missed.NOT_LISTED)), "not_listed")


# Proves: a call that needs one group takes the only group that lists the package when it names none, the group it names, and is
# ambiguous for a package more than one group lists; a call that reaches none is refused as `reach` refuses it.
# Catches: a call without a group that takes the first of two groups.
def test_a_call_that_needs_one_group_is_ambiguous_for_a_package_two_groups_list() raises:
    assert_equal(reach_one(_groups(), OpsState(), Services(), "db", "").name.as_str(), "gamma")
    assert_equal(reach_one(_groups(), OpsState(), Services(), "web", "beta").name.as_str(), "beta")
    var refused = False
    try:
        _ = reach_one(_groups(), OpsState(), Services(), "web", "")
    except e:
        refused = e == Unique.of_ambiguous()
    assert_true(refused)
    refused = False
    try:
        _ = reach_one(_groups(), OpsState(), Services(), "nothing", "")
    except e:
        refused = e == Unique.of_missed(Missed.NOT_LISTED)
    assert_true(refused)


# Proves: a package only a group lists is known with every setting at its default, a package nothing names is not, and the file's
# definition is the one answered for a package it defines.
# Catches: a package that a group lists but the rollout file does not, refused as unknown.
def test_a_package_only_a_group_lists_is_known_with_its_defaults() raises:
    var file = Services.parse('[[service]]\nname = "web"\nroles = ["daemon"]\n')
    assert_equal(len(package_def_of(_groups(), file, "web").value().roles), 1)
    var only = package_def_of(_groups(), file, "cfg").value().copy()
    assert_equal(only.name, "cfg")
    assert_equal(len(only.roles), 0)
    assert_false(Bool(package_def_of(_groups(), file, "nothing")))


# Proves: the `GroupReach` of a force answers the definitions of the packages and the groups reached, each with the services of
# the group, and refuses a call that reaches none with the `ReleasesRefusal` of the reason.
# Catches: a force that reaches a group that does not list the package, or a refusal of the wrong enum.
def test_the_group_reach_of_a_force_answers_the_groups_and_refuses_the_rest() raises:
    var seam = GroupsReach(_groups(), OpsState(), Services())
    assert_true(Bool(seam.package_def("db")))
    assert_false(Bool(seam.package_def("nothing")))
    var reached = seam.reach("web", "")
    assert_equal(len(reached), 2)
    assert_equal(reached[0].name.as_str(), "alpha")
    assert_equal(len(reached[0].services.names()), 3)
    assert_equal(len(reached[1].services.names()), 2)
    var refused = Optional[ForceRefused]()
    try:
        _ = seam.reach("web", "Bad Name")
    except e:
        refused = Optional[ForceRefused](e.copy())
    assert_equal(refused.value().number, ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
    refused = Optional[ForceRefused]()
    try:
        _ = seam.reach("db", "alpha")
    except e:
        refused = Optional[ForceRefused](e.copy())
    assert_equal(refused.value().number, ReleasesRefusal.RELEASES_REFUSAL_NOT_IN_HOST_GROUP)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
