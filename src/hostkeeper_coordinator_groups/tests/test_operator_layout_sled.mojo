# =============================================================================
# test_operator_layout_sled.mojo -- the sled calls of `Layout` of the operator API.
# =============================================================================
#
# Ports `a_sled_is_added_carries_servers_moves_with_them_and_is_removed_when_empty` and
# `a_refused_sled_call_changes_nothing_and_writes_no_audit_line` of crates/hostkeeper-coordinator/src/operator_layout_sled_tests.rs,
# over the groups' rig, with its `sled_world` (rack-1 of 24 U and a 3 U sled at U 5) as `sled_rig`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.layout import LayoutRefusal, PlaceLayoutRequest, PutLayoutSledRequest, RemoveLayoutSledRequest

from hostkeeper_coordinator_groups.operator_layout import (
    layout_add_row,
    layout_place,
    layout_put_rack,
    layout_put_sled,
    layout_remove_rack,
    layout_remove_sled,
    layout_unplace,
)
from hostkeeper_coordinator_groups.testing import GroupsRig, caller
from hostkeeper_coordinator_groups.testing_calls import (
    add_row,
    audit_actions,
    get,
    host_subject,
    on_sled,
    place_at,
    place_refusal,
    rack_of,
    remove_rack,
    remove_rack_refusal,
    number_of,
    remove_sled,
    sled_at,
    unplace,
)

comptime _R = LayoutRefusal


def sled_refusal(rig: GroupsRig, request: PutLayoutSledRequest) -> Int:
    var number = -1
    try:
        _ = layout_put_sled(rig.c, caller(), request)
    except why:
        number = number_of(why)
    return number


def remove_sled_refusal(rig: GroupsRig, request: RemoveLayoutSledRequest) -> Int:
    var number = -1
    try:
        _ = layout_remove_sled(rig.c, caller(), request)
    except why:
        number = number_of(why)
    return number



def sled_rig() raises -> GroupsRig:
    """A rig with `rack-1` (24 U) and a 3 U sled labelled `Studios` at U 5, eight slots."""
    var rig = GroupsRig()
    var row = layout_add_row(rig.c, caller(), add_row()).row.value().id.copy()
    _ = layout_put_rack(rig.c, caller(), rack_of(row, 24))
    var request = sled_at(String("rack-1"), 5, 3)
    request.label = String("Studios")
    request.slots = 8
    var sled = layout_put_sled(rig.c, caller(), request)
    assert_equal(sled.sled.value().id, "sled-1")
    return rig^


# Proves: `PutSled` adds a sled (id, number, address, label back), `Place` with a sled puts a server on its lowest free slot (or
# on the slot named) and `Get` lists it with `sled`, `slot`, the computed address and the sled's rack, U and height, a `Place` by
# rack and U makes a sled that `Get` lists too and that goes when its server is unplaced, a second `Place` moves the server,
# moving the sled with `PutSled` keeps the server on it, `Unplace` takes it off, `RemoveSled` removes the empty sled, and every
# write is audited under its own action with the id of the sled or the subject's key.
# Catches: a server whose sled is not reported, a sled move that strands its servers, an implicit sled that stays after its
# server leaves, or a write with no audit line.
def test_a_sled_is_added_carries_servers_moves_with_them_and_is_removed_when_empty() raises:
    var rig = sled_rig()
    var got = get(rig)
    assert_equal(len(got.sleds), 1)
    var s = got.sleds[0].copy()
    assert_equal(s.id, "sled-1")
    assert_equal(s.rack, "rack-1")
    assert_equal(s.number, 0)
    assert_equal(s.u, 5)
    assert_equal(s.height_u, 3)
    assert_equal(s.label, "Studios")
    assert_equal(s.address, "C0-R0-R0-S0")
    assert_equal(s.slots, 8)

    var placed = layout_place(rig.c, caller(), on_sled(host_subject("node-1"), String("sled-1"), Optional[UInt32](1)))
    var p = placed.placement.value().copy()
    assert_equal(p.subject.value().id, "node-1")
    assert_equal(p.rack, "rack-1")
    assert_equal(p.u, 5)
    assert_equal(p.height_u, 3)
    assert_equal(p.sled, "sled-1")
    assert_equal(p.slot, 1)
    assert_equal(p.address, "C0-R0-R0-S0-S1")
    # A placement by rack and U makes a sled; both are listed by U.
    _ = layout_place(rig.c, caller(), place_at(host_subject("node-2"), String("rack-1"), 12, 1))
    got = get(rig)
    assert_equal(len(got.placements), 2)
    assert_equal(got.placements[0].subject.value().id, "node-1")
    assert_equal(got.placements[0].sled, "sled-1")
    assert_equal(got.placements[0].slot, 1)
    assert_equal(got.placements[0].address, "C0-R0-R0-S0-S1")
    assert_equal(got.placements[1].subject.value().id, "node-2")
    assert_equal(got.placements[1].sled, "sled-2")
    assert_equal(got.placements[1].slot, 0)
    assert_equal(got.placements[1].u, 12)
    assert_equal(got.placements[1].height_u, 1)
    assert_equal(got.placements[1].address, "C0-R0-R0-S1-S0")
    assert_equal(got.sleds[0].id, "sled-1")
    assert_equal(got.sleds[0].number, 0)
    assert_equal(got.sleds[1].id, "sled-2")
    assert_equal(got.sleds[1].number, 1)
    assert_equal(got.sleds[1].address, "C0-R0-R0-S1")
    # A move of the sled (another U, a taller sled) keeps the server on it.
    var move = sled_at(String("rack-1"), 15, 4)
    move.id = String("sled-1")
    move.reason = String("re-racked")
    var moved = layout_put_sled(rig.c, caller(), move)
    assert_equal(moved.sled.value().u, 15)
    assert_equal(moved.sled.value().height_u, 4)
    var held = False
    var after = get(rig)
    for i in range(len(after.placements)):
        if after.placements[i].sled == "sled-1" and after.placements[i].slot == 1:
            held = True
    assert_true(held)
    # A server moves from a sled to a rack and back.
    _ = layout_place(rig.c, caller(), place_at(host_subject("node-1"), String("rack-1"), 1, 1))
    _ = layout_place(rig.c, caller(), on_sled(host_subject("node-1"), String("sled-1"), Optional[UInt32]()))
    _ = layout_unplace(rig.c, caller(), unplace(String("node-1")))
    _ = layout_remove_sled(rig.c, caller(), remove_sled(String("sled-1")))
    var left = get(rig).sleds.copy()
    assert_equal(len(left), 1)
    assert_equal(left[0].id, "sled-2")
    _ = layout_unplace(rig.c, caller(), unplace(String("node-2")))
    assert_equal(len(get(rig).sleds), 0)
    var actions = audit_actions(rig)
    var sleds = List[String]()
    var placed_here = False
    for i in range(len(actions)):
        if actions[i].startswith("layout_sled"):
            sleds.append(actions[i])
        if actions[i] == "layout_place host:node-1":
            placed_here = True
    assert_equal(len(sleds), 3)
    assert_equal(sleds[0], "layout_sled_put sled")
    assert_equal(sleds[1], "layout_sled_put sled-1")
    assert_equal(sleds[2], "layout_sled_remove sled-1")
    assert_true(placed_here)


def _slots_of(rig: GroupsRig, sled: String) raises -> List[UInt32]:
    var out = List[UInt32]()
    var read = get(rig)
    for i in range(len(read.placements)):
        if read.placements[i].sled == sled:
            out.append(read.placements[i].slot)
    return out^


# Proves: each refusal of a sled is its token and changes nothing and writes no audit line: a sled over another sled or past the
# rack's top is `overlap` or `out_of_rack`, a bad height, U, label or reason `invalid_request`, an unknown rack or sled its own
# token, a slot taken `overlap`, a slot past 7 or a slot with no sled, or a rack together with a sled, `invalid_request`, a sled
# with every slot taken `capacity`, and a sled that carries a server cannot be removed (`in_use`), nor can its rack.
# Catches: a refused sled call that is half kept, or a sled removed with servers on it.
def test_a_refused_sled_call_changes_nothing_and_writes_no_audit_line() raises:
    var rig = sled_rig()
    _ = layout_place(rig.c, caller(), place_at(host_subject("srv"), String("rack-1"), 2, 1))
    _ = layout_place(rig.c, caller(), on_sled(host_subject("a"), String("sled-1"), Optional[UInt32](0)))
    var lines = len(rig.fake.audit())
    var rack = String("rack-1")
    assert_equal(sled_refusal(rig, sled_at(rack, 2, 2)), _R.LAYOUT_REFUSAL_OVERLAP)
    assert_equal(sled_refusal(rig, sled_at(rack, 7, 3)), _R.LAYOUT_REFUSAL_OVERLAP)
    assert_equal(sled_refusal(rig, sled_at(rack, 23, 3)), _R.LAYOUT_REFUSAL_OUT_OF_RACK)
    assert_equal(sled_refusal(rig, sled_at(rack, 10, 0)), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    assert_equal(sled_refusal(rig, sled_at(rack, 10, 61)), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    assert_equal(sled_refusal(rig, sled_at(rack, 0, 2)), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    var labelled = sled_at(rack, 10, 2)
    labelled.label = String("a/b")
    assert_equal(sled_refusal(rig, labelled), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    var reasoned = sled_at(rack, 10, 2)
    reasoned.reason = String("a\x07")
    assert_equal(sled_refusal(rig, reasoned), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    assert_equal(sled_refusal(rig, sled_at(String("rack-9"), 10, 2)), _R.LAYOUT_REFUSAL_UNKNOWN_RACK)
    var unknown = sled_at(rack, 10, 2)
    unknown.id = String("sled-9")
    assert_equal(sled_refusal(rig, unknown), _R.LAYOUT_REFUSAL_UNKNOWN_SLED)

    _ = layout_place(rig.c, caller(), on_sled(host_subject("b"), String("sled-1"), Optional[UInt32]()))
    var after_b = get(rig)
    var slots = _slots_of(rig, String("sled-1"))
    assert_equal(len(slots), 2)
    assert_equal(slots[0], 0)
    assert_equal(slots[1], 1)
    assert_equal(place_refusal(rig, on_sled(host_subject("c"), String("sled-1"), Optional[UInt32](1))), _R.LAYOUT_REFUSAL_OVERLAP)
    assert_equal(
        place_refusal(rig, on_sled(host_subject("c"), String("sled-1"), Optional[UInt32](8))),
        _R.LAYOUT_REFUSAL_INVALID_REQUEST,
    )
    assert_equal(
        place_refusal(rig, on_sled(host_subject("c"), String(), Optional[UInt32](0))), _R.LAYOUT_REFUSAL_INVALID_REQUEST
    )
    var with_rack = on_sled(host_subject("c"), String("sled-1"), Optional[UInt32]())
    with_rack.rack = String("rack-1")
    assert_equal(place_refusal(rig, with_rack), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    var with_u = on_sled(host_subject("c"), String("sled-1"), Optional[UInt32]())
    with_u.u = 3
    assert_equal(place_refusal(rig, with_u), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    var with_height = on_sled(host_subject("c"), String("sled-1"), Optional[UInt32]())
    with_height.height_u = 1
    assert_equal(place_refusal(rig, with_height), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    assert_equal(
        place_refusal(rig, on_sled(host_subject("c"), String("sled-7"), Optional[UInt32]())), _R.LAYOUT_REFUSAL_UNKNOWN_SLED
    )
    assert_equal(remove_sled_refusal(rig, remove_sled(String("sled-1"))), _R.LAYOUT_REFUSAL_IN_USE)
    assert_equal(remove_sled_refusal(rig, remove_sled(String("sled-9"))), _R.LAYOUT_REFUSAL_UNKNOWN_SLED)
    assert_equal(remove_rack_refusal(rig, remove_rack(String("rack-1"))), _R.LAYOUT_REFUSAL_IN_USE)
    assert_equal(len(get(rig).placements), len(after_b.placements))
    assert_equal(len(rig.fake.audit()), lines + 1)
    for n in range(6):
        _ = layout_place(rig.c, caller(), on_sled(host_subject("fill" + String(n)), String("sled-1"), Optional[UInt32]()))
    assert_equal(
        place_refusal(rig, on_sled(host_subject("last"), String("sled-1"), Optional[UInt32]())), _R.LAYOUT_REFUSAL_CAPACITY
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
