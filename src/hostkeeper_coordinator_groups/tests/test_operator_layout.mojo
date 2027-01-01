# =============================================================================
# test_operator_layout.mojo -- the calls of `Layout` of the operator API: rows, racks, placements, access and failures.
# =============================================================================
#
# Ports `the_calls_build_the_layout_and_each_write_is_audited` of crates/hostkeeper-coordinator/src/operator_layout_tests.rs.
# The coordinator is the groups' rig (a `Coordinator[Fake]` on the manual clock), not the Rust world with an enrollment: the
# layout calls do not read it. The refusals are in test_operator_layout_refusals.mojo, the network device tests in
# test_operator_layout_devices.mojo and the sled tests in test_operator_layout_sled.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.layout import LayoutSubjectKind

from hostkeeper_coordinator_groups.operator_layout import (
    layout_add_row,
    layout_place,
    layout_put_name,
    layout_put_rack,
    layout_remove_rack,
    layout_remove_row,
    layout_unplace,
)
from hostkeeper_coordinator_groups.testing import GroupsRig, caller, entries
from hostkeeper_coordinator_groups.testing_calls import (
    add_row,
    audit_actions,
    entry_subject,
    get,
    host_subject,
    name_of,
    place_at,
    rack_of,
    remove_rack,
    remove_row,
    unplace,
)


# Proves: the calls build a layout and read it back in order: the cluster is named, rows are added as 0 and 1, racks are added to
# a row with the next number and 42 U unless a height is named, a rack is resized, a server is placed, moved and unplaced, and
# each write answers its item and an audit entry named for it, with the reason "layout edit" or the operator's own.
# Catches: a write that is not audited, or an audit entry about the wrong id.
def test_the_calls_build_the_layout_and_each_write_is_audited() raises:
    var rig = GroupsRig()
    assert_equal(len(get(rig).rows), 0)
    assert_equal(get(rig).name.byte_length(), 0)

    var named = layout_put_name(rig.c, caller(), name_of(String("Lab 1"), String("first")))
    assert_equal(named.name, "Lab 1")
    assert_equal(named.entry.value().reason.value(), "first")

    var one = layout_add_row(rig.c, caller(), add_row()).row.value().copy()
    var two = layout_add_row(rig.c, caller(), add_row()).row.value().copy()
    assert_equal(one.id, "row-1")
    assert_equal(one.number, 0)
    assert_equal(two.number, 1)

    var default = layout_put_rack(rig.c, caller(), rack_of(String("row-1"), 0)).rack.value().copy()
    assert_equal(default.id, "rack-1")
    assert_equal(default.number, 0)
    assert_equal(default.height_u, 42)
    var second = layout_put_rack(rig.c, caller(), rack_of(String("row-1"), 24))
    assert_equal(second.rack.value().number, 1)
    var resize = rack_of(String(), 20)
    resize.id = String("rack-2")
    var resized = layout_put_rack(rig.c, caller(), resize)
    assert_equal(resized.rack.value().height_u, 20)

    var placed = layout_place(rig.c, caller(), place_at(host_subject("n1"), String("rack-1"), 41, 2))
    var p = placed.placement.value().copy()
    assert_equal(p.u, 41)
    assert_equal(p.height_u, 2)
    assert_equal(p.rack, "rack-1")
    var inventory = layout_place(rig.c, caller(), place_at(entry_subject("db-1"), String("rack-1"), 10, 1))
    var kept = inventory.placement.value().subject.value().copy()
    assert_equal(kept.id, "db-1")
    assert_equal(kept.kind.value, LayoutSubjectKind.LAYOUT_SUBJECT_KIND_INVENTORY)
    var moved = layout_place(rig.c, caller(), place_at(host_subject("n1"), String("rack-2"), 1, 1))
    assert_equal(moved.placement.value().rack, "rack-2")
    var read = get(rig)
    assert_equal(read.name, "Lab 1")
    assert_equal(len(read.rows), 2)
    assert_equal(len(read.racks), 2)
    assert_equal(len(read.placements), 2)
    _ = layout_unplace(rig.c, caller(), unplace(String("n1")))
    _ = layout_remove_rack(rig.c, caller(), remove_rack(String("rack-2")))
    var removed = layout_remove_row(rig.c, caller(), remove_row(String("row-2")))
    assert_equal(removed.entry.value().reason.value(), "layout edit")
    var want = List[String]()
    want.append(String("layout_name_put Lab 1"))
    want.append(String("layout_row_add row"))
    want.append(String("layout_row_add row"))
    want.append(String("layout_rack_put rack"))
    want.append(String("layout_rack_put rack"))
    want.append(String("layout_rack_put rack-2"))
    want.append(String("layout_place host:n1"))
    want.append(String("layout_place inventory:db-1"))
    want.append(String("layout_place host:n1"))
    want.append(String("layout_unplace host:n1"))
    want.append(String("layout_rack_remove rack-2"))
    want.append(String("layout_row_remove row-2"))
    var got = audit_actions(rig)
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])
    assert_equal(len(entries(rig, String("layout_place"))), 3)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
