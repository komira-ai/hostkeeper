# =============================================================================
# test_layout_placements.mojo -- placing a subject on a one-slot sled of its own at a U of a rack.
# =============================================================================
#
# Ports `a_placement_is_within_u_one_to_the_height_of_its_rack`, `placements_of_a_rack_never_share_a_u` and
# `a_subject_is_placed_once_and_a_host_and_an_entry_of_one_id_are_two` of crates/hostkeeper-coordinator/src/layout_tests.rs,
# with the changes `with_placement` and `without_placement` (the rules they are judged by are the store's, which its own tests
# hold over records: tests/test_types_layout.mojo). Nothing of them is left out.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout_types import Kind, Subject

from hostkeeper_coordinator_groups.operator_layout import placement_of
from hostkeeper_coordinator_groups.sled_edit import placement, placements, with_placement, without_placement
from hostkeeper_coordinator_groups.testing_layout import host, kind_of, placed, refused_placement, small


# Proves: a placement occupies U `u` to `u + height_u - 1` of its rack: the bottom U and the top U are in, U 0 and the U above
# the rack are out, a height of 0 or one that reaches past the top is out; and a placement in a rack the layout lacks is
# `UNKNOWN_RACK`.
# Catches: an off-by-one at either end of a rack, which lets a host hang off its elevation.
def test_a_placement_is_within_u_one_to_the_height_of_its_rack() raises:
    var held = small()
    var rack = String("rack-1")
    assert_equal(kind_of(refused_placement(held, placement_of(host("n1"), rack, 1, 1))), -1)
    assert_equal(kind_of(refused_placement(held, placement_of(host("n1"), rack, 10, 1))), -1)
    assert_equal(kind_of(refused_placement(held, placement_of(host("n1"), rack, 1, 10))), -1)
    assert_equal(kind_of(refused_placement(held, placement_of(host("n1"), rack, 0, 1))), Int(LayoutError.INVALID))
    assert_equal(kind_of(refused_placement(held, placement_of(host("n1"), rack, 1, 0))), Int(LayoutError.INVALID))
    var past = List[List[UInt32]]()
    past.append([UInt32(11), UInt32(1)])
    past.append([UInt32(9), UInt32(3)])
    past.append([UInt32(10), UInt32(2)])
    for i in range(len(past)):
        var why = refused_placement(held, placement_of(host("n1"), rack, past[i][0], past[i][1]))
        assert_equal(kind_of(why), Int(LayoutError.OUT_OF_RACK))
        assert_equal(why.value().height, 10)
    var missing = refused_placement(held, placement_of(host("n1"), String("rack-9"), 1, 1))
    assert_equal(kind_of(missing), Int(LayoutError.UNKNOWN_RACK))


# Proves: two placements of a rack may not share a U: neighbours that touch are accepted, one U of overlap is `OVERLAP` naming
# the rack and both sleds; a subject moved over its own old U is accepted, since it leaves them.
# Catches: two servers drawn in one slot.
def test_placements_of_a_rack_never_share_a_u() raises:
    var rack = String("rack-1")
    var held = placed(small(), host("a"), rack, 3, 2)
    var touching = placed(held, host("b"), rack, 1, 2)
    assert_equal(len(placements(touching)), 2)
    var refused = refused_placement(held, placement_of(host("b"), rack, 2, 2))
    assert_equal(kind_of(refused), Int(LayoutError.OVERLAP))
    assert_equal(refused.value().rack, "rack-1")
    assert_equal(refused.value().first, "sled-2")
    assert_equal(refused.value().second, "sled-1")
    assert_equal(String(refused.value()), "sled-2 and sled-1 share a U of rack-1")
    var moved = with_placement(held, placement_of(host("a"), rack, 3, 3))
    assert_equal(moved.kept.sled.height_u, 3)
    var far = placed(touching, host("c"), rack, 8, 1)
    assert_equal(kind_of(refused_placement(far, placement_of(host("c"), rack, 1, 1))), Int(LayoutError.OVERLAP))


# Proves: a subject has one placement: placing it again moves it, and unplacing it removes it, leaving `UNKNOWN_PLACEMENT` for
# a second time; a host and an inventory entry of the same id are two subjects; a subject's id is 1 to 128 visible ASCII bytes.
# Catches: a host drawn twice, after a move that added instead of moving.
def test_a_subject_is_placed_once_and_a_host_and_an_entry_of_one_id_are_two() raises:
    var rack = String("rack-1")
    var held = placed(small(), host("n1"), rack, 2, 1)
    held = placed(held, host("n1"), rack, 9, 1)
    assert_equal(len(placements(held)), 1)
    assert_equal(placement(held, host("n1")).value().sled.u, 9)
    var entry = Subject(Kind.INVENTORY, "n1")
    held = placed(held, entry, rack, 2, 1)
    assert_equal(len(placements(held)), 2)
    assert_equal(entry.key(), "inventory:n1")
    held = without_placement(held, host("n1"))
    assert_false(Bool(placement(held, host("n1"))))
    var again = Optional[LayoutError]()
    try:
        _ = without_placement(held, host("n1"))
    except e:
        again = Optional[LayoutError](e^)
    assert_equal(kind_of(again), Int(LayoutError.UNKNOWN_PLACEMENT))
    assert_equal(again.value().name, "host:n1")
    var bad = List[String]()
    bad.append(String(""))
    bad.append(String("has space"))
    bad.append(String("tab\t"))
    bad.append(String("\u00e9"))
    bad.append(String("x") * 129)
    for i in range(len(bad)):
        assert_equal(kind_of(refused_placement(held, placement_of(host(bad[i]), rack, 5, 1))), Int(LayoutError.INVALID))
    assert_equal(kind_of(refused_placement(held, placement_of(host(String("x") * 128), rack, 5, 1))), -1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
