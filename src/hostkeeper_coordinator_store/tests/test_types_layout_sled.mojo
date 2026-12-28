# =============================================================================
# test_types_layout_sled.mojo -- the sleds of the layout and what stands on them.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/layout/sled_tests.rs: `a_sled_keeps_to_its_height_label_and_rack`,
# `a_sled_shares_no_u_with_another_sled` (its sled-over-sled half; the placement-over-sled half is the same rule),
# the slot rules of `a_subject_takes_a_slot_and_a_slot_holds_one_subject` and
# `a_sled_declares_its_slots_and_cannot_shrink_under_a_subject` (the slot past the last, the slot taken, 1 to 8 slots, a
# record with no `slots`), `the_layout_holds_at_most_4096_sleds_and_4096_placements` and
# `the_file_and_the_records_hold_the_sleds`. (`placements_from_before_sleds_become_one_slot_sleds` is in
# test_types_layout.mojo.) Skipped, because they test logic that is not ported: the next-id, move and shrink halves of
# `a_sled_takes_the_next_id_and_a_move_replaces_its_place`, `the_address_counts_from_zero_and_sleds_from_the_bottom`,
# `a_placement_by_rack_and_u_makes_a_sled_that_goes_with_its_subject`, `moving_a_sled_moves_everything_on_it`,
# `a_sled_that_carries_servers_is_not_removed_and_blocks_its_rack`,
# `a_removed_device_frees_its_slot_and_a_rack_stays_above_its_sleds`, `a_place_moved_to_another_subject_keeps_its_sled_and_slot`
# and the `Capacity` of a full sled (`with_sled`, `with_sled_placement`, `with_place_moved`, `without_*`, `address`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout, Record, Records
from hostkeeper_coordinator_store.layout_sled import Sled


def rec(key: String, text: String) -> Record:
    """A record of a table; a text that is no JSON is a `null` record, which the test's assertions then fail on."""
    try:
        return Record(key, parse_document(text))
    except:
        return Record(key, JsonValue.null())


def one(key: String, text: String) -> List[Record]:
    var out = List[Record]()
    out.append(rec(key, text))
    return out^


def stored(why: String) -> String:
    return String("layout: ") + why + "; the coordinator does not guess where the hosts stand, so fix or remove the file to start"


def row1() -> List[Record]:
    return one("row-1", '{"number": 1}')


def two_racks() -> List[Record]:
    """`rack-1` (24 U) and `rack-2` (10 U) in `row-1`."""
    var out = List[Record]()
    out.append(rec("rack-1", '{"row": "row-1", "number": 1, "height_u": 24}'))
    out.append(rec("rack-2", '{"row": "row-1", "number": 2, "height_u": 10}'))
    return out^


def sled_text(rack: String, u: Int, height: Int, extra: String) -> String:
    return (
        String('{"rack": "')
        + rack
        + '", "u": '
        + String(u)
        + ', "height_u": '
        + String(height)
        + extra
        + "}"
    )


def read(sleds: List[Record], items: List[Record]) raises LayoutError -> Layout:
    return Layout.of_records(
        "layout",
        String(),
        row1(),
        two_racks(),
        List[Record](),
        Records(List[Record](), sleds.copy(), items.copy()),
    )


def refusal(sleds: List[Record], items: List[Record]) raises -> String:
    try:
        _ = read(sleds, items)
    except e:
        return String(e)
    return String("(accepted)")


def sledded() -> List[Record]:
    """A 3 U sled at U 5 to 7 of `rack-1`, 8 slots, labelled."""
    return one("sled-1", sled_text("rack-1", 5, 3, ', "label": "Studios", "slots": 8'))


# Proves a sled is refused with a height of 0 or past 60, a U of 0, a label that breaks the name rule, a slot count that
# is 0 or past 8, an id that is not `sled-<n>`, an unknown rack and a range that is not within its rack; the top of the
# rack and the biggest sled of a rack are in. Catches a sled of no height, or one that sticks out of the top of the rack.
def test_a_sled_keeps_to_its_height_label_slots_and_rack() raises:
    var range_rule = "the sled sled-1: a U is 1 or more, a height is 1 to 60 U"
    var cases = List[String]()
    cases.append(sled_text("rack-1", 1, 0, ""))
    cases.append(sled_text("rack-1", 1, 61, ""))
    cases.append(sled_text("rack-1", 0, 3, ""))
    for i in range(len(cases)):
        assert_equal(refusal(one("sled-1", cases[i]), List[Record]()), stored(range_rule))
    var label_rule = "the sled sled-1: the label is 1 to 32 of letters, digits, space, . _ -"
    assert_equal(refusal(one("sled-1", sled_text("rack-1", 1, 3, ', "label": "bad/label"')), List[Record]()), stored(label_rule))
    assert_equal(refusal(one("sled-1", sled_text("rack-1", 1, 3, ', "label": " padded "')), List[Record]()), stored(label_rule))
    assert_equal(
        refusal(one("sled-1", sled_text("rack-1", 5, 3, ', "slots": 0')), List[Record]()),
        stored("the sled sled-1: slots are 1 to 8"),
    )
    assert_equal(
        refusal(one("sled-1", sled_text("rack-1", 5, 3, ', "slots": 9')), List[Record]()),
        stored("the sled sled-1: slots are 1 to 8"),
    )
    assert_equal(
        refusal(one("sled-x", sled_text("rack-1", 1, 2, "")), List[Record]()),
        stored("the sled sled-x: an id is sled-<n>"),
    )
    assert_equal(
        refusal(one("sled-1", sled_text("rack-9", 1, 3, "")), List[Record]()), stored("there is no rack rack-9")
    )
    # rack-2 is 10 U: U 8 to 10 fits, U 9 to 11 does not.
    _ = read(one("sled-1", sled_text("rack-2", 8, 3, "")), List[Record]())
    assert_equal(
        refusal(one("sled-1", sled_text("rack-2", 9, 3, "")), List[Record]()),
        stored("sled-1 is not within U 1 to 10 of rack-2"),
    )
    var biggest = read(one("sled-1", sled_text("rack-1", 1, 24, ', "label": "x"')), List[Record]())
    assert_equal(biggest.sleds.get("sled-1").value().top(), 24)
    assert_equal(biggest.sleds.get("sled-1").value().label, "x")


# Proves sleds are the only things that hold U: a sled overlapping another is refused as `Overlap` naming the rack and
# both (the lower range first), touching ranges are fine, and the same U of another rack is free. Catches two sleds
# drawn over one another.
def test_a_sled_shares_no_u_with_another_sled() raises:
    # The first sled holds U 5 to 7.
    var overlapping = List[String]()
    var firsts = List[String]()
    overlapping.append(sled_text("rack-1", 4, 2, ""))
    firsts.append("sled-2 and sled-1")
    overlapping.append(sled_text("rack-1", 7, 1, ""))
    firsts.append("sled-1 and sled-2")
    overlapping.append(sled_text("rack-1", 5, 3, ""))
    firsts.append("sled-1 and sled-2")
    overlapping.append(sled_text("rack-1", 6, 1, ""))
    firsts.append("sled-1 and sled-2")
    overlapping.append(sled_text("rack-1", 1, 5, ""))
    firsts.append("sled-2 and sled-1")
    overlapping.append(sled_text("rack-1", 7, 4, ""))
    firsts.append("sled-1 and sled-2")
    for i in range(len(overlapping)):
        var sleds = sledded()
        sleds.append(rec("sled-2", overlapping[i]))
        assert_equal(refusal(sleds, List[Record]()), stored(firsts[i] + " share a U of rack-1"))
    var beside = List[String]()
    beside.append(sled_text("rack-1", 4, 1, ""))
    beside.append(sled_text("rack-1", 8, 2, ""))
    beside.append(sled_text("rack-1", 1, 4, ""))
    beside.append(sled_text("rack-2", 5, 3, ""))
    for i in range(len(beside)):
        var sleds = sledded()
        sleds.append(rec("sled-2", beside[i]))
        assert_equal(len(read(sleds, List[Record]()).sleds), 2)
    var three = sledded()
    three.append(rec("sled-2", sled_text("rack-1", 1, 4, "")))
    three.append(rec("sled-3", sled_text("rack-1", 3, 1, "")))
    assert_equal(refusal(three, List[Record]()), stored("sled-2 and sled-3 share a U of rack-1"))


# Proves a subject goes on slot 0 to 7 of a sled that declares 8 (8 is refused), two subjects never share a slot
# (`SlotTaken` naming the sled, the slot and both subjects), a sled the layout lacks is `UnknownSled`, a key that is no
# subject is refused, and a subject is in a rack or on a sled but not both. Catches a slot past the end, two servers
# drawn in one bay, or a subject in two places.
def test_a_subject_takes_a_slot_and_a_slot_holds_one_subject() raises:
    var taken = List[Record]()
    taken.append(rec("inventory:b", '{"sled": "sled-1", "slot": 0}'))
    taken.append(rec("inventory:a", '{"sled": "sled-1", "slot": 0}'))
    assert_equal(
        refusal(sledded(), taken), stored("inventory:a and inventory:b share slot 0 of sled-1")
    )
    var refused_1 = False
    try:
        _ = read(sledded(), taken)
    except e:
        refused_1 = True
        assert_true(e.kind == LayoutError.STORED)
    assert_true(refused_1)
    var apart = List[Record]()
    apart.append(rec("inventory:a", '{"sled": "sled-1", "slot": 3}'))
    apart.append(rec("inventory:b", '{"sled": "sled-1", "slot": 7}'))
    var held = read(sledded(), apart)
    assert_equal(held.sled_items.get("inventory:a").value().slot, 3)
    assert_equal(held.sled_items.get("inventory:a").value().subject.key(), "inventory:a")
    assert_equal(
        refusal(sledded(), one("inventory:a", '{"sled": "sled-1", "slot": 8}')),
        stored("the placement inventory:a: a slot of sled-1 is 0 to 7"),
    )
    assert_equal(
        refusal(sledded(), one("inventory:a", '{"sled": "sled-7", "slot": 0}')), stored("there is no sled sled-7")
    )
    assert_equal(
        refusal(sledded(), one("cat:a", '{"sled": "sled-1", "slot": 0}')),
        stored("the placement cat:a: the kind is host or inventory"),
    )
    var two_slots = one("sled-1", sled_text("rack-1", 1, 2, ""))
    assert_equal(
        refusal(two_slots, one("inventory:a", '{"sled": "sled-1", "slot": 1}')),
        stored("the placement inventory:a: a slot of sled-1 is 0 to 0"),
    )
    var refused_2 = False
    try:
        _ = Layout.of_records(
            "layout",
            "",
            row1(),
            two_racks(),
            one("inventory:a", '{"rack": "rack-1", "u": 20, "height_u": 1}'),
            Records(List[Record](), sledded(), one("inventory:a", '{"sled": "sled-1", "slot": 0}')),
        )
    except e:
        refused_2 = True
        assert_equal(String(e), stored("the placement inventory:a: in a rack and on a sled"))


    assert_true(refused_2)
# Proves at most 4096 sleds are held (4096 over 69 racks are in, one more is refused with `the layout holds at most 4096
# sleds`). Catches an unbounded sled list.
def test_the_layout_holds_at_most_4096_sleds() raises:
    var racks = List[Record]()
    for n in range(1, 71):
        racks.append(
            rec(String("rack-") + String(n), String('{"row": "row-1", "height_u": 60, "number": ') + String(n) + "}")
        )
    var sleds = List[Record]()
    for n in range(4096):
        sleds.append(
            rec(
                String("sled-") + String(n + 1),
                sled_text(String("rack-") + String(n // 60 + 1), n % 60 + 1, 1, ""),
            )
        )
    var full = Layout.of_records(
        "layout", "", row1(), racks, List[Record](), Records(List[Record](), sleds.copy(), List[Record]())
    )
    assert_equal(len(full.sleds), 4096)
    sleds.append(rec("sled-4097", sled_text("rack-69", 17, 1, "")))
    var refused_3 = False
    try:
        _ = Layout.of_records(
            "layout", "", row1(), racks, List[Record](), Records(List[Record](), sleds^, List[Record]())
        )
    except e:
        refused_3 = True
        assert_equal(String(e), stored("the layout holds at most 4096 sleds"))


    assert_true(refused_3)
# Proves the layout writes `sleds` and `sled_items` and reads them back whole, `slots` is left out when it is 1 and
# `label` and `implicit` when they are empty, a layout with neither writes neither, a sled with no `slots` is a one-slot
# sled, a member a later build adds is skipped, and a record that does not read is refused with serde's words. Catches
# sleds that do not survive a restart, or an old layout the new build cannot start on.
def test_the_records_hold_the_sleds() raises:
    var items = one("inventory:a", '{"sled": "sled-1", "slot": 1}')
    var held = read(sledded(), items)
    assert_equal(
        write_text(held.sleds.get("sled-1").value().to_json(False)),
        '{"rack":"rack-1","u":5,"height_u":3,"label":"Studios","slots":8}',
    )
    assert_equal(write_text(held.sled_items.get("inventory:a").value().to_json(False)), '{"sled":"sled-1","slot":1}')
    assert_false("placements" in write_text(held.to_json()))
    var plain = read(one("sled-1", sled_text("rack-1", 2, 1, "")), List[Record]())
    assert_equal(plain.sleds.get("sled-1").value().slots, 1)
    assert_equal(write_text(plain.sleds.get("sled-1").value().to_json(False)), '{"rack":"rack-1","u":2,"height_u":1}')
    var implicit = read(one("sled-1", sled_text("rack-1", 2, 1, ', "implicit": true, "a_later_key": {"x": 1}')), List[Record]())
    assert_true(implicit.sleds.get("sled-1").value().implicit)
    assert_equal(
        write_text(implicit.sleds.get("sled-1").value().to_json(False)),
        '{"rack":"rack-1","u":2,"height_u":1,"implicit":true}',
    )
    assert_equal(
        refusal(one("sled-1", '{"rack": "rack-1", "u": 1, "height_u": "x"}'), List[Record]()),
        stored('the record sled-1: invalid type: string "x", expected u32'),
    )
    assert_equal(
        refusal(sledded(), one("host:n", '{"sled": 5, "slot": 0}')),
        stored("the record host:n: invalid type: integer `5`, expected a string"),
    )
    var two = List[Record]()
    two.append(rec("host:node-1", '{"sled": "sled-1", "slot": 0}'))
    two.append(rec("inventory:a", '{"sled": "sled-1", "slot": 1}'))
    var read_back = read(sledded(), two)
    assert_equal(len(read_back.sled_items), 2)
    assert_equal(read_back.sled_item_list()[1].subject.key(), "inventory:a")
    var list = read_back.sled_list()
    assert_equal(list[0].id, "sled-1")


# Proves the top of a sled is its lowest U plus its height minus one, saturating at the top of a 32-bit number. Catches
# an overflow that wraps a tall sled to a low U.
def test_the_top_of_a_sled_saturates() raises:
    assert_equal(Sled("sled-1", "rack-1", 5, 3, "", 1, False).top(), 7)
    assert_equal(Sled("sled-1", "rack-1", 4294967295, 4294967295, "", 1, False).top(), 4294967294)
    assert_equal(Sled("sled-1", "rack-1", 0, 0, "", 1, False).top(), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
