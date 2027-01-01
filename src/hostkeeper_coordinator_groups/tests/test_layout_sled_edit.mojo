# =============================================================================
# test_layout_sled_edit.mojo -- the changes of the layout's sleds and of what stands on their slots.
# =============================================================================
#
# Ports `a_sled_takes_the_next_id_and_a_move_replaces_its_place`, `a_sled_keeps_to_its_height_label_and_rack`,
# `a_sled_shares_no_u_with_another_sled`, `a_subject_takes_a_slot_and_a_slot_holds_one_subject`,
# `a_sled_declares_its_slots_and_cannot_shrink_under_a_subject` and `a_place_moved_to_another_subject_keeps_its_sled_and_slot`
# of crates/hostkeeper-coordinator/src/layout/sled_tests.rs, over `with_sled`, `with_sled_placement`, `with_placement` and
# `with_place_moved`. The addresses, the placements by rack and U and the removals are in test_layout_sled_place.mojo.
#
# The rest of sled_tests.rs is ported in the coordinator store's tests, which read and write the records with `Layout.of_records`
# and `to_json` (the Rust reads and writes them with `parse_file` and `encode_file`): the record half of
# `a_sled_declares_its_slots_and_cannot_shrink_under_a_subject` (a sled record with no `slots`) and
# `the_file_and_the_records_hold_the_sleds` as test_the_records_hold_the_sleds, and
# `the_layout_holds_at_most_4096_sleds_and_4096_placements` as test_the_layout_holds_at_most_4096_sleds (both in
# test_types_layout_sled.mojo) with test_the_layout_holds_at_most_sixty_four_rows_512_racks_and_4096_placements (in
# test_types_layout.mojo), and `placements_from_before_sleds_become_one_slot_sleds` as
# test_placements_from_before_sleds_become_one_slot_sleds (in test_types_layout.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout_sled import MAX_SLED_HEIGHT_U, MAX_SLOTS, Sled
from hostkeeper_coordinator_store.layout_types import Kind, Subject

from hostkeeper_coordinator_groups.operator_layout import placement_of
from hostkeeper_coordinator_groups.sled_edit import (
    placement,
    sled_item,
    with_place_moved,
    with_placement,
    with_sled,
    with_sled_placement,
)
from hostkeeper_coordinator_groups.testing_layout import (
    kind_of,
    on,
    racks,
    refused_placement,
    refused_sled,
    refused_slot,
    sledded,
    subject,
)


# Proves: a sled is added under the next `sled-<n>` id, keeps its fields, and moving it to another rack or another U keeps its id
# and replaces the rest.
# Catches: a second sled that takes the first's id, or a move that leaves the sled where it was.
def test_a_sled_takes_the_next_id_and_a_move_replaces_its_place() raises:
    var one = with_sled(racks(), String(), String("rack-1"), 5, 3, 8, String("Studios"))
    assert_true(
        one.kept == Sled(String("sled-1"), String("rack-1"), 5, 3, String("Studios"), 8, False)
    )
    var two = with_sled(one.layout, String(), String("rack-1"), 9, 2, 8, String())
    assert_equal(two.kept.id, "sled-2")
    var moved = with_sled(two.layout, String("sled-1"), String("rack-2"), 4, 3, 8, String("Studios"))
    assert_equal(moved.kept.id, "sled-1")
    assert_equal(moved.kept.rack, "rack-2")
    assert_equal(moved.kept.u, 4)
    var listed = moved.layout.sled_list()
    assert_equal(len(listed), 2)
    assert_equal(listed[0].id, "sled-2")
    assert_equal(listed[1].id, "sled-1")
    var unknown = refused_sled(moved.layout, String("sled-9"), String("rack-1"), 1, 1, 8, String())
    assert_equal(kind_of(unknown), Int(LayoutError.UNKNOWN_SLED))
    assert_equal(unknown.value().name, "sled-9")


# Proves: a sled is refused with a height of 0 or past 60, a U of 0, a label that breaks the name rule, an unknown rack, and a
# range that is not within its rack.
# Catches: a sled of no height, or one that sticks out of the top of the rack.
def test_a_sled_keeps_to_its_height_label_and_rack() raises:
    var base = racks()
    var us = List[UInt32]()
    var heights = List[UInt32]()
    var labels = List[String]()
    us.append(1)
    heights.append(0)
    labels.append(String(""))
    us.append(1)
    heights.append(MAX_SLED_HEIGHT_U + 1)
    labels.append(String(""))
    us.append(0)
    heights.append(3)
    labels.append(String(""))
    us.append(1)
    heights.append(3)
    labels.append(String("bad/label"))
    us.append(1)
    heights.append(3)
    labels.append(String(" padded "))
    for i in range(len(us)):
        var why = refused_sled(base, String(), String("rack-1"), us[i], heights[i], 8, labels[i])
        assert_equal(kind_of(why), Int(LayoutError.INVALID))
    assert_equal(
        kind_of(refused_sled(base, String(), String("rack-9"), 1, 3, 8, String())), Int(LayoutError.UNKNOWN_RACK)
    )
    # rack-2 is 10 U: U 8 to 10 fits, U 9 to 11 does not.
    assert_equal(kind_of(refused_sled(base, String(), String("rack-2"), 8, 3, 8, String())), -1)
    var out = refused_sled(base, String(), String("rack-2"), 9, 3, 8, String())
    assert_equal(kind_of(out), Int(LayoutError.OUT_OF_RACK))
    assert_equal(out.value().height, 10)
    assert_equal(kind_of(refused_sled(base, String(), String("rack-1"), 1, 24, 8, String("x"))), -1)


# Proves: sleds are the only things that hold U: a sled overlapping another is refused as `OVERLAP` naming both, touching ranges
# are fine, a placement by rack and U over a sled is refused (it would make a second sled there), and the same U of another rack
# is free.
# Catches: two sleds drawn over one another.
def test_a_sled_shares_no_u_with_another_sled() raises:
    var layout = sledded()
    var rack = String("rack-1")
    # The sled holds U 5 to 7.
    var us = List[UInt32]()
    var heights = List[UInt32]()
    us.append(4)
    heights.append(2)
    us.append(7)
    heights.append(1)
    us.append(5)
    heights.append(3)
    us.append(6)
    heights.append(1)
    us.append(1)
    heights.append(5)
    us.append(7)
    heights.append(4)
    for i in range(len(us)):
        var why = refused_placement(layout, placement_of(subject("srv"), rack, us[i], heights[i]))
        assert_equal(kind_of(why), Int(LayoutError.OVERLAP))
        assert_true(why.value().first == "sled-1" or why.value().second == "sled-1")
    var beside_us = List[UInt32]()
    var beside_heights = List[UInt32]()
    beside_us.append(4)
    beside_heights.append(1)
    beside_us.append(8)
    beside_heights.append(2)
    beside_us.append(1)
    beside_heights.append(4)
    for i in range(len(beside_us)):
        _ = with_placement(layout, placement_of(subject("srv"), rack, beside_us[i], beside_heights[i]))
    assert_equal(kind_of(refused_sled(layout, String(), rack, 7, 2, 8, String())), Int(LayoutError.OVERLAP))
    _ = with_sled(layout, String(), rack, 8, 2, 8, String())
    _ = with_sled(layout, String(), String("rack-2"), 5, 3, 8, String())


# Proves: a subject goes on slot 0 to 7 of a sled that declares 8 (8 is refused), two subjects never share a slot (`SLOT_TAKEN`
# naming both), a placement that names no slot takes the lowest free one (a freed slot is taken again; a full sled is
# `CAPACITY`), putting a subject again moves it, and a sled the layout lacks is `UNKNOWN_SLED`.
# Catches: a slot past the end, or two servers drawn in one bay.
def test_a_subject_takes_a_slot_and_a_slot_holds_one_subject() raises:
    var layout = sledded()
    var past = refused_slot(layout, subject("a"), String("sled-1"), Optional[UInt32](MAX_SLOTS))
    assert_equal(kind_of(past), Int(LayoutError.INVALID))
    assert_true("a slot of sled-1 is 0 to 7" in past.value().name)
    var no_sled = refused_slot(layout, subject("a"), String("sled-7"), Optional[UInt32](0))
    assert_equal(kind_of(no_sled), Int(LayoutError.UNKNOWN_SLED))
    assert_equal(no_sled.value().name, "sled-7")
    assert_equal(
        kind_of(refused_slot(layout, subject("a"), String("sled-7"), Optional[UInt32]())), Int(LayoutError.UNKNOWN_SLED)
    )
    var one = on(layout, "a", "sled-1", 0)
    var taken = refused_slot(one, subject("b"), String("sled-1"), Optional[UInt32](0))
    assert_equal(kind_of(taken), Int(LayoutError.SLOT_TAKEN))
    assert_equal(taken.value().sled, "sled-1")
    assert_equal(taken.value().slot, 0)
    assert_equal(taken.value().first, "inventory:a")
    assert_equal(taken.value().second, "inventory:b")
    # The same subject on another slot is a move, not a collision.
    var moved = on(one, "a", "sled-1", 3)
    assert_equal(sled_item(moved, subject("a")).value().slot, 3)
    # No slot named: the lowest free one, 1 here, then 0 again once a is on 5 and b took 1.
    var two = with_sled_placement(one, subject("b"), String("sled-1"), Optional[UInt32]())
    assert_equal(two.kept.item.slot, 1)
    var three = with_sled_placement(on(two.layout, "a", "sled-1", 5), subject("c"), String("sled-1"), Optional[UInt32]())
    assert_equal(three.kept.item.slot, 0)
    var held = three.layout.sled_item_list()
    assert_equal(len(held), 3)
    assert_equal(held[0].slot, 0)
    assert_equal(held[0].subject.key(), "inventory:c")
    assert_equal(held[1].slot, 1)
    assert_equal(held[1].subject.key(), "inventory:b")
    assert_equal(held[2].slot, 5)
    assert_equal(held[2].subject.key(), "inventory:a")
    var full = sledded()
    for n in range(Int(MAX_SLOTS)):
        full = with_sled_placement(
            full, subject(String("s") + String(n)), String("sled-1"), Optional[UInt32]()
        ).layout.copy()
    var over = refused_slot(full, subject("more"), String("sled-1"), Optional[UInt32]())
    assert_equal(kind_of(over), Int(LayoutError.CAPACITY))
    assert_equal(over.value().name, "8 slots on sled-1")


# Proves: a sled declares 1 to 8 slots (0 and 9 are refused), a sled made smaller than the slot of a subject on it is
# `SLED_IN_USE` naming the subject, one made bigger keeps the subject in its slot, one made smaller than that is fine while the
# slots above it are empty, and a full sled of 2 slots refuses a third.
# Catches: a sled that holds more than it declares, or a shrink that strands a server in a bay that no longer exists.
def test_a_sled_declares_its_slots_and_cannot_shrink_under_a_subject() raises:
    var base = racks()
    var rack = String("rack-1")
    var counts = List[UInt32]()
    counts.append(0)
    counts.append(9)
    for i in range(len(counts)):
        var why = refused_sled(base, String(), rack, 5, 3, counts[i], String())
        assert_equal(kind_of(why), Int(LayoutError.INVALID))
        assert_true("slots are 1 to 8" in why.value().name)
    var two = with_sled(base, String(), rack, 5, 2, 2, String()).layout.copy()
    var on_one = on(two, "a", "sled-1", 1)
    var shrunk = refused_sled(on_one, String("sled-1"), rack, 5, 2, 1, String())
    assert_equal(kind_of(shrunk), Int(LayoutError.SLED_IN_USE))
    assert_equal(shrunk.value().sled, "sled-1")
    assert_equal(len(shrunk.value().items), 1)
    assert_equal(shrunk.value().items[0], "inventory:a")
    var grown = with_sled(on_one, String("sled-1"), rack, 5, 2, 3, String())
    assert_equal(grown.kept.slots, 3)
    assert_equal(sled_item(grown.layout, subject("a")).value().slot, 1)
    var one = with_sled(two, String("sled-1"), rack, 5, 2, 1, String())
    assert_equal(one.layout.sleds.get(String("sled-1")).value().slots, 1)
    var full = on(on(two, "a", "sled-1", 0), "b", "sled-1", 1)
    var third = refused_slot(full, subject("c"), String("sled-1"), Optional[UInt32]())
    assert_equal(kind_of(third), Int(LayoutError.CAPACITY))
    assert_equal(third.value().name, "2 slots on sled-1")


# Proves: `with_place_moved` gives the place of a host (`host:<id>`) on a sled to its record (`inventory:<id>`), on the same
# sled and slot, the host's place gone; it moves nothing (none) when the host stands nowhere, or when the record stands somewhere
# already.
# Catches: a move that drops the subject, puts it on another slot, keeps both places, or overwrites a place the record already
# holds.
def test_a_place_moved_to_another_subject_keeps_its_sled_and_slot() raises:
    var host = Subject(Kind.HOST, "mac-1")
    var record = subject("mac-1")
    var placed = with_sled_placement(sledded(), host, String("sled-1"), Optional[UInt32](2)).layout.copy()

    var moved = with_place_moved(placed, host, record)
    assert_true(Bool(moved))
    var there = placement(moved.value(), record)
    assert_equal(there.value().sled.id, "sled-1")
    assert_equal(there.value().item.slot, 2)
    assert_false(Bool(placement(moved.value(), host)))

    assert_false(Bool(with_place_moved(sledded(), host, record)))
    var both = on(placed, "mac-1", "sled-1", 4)
    assert_false(Bool(with_place_moved(both, host, record)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
