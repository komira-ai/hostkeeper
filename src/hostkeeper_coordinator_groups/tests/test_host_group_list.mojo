# =============================================================================
# test_host_group_list.mojo -- `HostGroups.List` and `HostGroups.Get`: what they answer, the pages, and each refusal.
# =============================================================================
#
# Ports the eight tests of crates/hostkeeper-coordinator/src/host_group_list_tests.rs (`List` and `Get` change nothing).
# Differences: a coordinator without enrollment is the `NoEnrollment` seam; the records that cannot be read are the fake
# enrollment's broken reads, which fail every read of every call that reads them.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import (
    GetHostGroupResponse,
    HostGroupsRefusal,
    ListHostGroupsResponse,
)
from hostkeeper_proto.operator import ConvergenceState

from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_groups.operator_host_groups import (
    HostGroupsRefused,
    MAX_PAGE,
    host_groups_get,
    host_groups_list,
    host_groups_remove,
    page_size,
)
from hostkeeper_coordinator_groups.seams import NoEnrollment
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import (
    NONE,
    SELF,
    World,
    get_of,
    list_of,
    packages_of,
    refusal_of_put,
    remove_of,
)


def _names_of(listed: ListHostGroupsResponse) -> String:
    var out = String()
    for i in range(len(listed.host_groups)):
        out += listed.host_groups[i].group.value().name + ";"
    return out^


def _list(mut world: World, limit: UInt32, token: String) raises -> ListHostGroupsResponse:
    return host_groups_list(world.rig.c, world.enrolled, caller(), list_of(limit, token))


def _get(mut world: World, group: String, limit: UInt32, token: String) raises -> GetHostGroupResponse:
    return host_groups_get(world.rig.c, world.seams, world.enrolled, caller(), get_of(group, limit, token))


def _list_refusal(mut world: World, who: Caller, token: String) -> Int:
    try:
        _ = host_groups_list(world.rig.c, world.enrolled, who, list_of(0, token))
    except refused:
        return refused.number
    return NONE


def _get_refusal(mut world: World, who: Caller, group: String, token: String) -> Int:
    try:
        _ = host_groups_get(world.rig.c, world.seams, world.enrolled, who, get_of(group, 0, token))
    except refused:
        return refused.number
    return NONE


# Proves: a request for 0 groups or hosts is a request for the most, a request for more than the most gets the most, and any other
# number is itself.
# Catches: a page of nothing for the `limit` of 0 that means "the default".
def test_a_page_is_the_limit_asked_capped_and_zero_is_the_cap() raises:
    assert_equal(MAX_PAGE, 256)
    assert_equal(page_size(0), 256)
    assert_equal(page_size(1), 1)
    assert_equal(page_size(256), 256)
    assert_equal(page_size(257), 256)
    assert_equal(page_size(UInt32.MAX), 256)


# Proves: `List` answers each group by name with its body, policy, generation, the number of enrolled hosts in it (those moving
# into it among them, a denied host and a host in another group not), and per package its desired version where one is set; it
# answers neither a minimum version nor a convergence, which `Get` does.
# Catches: a count of hosts that includes a retired host or leaves out one that is moving, a desired version attached to the wrong
# package, or a `List` that answers `Get`'s fields.
def test_list_answers_each_group_with_its_host_count_and_desired_versions() raises:
    var world = World()
    for host in ["d1", "d2", "d3", "d4"]:
        world.enroll(String(host))
    _ = world.put("beta", packages_of(SELF, "svc"))
    _ = world.put("alpha", packages_of(SELF, "svc", "cfg"))
    world.seed_desired("alpha", "svc", "1.2")
    _ = world.move_to("d1", "alpha")
    _ = world.move_to("d2", "alpha")
    _ = world.move_to("d3", "alpha")
    _ = world.move_to("d4", "beta")
    world.enrolled.deny("d3")
    var before = world.state()

    var listed = _list(world, 0, "")
    assert_equal(_names_of(listed), "alpha;beta;")
    assert_equal(listed.next_page_token, "")
    ref alpha = listed.host_groups[0]
    assert_equal(alpha.generation, 1)
    assert_equal(alpha.hosts, 2)
    assert_equal(listed.host_groups[1].hosts, 1)
    assert_equal(len(alpha.packages), 3)
    assert_equal(alpha.packages[0].package, SELF)
    assert_false(Bool(alpha.packages[0].desired_version))
    assert_false(Bool(alpha.packages[0].min_version))
    assert_false(Bool(alpha.packages[0].convergence))
    assert_equal(alpha.packages[1].package, "svc")
    assert_equal(alpha.packages[1].desired_version.value(), "1.2")
    assert_false(Bool(alpha.packages[1].min_version))
    assert_false(Bool(alpha.packages[1].convergence))
    assert_equal(alpha.packages[2].package, "cfg")
    assert_false(Bool(alpha.packages[2].desired_version))
    assert_true(world.state().same(before))


# Proves: `List` pages by name: a page of 2 of 3 groups names the last of them as the token of the next, whose page holds the third
# and no token; a page that holds exactly the groups left names no token; the token of the last name of the last page lists
# nothing; a request for 1 walks all three one at a time.
# Catches: a page that repeats the group of its token, skips one, or names a token past the end.
def test_list_pages_by_name_with_the_last_name_as_the_token() raises:
    var world = World()
    for group in ["c-group", "a-group", "b-group"]:
        _ = world.put(String(group), packages_of(SELF))
    var first = _list(world, 2, "")
    assert_equal(_names_of(first), "a-group;b-group;")
    assert_equal(first.next_page_token, "b-group")
    var second = _list(world, 2, first.next_page_token)
    assert_equal(_names_of(second), "c-group;")
    assert_equal(second.next_page_token, "")
    var exact = _list(world, 3, "")
    assert_equal(len(exact.host_groups), 3)
    assert_equal(exact.next_page_token, "")
    assert_equal(len(_list(world, 5, "c-group").host_groups), 0)
    var walked = String()
    var token = String()
    while True:
        var one = _list(world, 1, token)
        walked += _names_of(one)
        token = one.next_page_token
        if len(token.as_bytes()) == 0:
            break
    assert_equal(walked, "a-group;b-group;c-group;")
    assert_equal(len(_list(world, 0, "zzz").host_groups), 0)


# Proves: `List` with no group held answers no group, and a coordinator without enrollment counts no host in a group it holds.
def test_list_answers_nothing_for_no_group_and_no_hosts_without_enrollment() raises:
    var world = World()
    var listed = _list(world, 0, "")
    assert_equal(len(listed.host_groups), 0)
    assert_equal(listed.next_page_token, "")

    _ = world.put("alpha", packages_of(SELF))
    var none = NoEnrollment()
    var counted = host_groups_list(world.rig.c, none, caller(), list_of(0, ""))
    assert_equal(counted.host_groups[0].hosts, 0)


# Proves: `List` and `Get` refuse a CI token `forbidden` and no token `unauthorized`, a page token that is no group name (for
# `List`) or no node id (for `Get`) and a name that is no group name `invalid_request`, a group not held `unknown_host_group`;
# each changes nothing.
def test_list_and_get_refuse_a_caller_a_bad_token_and_an_unknown_group() raises:
    var world = World()
    _ = world.put("alpha", packages_of(SELF))
    var before = world.state()
    assert_equal(_list_refusal(world, Caller.ci(), ""), HostGroupsRefusal.HOST_GROUPS_REFUSAL_FORBIDDEN)
    assert_equal(_get_refusal(world, Caller.ci(), "alpha", ""), HostGroupsRefusal.HOST_GROUPS_REFUSAL_FORBIDDEN)
    assert_equal(_list_refusal(world, Caller.anonymous(), ""), HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNAUTHORIZED)
    assert_equal(_get_refusal(world, Caller.anonymous(), "alpha", ""), HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNAUTHORIZED)
    for token in ["Bad", "a--b", "has space"]:
        assert_equal(_list_refusal(world, caller(), String(token)), HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    assert_equal(_get_refusal(world, caller(), "Alpha", ""), HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    assert_equal(_get_refusal(world, caller(), "", ""), HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    assert_equal(_get_refusal(world, caller(), "alpha", "-bad-"), HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    assert_equal(_get_refusal(world, caller(), "alpha", "UP"), HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    assert_equal(_get_refusal(world, caller(), "beta", ""), HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNKNOWN_HOST_GROUP)
    assert_true(world.state().same(before))


# Proves: `Get` answers the group as `List` does, with each package's minimum version as `Services.SetMinVersion` set it, its
# convergence in the group (in progress while the enrolled hosts have not been heard from), the count of hosts, and a page of the
# node ids of the hosts in the group, those moving into it among them, by node id, a host in another group and a denied host not.
# Catches: a minimum version of another group's package, or hosts of other groups in the page.
def test_get_answers_the_group_with_minimum_versions_convergence_and_its_hosts() raises:
    var world = World()
    for host in ["d3", "d1", "d2", "d9"]:
        world.enroll(String(host))
    _ = world.put("alpha", packages_of(SELF, "svc"))
    _ = world.put("beta", packages_of(SELF, "svc"))
    world.seed_desired("alpha", "svc", "2.0")
    world.seed_min_version("alpha", "svc", "1.5")
    world.seed_min_version("beta", "svc", "1.1")
    for host in ["d3", "d1", "d2"]:
        _ = world.move_to(String(host), "alpha")
    _ = world.move_to("d9", "beta")
    var got = _get(world, "alpha", 0, "")
    assert_equal(len(got.node_ids), 3)
    assert_equal(got.node_ids[0], "d1")
    assert_equal(got.node_ids[1], "d2")
    assert_equal(got.node_ids[2], "d3")
    assert_equal(got.next_page_token, "")
    ref state = got.host_group.value()
    assert_equal(state.generation, 1)
    assert_equal(state.hosts, 3)
    assert_equal(len(state.packages), 2)
    ref own = state.packages[0]
    assert_equal(own.package, SELF)
    assert_false(Bool(own.desired_version))
    assert_false(Bool(own.min_version))
    assert_equal(own.convergence.value().state.value, ConvergenceState.CONVERGENCE_STATE_IN_PROGRESS)
    assert_false(Bool(own.convergence.value().desired))
    assert_equal(own.convergence.value().coordinator_commit, "unknown")
    ref svc = state.packages[1]
    assert_equal(svc.package, "svc")
    assert_equal(svc.desired_version.value(), "2.0")
    assert_equal(svc.min_version.value(), "1.5")
    assert_equal(svc.convergence.value().state.value, ConvergenceState.CONVERGENCE_STATE_IN_PROGRESS)
    assert_equal(svc.convergence.value().desired.value(), "2.0")
    assert_equal(svc.convergence.value().coordinator_commit, "unknown")


# Proves: `Get` pages the hosts by node id: a page of 2 of 3 names the last as the token, the next page holds the third and no
# token, the token of the last host lists none.
def test_get_pages_the_hosts_by_node_id() raises:
    var world = World()
    _ = world.put("alpha", packages_of(SELF))
    for host in ["d1", "d2", "d3"]:
        world.enroll(String(host))
        _ = world.move_to(String(host), "alpha")
    var first = _get(world, "alpha", 2, "")
    assert_equal(len(first.node_ids), 2)
    assert_equal(first.node_ids[1], "d2")
    assert_equal(first.next_page_token, "d2")
    var second = _get(world, "alpha", 2, "d2")
    assert_equal(len(second.node_ids), 1)
    assert_equal(second.node_ids[0], "d3")
    assert_equal(second.next_page_token, "")
    var past = _get(world, "alpha", 2, "d3")
    assert_equal(len(past.node_ids), 0)
    assert_equal(past.next_page_token, "")
    assert_equal(past.host_group.value().hosts, 3)


# Proves: when the records of the enrolled hosts cannot be read, `List`, `Get`, `Put` and `Remove` are `store_failed` and change
# nothing, and the same calls answer once they can.
# Catches: a count of hosts read as 0 from a failed read, which would let a group be removed from under its hosts.
def test_unreadable_host_records_are_store_failed_for_each_call_that_reads_them() raises:
    var world = World()
    world.enroll("d1")
    _ = world.put("alpha", packages_of(SELF))
    _ = world.move_to("d1", "alpha")
    var before = world.state()
    world.enrolled.break_reads()
    assert_equal(_list_refusal(world, caller(), ""), HostGroupsRefusal.HOST_GROUPS_REFUSAL_STORE_FAILED)
    assert_equal(_get_refusal(world, caller(), "alpha", ""), HostGroupsRefusal.HOST_GROUPS_REFUSAL_STORE_FAILED)
    assert_equal(
        refusal_of_put(world, "alpha", packages_of(SELF, "svc"), Optional[UInt64](1)),
        HostGroupsRefusal.HOST_GROUPS_REFUSAL_STORE_FAILED,
    )
    var removed = NONE
    try:
        _ = host_groups_remove(world.rig.c, world.seams, world.enrolled, caller(), remove_of("alpha"))
    except refused:
        removed = refused.number
    assert_equal(removed, HostGroupsRefusal.HOST_GROUPS_REFUSAL_STORE_FAILED)
    world.enrolled.mend()
    assert_true(world.state().same(before))
    var got = _get(world, "alpha", 0, "")
    assert_equal(len(got.node_ids), 1)
    assert_equal(got.node_ids[0], "d1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
