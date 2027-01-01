# =============================================================================
# test_layout_sled_place.mojo -- the addresses of places, the placements by rack and U, and the removals of sleds and devices.
# =============================================================================
#
# Ports `the_address_counts_from_zero_and_sleds_from_the_bottom`, `a_placement_by_rack_and_u_makes_a_sled_that_goes_with_its_subject`,
# `moving_a_sled_moves_everything_on_it`, `a_sled_that_carries_servers_is_not_removed_and_blocks_its_rack` and
# `a_removed_device_frees_its_slot_and_a_rack_stays_above_its_sleds` of crates/hostkeeper-coordinator/src/layout/sled_tests.rs.
# The other tests of that file are in test_layout_sled_edit.mojo, or are the store's (see its header).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.layout_sled import Sled

from hostkeeper_coordinator_groups.device_edit import with_device, without_device
from hostkeeper_coordinator_groups.layout_edit import with_next_row, with_rack, without_rack
from hostkeeper_coordinator_groups.operator_layout import placement_of
from hostkeeper_coordinator_groups.sled_edit import (
    address,
    placement,
    placements,
    sled_address,
    sled_number,
    with_placement,
    with_sled,
    with_sled_placement,
    without_placement,
    without_sled,
)
from hostkeeper_coordinator_groups.testing_layout import (
    kind_of,
    on,
    plain_device,
    racks,
    refused_rack,
    refused_sled,
    sledded,
    subject,
)


# Proves: the address of a place is `C0-R<row>-R<rack>-S<sled>-S<slot>`, every number from 0: the row and rack are the layout's
# numbers (which count from 0), the sled is counted from the bottom of its rack (the lowest is 0, whatever order the sleds were
# added in, and it follows a move), the slot is the slot; a sled or place the layout lacks has none.
# Catches: addresses that count from 1, that count sleds from the top, or that keep a sled's old number after another sled is put
# below it.
def test_the_address_counts_from_zero_and_sleds_from_the_bottom() raises:
    var made = with_next_row(Layout())
    var layout = with_next_row(made.layout).layout.copy()
    layout = with_rack(layout, String(), made.kept.id, 24).layout.copy()
    layout = with_rack(layout, String(), made.kept.id, 24).layout.copy()
    # The first sled added is the highest: sled 0 only until a lower one comes.
    layout = with_sled(layout, String(), String("rack-2"), 10, 3, 8, String()).layout.copy()
    assert_equal(sled_address(layout, String("sled-1")).value(), "C0-R0-R1-S0")
    layout = with_sled(layout, String(), String("rack-2"), 2, 1, 8, String()).layout.copy()
    layout = with_sled(layout, String(), String("rack-2"), 5, 2, 8, String()).layout.copy()
    assert_equal(sled_number(layout, String("sled-2")).value(), 0)
    assert_equal(sled_number(layout, String("sled-3")).value(), 1)
    assert_equal(sled_number(layout, String("sled-1")).value(), 2)
    layout = on(layout, "a", "sled-3", 0)
    layout = on(layout, "b", "sled-3", 1)
    assert_equal(address(layout, String("sled-3"), 0).value(), "C0-R0-R1-S1-S0")
    assert_equal(address(layout, String("sled-3"), 1).value(), "C0-R0-R1-S1-S1")
    # The sled moves to the top of the rack: the numbers follow the place.
    layout = with_sled(layout, String("sled-3"), String("rack-2"), 20, 2, 8, String()).layout.copy()
    assert_equal(address(layout, String("sled-3"), 0).value(), "C0-R0-R1-S2-S0")
    assert_false(Bool(address(layout, String("sled-9"), 0)))
    assert_false(Bool(sled_number(layout, String("sled-9"))))
    # The first rack of the second row is R0 of row R1.
    layout = with_rack(layout, String(), String("row-2"), 10).layout.copy()
    layout = with_sled(layout, String(), String("rack-3"), 1, 1, 8, String()).layout.copy()
    assert_equal(sled_address(layout, String("sled-4")).value(), "C0-R1-R0-S0")


# Proves: a placement by rack and U makes an implicit sled of that U and height (the next id) with the subject on slot 0; placing
# the subject again moves it and the empty implicit sled it leaves goes; a sled made by hand stays when its subject leaves it;
# `with_sled` of an implicit sled keeps it implicit (it still goes with its last subject); unplacing takes the subject off either;
# and a subject that is not placed is `UNKNOWN_PLACEMENT`.
# Catches: a server drawn twice, an implicit sled left behind as a ghost tray, or a sled the operator made that disappears with
# its server.
def test_a_placement_by_rack_and_u_makes_a_sled_that_goes_with_its_subject() raises:
    var rack = String("rack-1")
    var racked = with_placement(racks(), placement_of(subject("a"), rack, 12, 2))
    assert_equal(racked.kept.item.sled, "sled-1")
    assert_equal(racked.kept.item.slot, 0)
    assert_true(racked.kept.sled == Sled(String("sled-1"), rack, 12, 2, String(), 1, True))
    var moved = with_placement(racked.layout, placement_of(subject("a"), rack, 20, 1))
    var listed = moved.layout.sled_list()
    assert_equal(len(listed), 1)
    assert_equal(listed[0].id, "sled-1")
    assert_equal(listed[0].u, 20)
    assert_equal(moved.kept.sled.id, "sled-1")
    var by_hand = with_sled_placement(sledded(), subject("a"), String("sled-1"), Optional[UInt32](0)).layout.copy()
    var to_rack = with_placement(by_hand, placement_of(subject("a"), rack, 12, 1)).layout.copy()
    var after = to_rack.sled_list()
    assert_equal(len(after), 2)
    assert_equal(after[0].id, "sled-1")
    assert_false(after[0].implicit)
    assert_equal(after[1].id, "sled-2")
    assert_true(after[1].implicit)
    var back = with_sled_placement(to_rack, subject("a"), String("sled-1"), Optional[UInt32]()).layout.copy()
    assert_equal(len(back.sled_list()), 1)
    var resized = with_sled(racked.layout, String("sled-1"), rack, 12, 3, 8, String("Pair"))
    assert_true(resized.kept.implicit)
    var shared = with_sled_placement(resized.layout, subject("b"), String("sled-1"), Optional[UInt32]()).layout.copy()
    var one_left = without_placement(shared, subject("a"))
    assert_equal(len(one_left.sled_list()), 1)
    var gone = without_placement(racked.layout, subject("a"))
    assert_equal(len(gone.sled_list()), 0)
    assert_equal(len(placements(gone)), 0)
    var again = Optional[LayoutError]()
    try:
        _ = without_placement(gone, subject("a"))
    except e:
        again = Optional[LayoutError](e^)
    assert_equal(kind_of(again), Int(LayoutError.UNKNOWN_PLACEMENT))
    assert_equal(again.value().name, "inventory:a")


# Proves: what stands on a sled names the sled, so moving the sled to other U or another rack keeps every subject on it in its
# slot; and a move onto occupied U is refused.
# Catches: a move that strands the servers, or leaves them at the old U.
def test_moving_a_sled_moves_everything_on_it() raises:
    var layout = on(on(sledded(), "a", "sled-1", 0), "b", "sled-1", 1)
    var up = with_sled(layout, String("sled-1"), String("rack-1"), 15, 3, 8, String("Studios"))
    var across = with_sled(up.layout, String("sled-1"), String("rack-2"), 1, 3, 8, String("Studios"))
    assert_equal(across.kept.rack, "rack-2")
    assert_equal(across.kept.u, 1)
    var all = placements(across.layout)
    assert_equal(len(all), 2)
    assert_equal(all[0].item.subject.key(), "inventory:a")
    assert_equal(all[0].sled.rack, "rack-2")
    assert_equal(all[0].sled.u, 1)
    assert_equal(all[0].item.slot, 0)
    assert_equal(all[1].item.subject.key(), "inventory:b")
    assert_equal(all[1].sled.rack, "rack-2")
    assert_equal(all[1].sled.u, 1)
    assert_equal(all[1].item.slot, 1)
    # Moved onto another sled's U: refused, and nothing moved.
    var busy = with_placement(layout, placement_of(subject("srv"), String("rack-1"), 12, 2)).layout.copy()
    assert_equal(
        kind_of(refused_sled(busy, String("sled-1"), String("rack-1"), 11, 3, 8, String("Studios"))),
        Int(LayoutError.OVERLAP),
    )
    # A move out of the top of the shorter rack is refused.
    assert_equal(
        kind_of(refused_sled(layout, String("sled-1"), String("rack-2"), 9, 3, 8, String("Studios"))),
        Int(LayoutError.OUT_OF_RACK),
    )


# Proves: a sled with subjects on it is not removed (`SLED_IN_USE` naming them by slot), nor is the rack under it removed; a sled
# with nothing on it blocks its rack too; once the subjects are off it, the sled and then the rack go.
# Catches: a sled removed with servers left pointing at it.
def test_a_sled_that_carries_servers_is_not_removed_and_blocks_its_rack() raises:
    var layout = on(on(sledded(), "b", "sled-1", 1), "a", "sled-1", 0)
    var busy = Optional[LayoutError]()
    try:
        _ = without_sled(layout, String("sled-1"))
    except e:
        busy = Optional[LayoutError](e^)
    assert_equal(kind_of(busy), Int(LayoutError.SLED_IN_USE))
    assert_equal(busy.value().sled, "sled-1")
    assert_equal(len(busy.value().items), 2)
    assert_equal(busy.value().items[0], "inventory:a")
    assert_equal(busy.value().items[1], "inventory:b")
    var rack = Optional[LayoutError]()
    try:
        _ = without_rack(layout, String("rack-1"))
    except e:
        rack = Optional[LayoutError](e^)
    assert_equal(kind_of(rack), Int(LayoutError.IN_USE))
    assert_equal(rack.value().name, "rack-1")
    var bare = sledded()
    var empty_sled = Optional[LayoutError]()
    try:
        _ = without_rack(bare, String("rack-1"))
    except e:
        empty_sled = Optional[LayoutError](e^)
    assert_equal(kind_of(empty_sled), Int(LayoutError.IN_USE))
    var off = without_placement(without_placement(layout, subject("a")), subject("b"))
    var gone = without_sled(off, String("sled-1"))
    assert_equal(len(gone.sled_list()), 0)
    _ = without_rack(gone, String("rack-1"))
    var again = Optional[LayoutError]()
    try:
        _ = without_sled(gone, String("sled-1"))
    except e:
        again = Optional[LayoutError](e^)
    assert_equal(kind_of(again), Int(LayoutError.UNKNOWN_SLED))


# Proves: removing a switch that stands on a sled frees its slot, and a rack made shorter than a sled it holds is refused.
# Catches: a removed device that stays in its slot, or a rack shrunk under a sled.
def test_a_removed_device_frees_its_slot_and_a_rack_stays_above_its_sleds() raises:
    var made = with_device(sledded(), String(), plain_device("sw"))
    var layout = on(made.layout, made.kept.id, "sled-1", 0)
    assert_equal(len(layout.sled_item_list()), 1)
    assert_equal(len(without_device(layout, made.kept.id).sled_item_list()), 0)
    assert_equal(kind_of(refused_rack(layout, String("rack-1"), String(), 6)), Int(LayoutError.OUT_OF_RACK))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
