# =============================================================================
# test_host_group_put_maintenance.mojo -- a group's maintenance table at `HostGroups.Put` and `Get`
# (hostkeeper_coordinator_groups.operator_host_groups, host_group_proto).
# =============================================================================
#
# Checks each of the six tests of crates/hostkeeper-coordinator/src/host_group_put_maintenance_tests.rs against the groups' tests:
# a_maintenance_table_is_read_back_as_it_was_put and a_maintenance_table_left_out_is_answered_with_every_key_at_its_default are the groups'
# test_host_group_put_policy.mojo::test_a_policy_is_read_back_as_it_was_put (every key of the table set away from its default, read back
# by `Get`; a group put with no policy answered at every default) and test_host_group_proto.mojo::test_a_key_left_out_takes_its_default;
# they are not ported again. Ported here, as the groups' tests do not cover them (the groups' package is merged, so they live with the
# maintenance table's owner): every_key_of_the_maintenance_table_is_held_to_its_range, an_xcode_default_version_needs_an_xcode_the_group_keeps,
# a_change_of_the_maintenance_table_is_named_in_the_audit_reason and a_put_that_leaves_the_maintenance_table_out_resets_it (4 of 6).
# Differences: the Rust `List` read-back is the groups' `List` test's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import (
    LinuxScope,
    MaintenancePolicy,
    RolloutPolicy,
    HostGroupsRefusal,
)
from proto_codec import encode_json

from hostkeeper_coordinator_groups.operator_host_groups import host_groups_get, host_groups_remove
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import (
    NONE,
    REASON,
    SELF,
    World,
    empty_policy,
    get_of,
    operator_entry,
    packages_of,
    remove_of,
)


def _defaults() -> MaintenancePolicy:
    """The table with every key named at its default."""
    return MaintenancePolicy(
        0,
        Optional[String](String("latest")),
        False,
        LinuxScope(LinuxScope.LINUX_SCOPE_SECURITY),
        Optional[UInt32](1),
        Optional[UInt32](1),
        0,
        0,
    )


def _every_key() -> MaintenancePolicy:
    """A table with every key set away from its default."""
    return MaintenancePolicy(
        2,
        Optional[String](String("26.1")),
        True,
        LinuxScope(LinuxScope.LINUX_SCOPE_ALL),
        Optional[UInt32](3),
        Optional[UInt32](0),
        7200,
        900,
    )


def _policy_with(var maintenance: Optional[MaintenancePolicy]) -> RolloutPolicy:
    var out = empty_policy()
    out.maintenance = maintenance^
    return out^


def _got(mut world: World, group: String) raises -> MaintenancePolicy:
    """The table `Get` answers for `group`."""
    var got = host_groups_get(world.rig.c, world.seams, world.enrolled, caller(), get_of(group, 0, ""))
    return got.host_group.value().group.value().policy.value().maintenance.value().copy()


struct _Case(Copyable, Movable):
    var label: String
    var table: MaintenancePolicy
    var accepted: Bool

    def __init__(out self, label: String, var table: MaintenancePolicy, accepted: Bool):
        self.label = label.copy()
        self.table = table^
        self.accepted = accepted


def _case(label: String, accepted: Bool, keep: UInt32 = 0, batch: Optional[UInt32] = Optional[UInt32](1), serving: Optional[UInt32] = Optional[UInt32](1), return_secs: UInt64 = 0, scope: Int = 0, default: Optional[String] = Optional[String](String("latest")), drain: UInt64 = 0) -> _Case:
    return _Case(
        label,
        MaintenancePolicy(keep, default.copy(), False, LinuxScope(scope), batch.copy(), serving.copy(), drain, return_secs),
        accepted,
    )


def _cases() -> List[_Case]:
    var out = List[_Case]()
    out.append(_case("xcode_keep 4", True, keep=4))
    out.append(_case("xcode_keep 5", False, keep=5))
    out.append(_case("batch 1", True, batch=Optional[UInt32](1)))
    out.append(_case("batch 10000", True, batch=Optional[UInt32](10000)))
    out.append(_case("batch 0", False, batch=Optional[UInt32](0)))
    out.append(_case("batch 10001", False, batch=Optional[UInt32](10001)))
    out.append(_case("min_serving 0", True, serving=Optional[UInt32](0)))
    out.append(_case("min_serving 10000", True, serving=Optional[UInt32](10000)))
    out.append(_case("min_serving 10001", False, serving=Optional[UInt32](10001)))
    out.append(_case("return_secs 60", True, return_secs=60))
    out.append(_case("return_secs 86400", True, return_secs=86400))
    out.append(_case("return_secs 59", False, return_secs=59))
    out.append(_case("return_secs 86401", False, return_secs=86401))
    out.append(_case("drain deadline of u64 max", True, drain=UInt64.MAX))
    out.append(_case("linux_scope all", True, scope=LinuxScope.LINUX_SCOPE_ALL))
    out.append(_case("linux_scope 9", False, scope=9))
    out.append(_case("xcode_default of nothing", False, default=Optional[String](String())))
    out.append(_case("xcode_default 26.x", False, keep=1, default=Optional[String](String("26.x"))))
    out.append(_case("xcode_default of four numbers", False, keep=1, default=Optional[String](String("27.2.1.9999"))))
    out.append(_case("xcode_default of five digits", False, keep=1, default=Optional[String](String("12345"))))
    out.append(_case("xcode_default of three numbers", True, keep=1, default=Optional[String](String("26.1.1"))))
    return out^


# Proves: every key of the maintenance table is held to its range: `xcode_keep` 0 to 4, `batch` 1 to 10000, `min_serving` 0 to 10000,
# `return_secs` 0 or 60 to 86400, a `linux_scope` the proto defines, an `xcode_default` that is `latest` or a version of 1 to 3 numbers of 1
# to 4 digits; the last good value of each is taken, the first past it is `invalid_policy` and changes nothing, and `drain_deadline_secs`
# takes any number.
# Catches: a bound that is off by one in either direction, or a key that is not checked at all.
def test_every_key_of_the_maintenance_table_is_held_to_its_range() raises:
    var cases = _cases()
    var world = World()
    var before = world.state()
    for i in range(len(cases)):
        var made = NONE
        try:
            _ = world.put_with(
                "alpha", packages_of(SELF), Optional[RolloutPolicy](_policy_with(Optional[MaintenancePolicy](cases[i].table.copy())))
            )
        except refused:
            made = refused.number
        if cases[i].accepted:
            assert_equal(made, NONE, cases[i].label)
            _ = host_groups_remove(world.rig.c, world.seams, world.enrolled, caller(), remove_of("alpha"))
        else:
            assert_equal(made, HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_POLICY, cases[i].label)
    assert_true(world.state().desired == before.desired)


def _keep_and_default(keep: UInt32, default: String) -> RolloutPolicy:
    return _policy_with(
        Optional[MaintenancePolicy](
            MaintenancePolicy(keep, Optional[String](default.copy()), False, LinuxScope(0), Optional[UInt32](1), Optional[UInt32](1), 0, 0)
        )
    )


# Proves: an `xcode_default` that names a version is refused when `xcode_keep` is 0, since the group keeps no Xcode, and taken when
# `xcode_keep` is 1; `latest` is taken with `xcode_keep` 0.
# Catches: a version that no kept Xcode can be, taken without a word.
def test_an_xcode_default_version_needs_an_xcode_the_group_keeps() raises:
    var world = World()
    var before = world.state()
    var made = NONE
    try:
        _ = world.put_with("alpha", packages_of(SELF), Optional[RolloutPolicy](_keep_and_default(0, "26.1")))
    except refused:
        made = refused.number
    assert_equal(made, HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_POLICY)
    assert_true(world.state().desired == before.desired)

    _ = world.put_with("alpha", packages_of(SELF), Optional[RolloutPolicy](_keep_and_default(1, "26.1")))
    assert_equal(_got(world, "alpha").xcode_default.value(), "26.1")
    _ = world.put_with("beta", packages_of(SELF), Optional[RolloutPolicy](_keep_and_default(0, "latest")))
    assert_equal(_got(world, "beta").xcode_default.value(), "latest")


# Proves: the audit entry of a `Put` that changes only the maintenance table names `policy maintenance`, then the operator's reason, and a
# `Put` that changes nothing in it says `no change`.
# Catches: a change of the table that the audit trail does not name.
def test_a_change_of_the_maintenance_table_is_named_in_the_audit_reason() raises:
    var world = World()
    _ = world.put_with("alpha", packages_of(SELF), Optional[RolloutPolicy](_policy_with(Optional[MaintenancePolicy]())))
    _ = world.put_with(
        "alpha", packages_of(SELF), Optional[RolloutPolicy](_policy_with(Optional[MaintenancePolicy](_every_key()))), Optional[UInt64](1)
    )
    var audit = world.audit()
    assert_true(audit[len(audit) - 1] == operator_entry(2, "host_group_put", Optional[String]("alpha"), Optional[String](), "policy maintenance: " + String(REASON)))

    _ = world.put_with(
        "alpha", packages_of(SELF), Optional[RolloutPolicy](_policy_with(Optional[MaintenancePolicy](_every_key()))), Optional[UInt64](2)
    )
    audit = world.audit()
    assert_true(audit[len(audit) - 1] == operator_entry(3, "host_group_put", Optional[String]("alpha"), Optional[String](), "no change: " + String(REASON)))


# Proves: a `Put` that replaces a group and leaves the maintenance table out resets the table to its defaults, as a `Put` replaces the
# group whole.
# Catches: a table that outlives the policy that named it.
def test_a_put_that_leaves_the_maintenance_table_out_resets_it() raises:
    var world = World()
    _ = world.put_with(
        "alpha", packages_of(SELF), Optional[RolloutPolicy](_policy_with(Optional[MaintenancePolicy](_every_key())))
    )
    assert_equal(encode_json(_got(world, "alpha")), encode_json(_every_key()))
    _ = world.put("alpha", packages_of(SELF), Optional[UInt64](1))
    assert_equal(encode_json(_got(world, "alpha")), encode_json(_defaults()))
    var audit = world.audit()
    assert_true(audit[len(audit) - 1] == operator_entry(2, "host_group_put", Optional[String]("alpha"), Optional[String](), "policy maintenance: " + String(REASON)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
