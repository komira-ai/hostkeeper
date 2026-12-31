# =============================================================================
# test_group_assign.mojo -- the operator's assignment calls once the coordinator holds host groups.
# =============================================================================
#
# Ports, of crates/hostkeeper-coordinator/src/group_calls_tests.rs, the tests of the minimum version of a group, of the refusal of
# an assignment where groups place the packages and of what `Services.List` answers for them:
# `a_minimum_version_of_a_group_is_written_to_the_group_and_audited`,
# `a_minimum_version_of_a_role_that_is_no_group_is_refused`, `a_package_only_a_group_lists_takes_a_minimum_version`,
# `an_assignment_is_refused_where_groups_place_the_packages` and `services_list_names_the_groups_that_list_each_package`, and the
# part of `a_change_that_cannot_be_written_is_refused_and_changes_nothing` that is the minimum version (its resume of a plan and
# clear of halts are test_group_rollouts.mojo's). The pause, resume and advance of a plan are test_group_rollouts.mojo's and
# test_group_advance.mojo's, the hold of a group test_group_holds.mojo's and `Audit.List` test_audit_list.mojo's; `Hosts.List` and
# `Hosts.Get` (`hosts_name_their_group`) are the step that serves them (H11).
# Differences: the groups are the ones a `World` puts in memory, each listing the coordinator's own package as the Rust farm's
# do; a host of no group is an enrolled host of none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import ListServicesRequest, MinVersion as ProtoMinVersion, ServicesRefusal

from hostkeeper_coordinator_groups.assign import list_services
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_assign import (
    assign_to,
    hold_on,
    min_of_host,
    refusal_of_assign,
    refusal_of_min,
    refusal_of_unassign,
    scope_host,
    set_min,
)
from hostkeeper_coordinator_groups.testing_host_groups import NONE, SELF, World, packages_of
from hostkeeper_coordinator_fleet.testing import web_db_services

comptime _S = ServicesRefusal


def _role_min(version_text: String, name: String) -> Optional[ProtoMinVersion]:
    return Optional[ProtoMinVersion](ProtoMinVersion(version_text.copy(), 1, Optional[String](name.copy()), Optional[String]()))


def _on(*specs: String) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    for spec in specs:
        var at = String(spec).find("@").or_else(-1)
        out.append((String(String(spec)[byte = 0:at]), String(String(spec)[byte = at + 1 :])))
    return out^


def _farm() raises -> World:
    """Alpha (a1, a2) and beta (b1) list `web`, and alpha lists `cfg` as well; gamma (c1) lists `db`. `web` 1.0 is desired in
    alpha and beta, and every host runs it."""
    var world = World()
    world.rig.c.core.services = web_db_services()
    _ = world.put("alpha", packages_of(SELF, "web", "cfg"))
    _ = world.put("beta", packages_of(SELF, "web"))
    _ = world.put("gamma", packages_of(SELF, "db"))
    world.host("a1", "alpha")
    world.host("a2", "alpha")
    world.host("b1", "beta")
    world.host("c1", "gamma")
    world.deploy("", "web", "1.0", 1)
    world.deploy("alpha", "cfg", "1.0", 5)
    world.deploy("gamma", "db", "1.0", 6)
    assert_equal(world.told("a1", _on("web@1.0", "cfg@1.0")), "")
    assert_equal(world.told("a2", _on("web@1.0", "cfg@1.0")), "")
    assert_equal(world.told("b1", _on("web@1.0")), "")
    assert_equal(world.told("c1", _on("db@1.0")), "")
    return world^


def _group_min(world: World, group: String, package: String) -> String:
    """The minimum version of `package` the marks of `group` hold, or `none`."""
    var held = world.ops().host_groups.groups.get(group)
    if not held:
        return String("none")
    var marks = held.value().get(package)
    if not marks or not marks.value().min_version:
        return String("none")
    return marks.value().min_version.value().as_str()


def _joined(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        out += items[i] + ","
    return out^


# Proves: a minimum version set for a role scope is the minimum of the package in the group of that name: it is written to the
# group's marks and to no other group's, audited `set_min_version` naming the group, leaves the group's generation, and an empty
# version removes it.
# Catches: a minimum version that is written to the assignments of a role no group has, or that raises the generation of the
# group.
def test_a_minimum_version_of_a_group_is_written_to_the_group_and_audited() raises:
    var world = _farm()
    var generation = world.group("alpha").generation
    var audited = len(world.audit())

    var done = set_min(world, "web", _role_min("1.0", "alpha"))
    var entry = done.entry.value().copy()
    assert_equal(entry.action, "set_min_version")
    assert_equal(entry.host_group.value(), "alpha")
    assert_equal(entry.service.value(), "web")
    assert_equal(_group_min(world, "alpha", "web"), "1.0")
    assert_equal(_group_min(world, "beta", "web"), "none")
    var assigned = world.ops().assignments.get("web")
    assert_true(not assigned or len(assigned.value().host_min_versions) == 0)
    assert_equal(len(world.audit_after(audited)), 1)
    assert_equal(world.group("alpha").generation, generation)

    _ = set_min(world, "web", _role_min("", "alpha"))
    assert_equal(_group_min(world, "alpha", "web"), "none")


# Proves: a minimum version of a role scope is refused `unknown_host_group` when no group has the name, `not_in_host_group` when
# the group does not list the package, `below_min_version` when it is above the group's desired version, and `invalid_request` for
# a name that breaks the grammar or a version that does not parse; a host scope is as it is without groups, its ceiling the desired
# version of the host's group (none for a host of no group); nothing changes.
# Catches: a role that is read as a role of the rollout file where groups are held.
def test_a_minimum_version_of_a_role_that_is_no_group_is_refused() raises:
    var world = _farm()
    var before = world.state()
    assert_equal(refusal_of_min(world, "web", _role_min("1.0", "nothing")), _S.SERVICES_REFUSAL_UNKNOWN_HOST_GROUP)
    assert_equal(refusal_of_min(world, "web", _role_min("1.0", "Bad Name")), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    assert_equal(refusal_of_min(world, "web", _role_min("1.0", "gamma")), _S.SERVICES_REFUSAL_NOT_IN_HOST_GROUP)
    assert_equal(refusal_of_min(world, "web", _role_min("3.0", "alpha")), _S.SERVICES_REFUSAL_BELOW_MIN_VERSION)
    assert_equal(refusal_of_min(world, "web", _role_min("x.y", "alpha")), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    assert_equal(refusal_of_min(world, "web", min_of_host("3.0", "a1")), _S.SERVICES_REFUSAL_BELOW_MIN_VERSION)
    assert_true(world.state().same(before))

    world.enroll("lone")
    assert_equal(world.told("lone", List[Tuple[String, String]]()), "")
    assert_equal(refusal_of_min(world, "web", min_of_host("9.0", "lone")), NONE, "a host of no group has no ceiling")
    assert_equal(refusal_of_min(world, "web", min_of_host("1.0", "a1")), NONE, "a host's minimum")
    assert_equal(
        world.ops().assignments.get("web").value().host_min_versions.get("a1").value().as_str(), "1.0"
    )


# Proves: a package only a group lists (the rollout file does not define it) takes a minimum version of its group, and not of a
# group that does not list it.
# Catches: a minimum version for a package only a group lists that is refused as unknown.
def test_a_package_only_a_group_lists_takes_a_minimum_version() raises:
    var world = _farm()
    _ = set_min(world, "cfg", _role_min("1.0", "alpha"))
    assert_equal(_group_min(world, "alpha", "cfg"), "1.0")
    assert_equal(refusal_of_min(world, "cfg", _role_min("1.0", "beta")), _S.SERVICES_REFUSAL_NOT_IN_HOST_GROUP)


# Proves: `Assign` and `Unassign` are refused `placed_by_host_group` once a group is held, for a host and for a role, and change
# nothing; nothing is read of the request first.
# Catches: an assignment written that no decision reads, which would look like a placement.
def test_an_assignment_is_refused_where_groups_place_the_packages() raises:
    var world = _farm()
    var before = world.state()
    assert_equal(refusal_of_assign(world, "web", "a1", ""), _S.SERVICES_REFUSAL_PLACED_BY_HOST_GROUP)
    assert_equal(refusal_of_unassign(world, "web", "a1", "", True), _S.SERVICES_REFUSAL_PLACED_BY_HOST_GROUP)
    assert_equal(refusal_of_assign(world, "web", "", "alpha"), _S.SERVICES_REFUSAL_PLACED_BY_HOST_GROUP)
    assert_equal(refusal_of_unassign(world, "web", "", "alpha", True), _S.SERVICES_REFUSAL_PLACED_BY_HOST_GROUP)
    assert_true(world.state().same(before))


# Proves: `Services.List` answers each package the rollout file defines or a group lists, with `host_groups` the groups that list
# it, the hosts of those groups as `hosts` and `assigned`, the minimum version of each group as a role scope named by the group,
# and the desired version when every group agrees (none when they differ); `roles` and `assignments` are empty.
# Catches: a list that shows the rollout file's roles for packages groups place, or leaves out a package only a group lists.
def test_services_list_names_the_groups_that_list_each_package() raises:
    var world = _farm()
    _ = set_min(world, "web", _role_min("1.0", "beta"))
    _ = set_min(world, "web", min_of_host("1.0", "a2"))
    hold_on(world, "web", scope_host("a1"))

    var listed = list_services(world.rig.c, world.seams, caller(), ListServicesRequest())
    assert_equal(len(listed.services), 4)
    assert_equal(listed.services[0].service, "cfg")
    assert_equal(listed.services[1].service, "db")
    assert_equal(listed.services[2].service, SELF)
    assert_equal(listed.services[3].service, "web")
    var web = listed.services[3].copy()
    assert_equal(_joined(web.host_groups), "alpha,beta,")
    assert_equal(len(web.roles), 0)
    assert_equal(len(web.assignments), 0)
    var hosts = web.hosts.copy()
    assert_equal(len(hosts), 3)
    assert_true("a1," in _joined(hosts) and "a2," in _joined(hosts) and "b1," in _joined(hosts))
    assert_equal(web.desired_version.value(), "1.0")
    assert_equal(len(web.holds), 1)
    assert_equal(len(web.min_versions), 2)
    assert_equal(web.min_versions[0]._oneof0_case, 1)
    assert_equal(web.min_versions[0].role.value(), "beta")
    assert_equal(web.min_versions[0].version, "1.0")
    assert_equal(web.min_versions[1]._oneof0_case, 2)
    assert_equal(web.min_versions[1].host.value(), "a2")
    assert_equal(web.min_versions[1].version, "1.0")
    assert_equal(len(web.assigned), 3)
    assert_equal(web.assigned[0].node_id, "a1")
    assert_equal(web.assigned[0].role, "alpha")
    assert_equal(len(web.assigned[0].holds), 1)
    assert_equal(web.assigned[1].node_id, "a2")
    assert_equal(web.assigned[1].role, "alpha")
    assert_equal(len(web.assigned[1].holds), 0)
    assert_equal(web.assigned[2].node_id, "b1")
    assert_equal(web.assigned[2].role, "beta")
    assert_equal(len(web.assigned[2].holds), 0)
    assert_equal(_joined(listed.services[0].host_groups), "alpha,")
    assert_equal(_joined(listed.services[1].host_groups), "gamma,")
    assert_equal(_joined(listed.services[2].host_groups), "alpha,beta,gamma,")

    world.deploy("alpha", "web", "2.0", 2)
    var again = list_services(world.rig.c, world.seams, caller(), ListServicesRequest())
    assert_false(Bool(again.services[3].desired_version))


# Proves: a minimum version that cannot be written is refused `store_failed` and changes nothing, and is made once the store takes
# writes again.
# Catches: a change made in memory that storage does not hold, which a restart would lose.
def test_a_change_that_cannot_be_written_is_refused_and_changes_nothing() raises:
    var world = _farm()
    var before = world.state()
    world.rig.fake.fail()
    assert_equal(refusal_of_min(world, "web", _role_min("1.0", "alpha")), _S.SERVICES_REFUSAL_STORE_FAILED)
    world.rig.fake.heal()
    assert_true(world.state().same(before))
    assert_equal(refusal_of_min(world, "web", _role_min("1.0", "alpha")), NONE)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
