# =============================================================================
# test_inventory_groups.mojo -- a record's host group, in a coordinator that holds host groups.
# =============================================================================
#
# Ports the group-aware branches of crates/hostkeeper-coordinator/src/inventory.rs (`group_in`, `held_in`, `record_group`): the
# record a request asks for names a host group, or a role that is one, checked against the groups the coordinator holds. The Rust
# tests reach them through the approval of the enrollment (step H10); these call the record calls over a coordinator that holds a
# group, and read what they answer and audit. Nothing of the Rust tests is left out by this file.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.enrollment import EnrollmentRefusal

from hostkeeper_coordinator_groups.inventory_calls import held_in
from hostkeeper_coordinator_groups.testing_host_groups import SELF, packages_of
from hostkeeper_coordinator_groups.testing_inventory import Inv, add_of, strs

comptime _E = EnrollmentRefusal
comptime DATA = "0c:c4:7a:00:00:02"


def _with_group(mut inv: Inv, name: String) raises:
    """The coordinator holds the host group `name`."""
    _ = inv.w.put(name, packages_of(SELF, "svc"))


# Proves: a coordinator that holds no group places by role and answers no group names; once it holds a group it names the groups
# it holds, in the order of their names.
# Catches: a coordinator that takes a record's role for a group before it holds any, and one that holds groups but answers none.
def test_held_in_names_the_groups_a_coordinator_holds() raises:
    var inv = Inv()
    assert_false(Bool(held_in(inv.w.rig.c)))
    _with_group(inv, "web")
    _with_group(inv, "db")
    var held = held_in(inv.w.rig.c)
    assert_true(Bool(held))
    assert_equal(len(held.value()), 2)
    assert_equal(held.value()[0], "db")
    assert_equal(held.value()[1], "web")


# Proves: a record that names a held group by `host_group` keeps it as both its group and its role, is listed with the group as its
# role, and is audited with `group <name>` where a role would be.
# Catches: a record whose group is lost on the way to the store (the host is then placed in no group), and an audit that names a
# role the operator never gave.
def test_a_record_names_a_group_the_coordinator_holds() raises:
    var inv = Inv()
    _with_group(inv, "web")
    var request = add_of("web-1", strs(DATA), "", "")
    request.host_group = "web"
    var added = inv.add(request)
    assert_equal(added.record.value().host_id, "web-1")
    assert_equal(added.record.value().host_group, "web")
    assert_equal(added.record.value().role, "web")
    var held = inv.w.rig.c.core.ops.state().inventory[0].copy()
    assert_equal(held.host_group, "web")
    assert_equal(held.role, "web")
    var log = inv.w.audit()
    var last = log[len(log) - 1].copy()
    assert_equal(last.action, "record_add")
    assert_true("group web" in last.reason.value())
    assert_equal(inv.list(0, "").records[0].host_group, "web")


# Proves: a record that names its group by `role` (as a record added before groups did) is the record of that group, and a role
# the same as the group it also names is accepted; a role that differs from the group is `invalid_role`.
# Catches: a request that names the same group twice refused, and one that names two groups taken for either.
def test_a_role_that_names_a_held_group_is_its_group() raises:
    var inv = Inv()
    _with_group(inv, "web")
    _with_group(inv, "db")
    var by_role = add_of("a-1", strs(DATA), "", "web")
    assert_equal(inv.add(by_role).record.value().host_group, "web")
    var both = add_of("a-2", strs("0c:c4:7a:00:00:03"), "", "db")
    both.host_group = "db"
    assert_equal(inv.add(both).record.value().host_group, "db")
    var differ = add_of("a-3", strs("0c:c4:7a:00:00:04"), "", "web")
    differ.host_group = "db"
    assert_equal(inv.add_refusal(differ), Int(_E.ENROLLMENT_REFUSAL_INVALID_ROLE))
    assert_equal(inv.add_refusal(add_of("a-3", strs("0c:c4:7a:00:00:04"), "", "Not A Name")), Int(_E.ENROLLMENT_REFUSAL_INVALID_ROLE))


# Proves: a record that names no group and no role is a record of no group; one that names a group the coordinator does not hold, or
# whose group is not a name, is `unknown_host_group`, and neither is kept.
# Catches: a record kept for a group that does not exist, which no host could ever be placed in.
def test_a_record_names_no_group_or_a_group_that_is_held() raises:
    var inv = Inv()
    _with_group(inv, "web")
    var none = add_of("n-1", strs(DATA), "", "")
    var added = inv.add(none)
    assert_equal(added.record.value().host_group, "")
    var unknown = add_of("n-2", strs("0c:c4:7a:00:00:03"), "", "")
    unknown.host_group = "cache"
    assert_equal(inv.add_refusal(unknown), Int(_E.ENROLLMENT_REFUSAL_UNKNOWN_HOST_GROUP))
    var bad = add_of("n-3", strs("0c:c4:7a:00:00:04"), "", "")
    bad.host_group = "Not A Name"
    assert_equal(inv.add_refusal(bad), Int(_E.ENROLLMENT_REFUSAL_UNKNOWN_HOST_GROUP))
    assert_equal(len(inv.list(0, "").records), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
