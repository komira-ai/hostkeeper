# =============================================================================
# test_host_group_remove.mojo -- `HostGroups.Remove`: the group, its desired versions and its marks go, with the audit entry; a
# group a host is in or moving into, or an inventory record names, stays; each refusal changes nothing.
# =============================================================================
#
# Ports the three tests of crates/hostkeeper-coordinator/src/host_group_remove_tests.rs. Differences: a retired host is the fake
# enrollment's denied host; the commit that fails is the fake's refused commit.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import HostGroupsRefusal, RemoveHostGroupRequest
from proto_codec import encode_json

from hostkeeper_coordinator_fleet.caller import Caller, entry_proto

from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.groups_marks import GroupMarks
from hostkeeper_coordinator_store.host_groups import GroupName

from hostkeeper_coordinator_groups.operator_host_groups import host_groups_get, host_groups_remove
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import (
    NONE,
    REASON,
    SELF,
    World,
    get_of,
    operator_entry,
    packages_of,
    remove_of,
)

comptime _R = HostGroupsRefusal


def _remove(mut world: World, who: Caller, group: String, reason: String) -> Int:
    """The number of the refusal of a `Remove` of `group` with `reason`, or `NONE` when it was made."""
    var request = remove_of(group)
    request.reason = reason.copy()
    try:
        _ = host_groups_remove(world.rig.c, world.seams, world.enrolled, who, request)
    except refused:
        return refused.number
    return NONE


# Proves: `Remove` of a group drops it with its desired versions and its marks (those of every package, minimum versions
# included), leaves another group's, and answers the audit entry `host_group_remove` about the group with the operator's reason;
# `Get` of it is then `unknown_host_group`.
# Catches: marks of a removed group that come back when a group of its name is made again.
def test_a_remove_drops_the_group_its_desired_versions_and_its_marks() raises:
    var world = World()
    _ = world.put("alpha", packages_of(SELF, "svc"))
    _ = world.put("beta", packages_of(SELF, "svc"))
    for group in ["alpha", "beta"]:
        world.seed_desired(String(group), "svc", "1.0")
        world.seed_min_version(String(group), "svc", "0.5")
        world.seed_last_good(String(group), "svc", "1.0", 0)
    var audited = UInt64(len(world.audit()))
    var removed = host_groups_remove(world.rig.c, world.seams, world.enrolled, caller(), remove_of("alpha"))
    var wanted = operator_entry(audited + 1, "host_group_remove", Optional[String]("alpha"), Optional[String](), String(REASON))
    assert_equal(encode_json(removed.entry.value()), encode_json(entry_proto(wanted)))
    var all = world.audit()
    assert_true(all[len(all) - 1] == wanted)
    var alpha = GroupName.parse("alpha")
    var beta = GroupName.parse("beta")
    assert_false(world.rig.c.core.desired.held_copy().host_groups.groups.contains("alpha"))
    assert_true(world.rig.c.core.desired.held_copy().host_groups.groups.contains("beta"))
    var ops = world.ops()
    assert_false(ops.host_groups.groups.contains("alpha"))
    assert_equal(ops.group_marks(beta, "svc").last_good.value().as_str(), "1.0")
    assert_equal(_remove(world, caller(), "alpha", String(REASON)), _R.HOST_GROUPS_REFUSAL_UNKNOWN_HOST_GROUP)
    _ = world.put("alpha", packages_of(SELF, "svc"))
    assert_true(world.ops().group_marks(alpha, "svc") == GroupMarks())


# Proves: a group a host is in, a host moving into it and an inventory record that names it is not removed (`not_empty`), a host
# that moved on or was retired no longer holds it, and once nothing names it the same call removes it.
# Catches: a group removed from under a host, which would then be placed by nothing.
def test_a_group_a_host_or_a_record_names_is_not_empty() raises:
    var world = World()
    for host in ["d1", "d2"]:
        world.enroll(String(host))
    _ = world.put("alpha", packages_of(SELF))
    _ = world.put("beta", packages_of(SELF))
    _ = world.move_to("d1", "alpha")
    _ = world.move_to("d2", "alpha")
    _ = world.move_to("d2", "beta")
    var before = world.state()
    assert_equal(_remove(world, caller(), "alpha", String(REASON)), _R.HOST_GROUPS_REFUSAL_NOT_EMPTY)
    assert_equal(_remove(world, caller(), "beta", String(REASON)), _R.HOST_GROUPS_REFUSAL_NOT_EMPTY)
    assert_true(world.state().same(before))
    _ = world.move_to("d1", "beta")
    world.seed_record("d3", "storage", "alpha")
    var named = world.state()
    assert_equal(_remove(world, caller(), "alpha", String(REASON)), _R.HOST_GROUPS_REFUSAL_NOT_EMPTY)
    assert_true(world.state().same(named))
    world.clear_records()
    # A record added before groups names its group as its role.
    world.seed_record("d4", "alpha", "")
    assert_equal(_remove(world, caller(), "alpha", String(REASON)), _R.HOST_GROUPS_REFUSAL_NOT_EMPTY)
    world.clear_records()
    assert_equal(_remove(world, caller(), "alpha", String(REASON)), NONE)
    world.enrolled.deny("d1")
    world.enrolled.deny("d2")
    assert_equal(_remove(world, caller(), "beta", String(REASON)), NONE)


# Proves: every refusal of `Remove` is its token and changes nothing: CI's token `forbidden` and none `unauthorized`; a name that
# breaks the grammar and a reason that is empty, over 256 bytes or holds a control character `invalid_request`; a group not held
# `unknown_host_group`; a store that fails `store_failed`, and one whose audit line cannot be kept `audit_unavailable`.
# Catches: a refusal that removes the group all the same.
def test_every_refusal_of_a_remove_changes_nothing() raises:
    var world = World()
    _ = world.put("alpha", packages_of(SELF))
    var before = world.state()
    assert_equal(_remove(world, Caller.ci(), "alpha", String(REASON)), _R.HOST_GROUPS_REFUSAL_FORBIDDEN)
    assert_equal(_remove(world, Caller.anonymous(), "alpha", String(REASON)), _R.HOST_GROUPS_REFUSAL_UNAUTHORIZED)
    for group in ["", "Alpha", "a--b"]:
        assert_equal(_remove(world, caller(), String(group), String(REASON)), _R.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    var long = String()
    for _ in range(257):
        long += "x"
    for reason in ["", long, "a\x07b"]:
        assert_equal(_remove(world, caller(), "alpha", String(reason)), _R.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    assert_equal(_remove(world, caller(), "beta", String(REASON)), _R.HOST_GROUPS_REFUSAL_UNKNOWN_HOST_GROUP)
    world.rig.fake.refuse(store_failure())
    assert_equal(_remove(world, caller(), "alpha", String(REASON)), _R.HOST_GROUPS_REFUSAL_STORE_FAILED)
    world.rig.fake.heal()
    world.rig.fake.refuse(audit_failure())
    assert_equal(_remove(world, caller(), "alpha", String(REASON)), _R.HOST_GROUPS_REFUSAL_AUDIT_UNAVAILABLE)
    world.rig.fake.heal()
    assert_true(world.state().same(before))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
