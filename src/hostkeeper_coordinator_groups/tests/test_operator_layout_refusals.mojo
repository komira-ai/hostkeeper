# =============================================================================
# test_operator_layout_refusals.mojo -- what the calls of `Layout` refuse, and what a failed write leaves.
# =============================================================================
#
# Ports `a_refused_write_changes_nothing_and_leaves_no_audit_line`, `the_sixty_fifth_row_is_refused_as_capacity`,
# `only_the_operator_reaches_the_layout`, `a_commit_that_fails_changes_nothing_and_a_resend_lands` and
# `each_error_of_the_layout_is_a_refusal` (the mapping of a `LayoutError` to its refusal, as a table) of
# crates/hostkeeper-coordinator/src/operator_layout_tests.rs.
#
# Also a test with no Rust counterpart: a_store_that_cannot_begin_an_edit_is_store_failed_with_no_audit_line.
#
# Not ported: `each_refusal_is_a_status_with_its_code_and_token` (the gRPC adapter's status of each refusal: step H11).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.layout import (
    GetLayoutRequest,
    LayoutRefusal,
    LayoutSubject,
    LayoutSubjectKind,
    NetworkRole,
    PlaceLayoutRequest,
    PutLayoutDeviceRequest,
    PutLayoutNameRequest,
    PutLayoutRackRequest,
    PutLayoutSledRequest,
    RemoveLayoutDeviceRequest,
    RemoveLayoutSledRequest,
    UnplaceLayoutRequest,
)

from hostkeeper_coordinator_store.errors import IoError, StoreError
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.layout_types import Subject

from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_groups.layout_proto import LayoutRefused, layout_refusal
from hostkeeper_coordinator_groups.operator_layout import (
    layout_add_row,
    layout_get,
    layout_place,
    layout_put_device,
    layout_put_name,
    layout_put_rack,
    layout_put_sled,
    layout_remove_device,
    layout_remove_rack,
    layout_remove_row,
    layout_remove_sled,
    layout_unplace,
)
from hostkeeper_coordinator_groups.testing import GroupsRig, caller
from hostkeeper_coordinator_groups.testing_calls import (
    add_row,
    add_row_refusal,
    audit_actions,
    get,
    host_subject,
    name_of,
    name_refusal,
    place_at,
    place_refusal,
    rack_of,
    rack_refusal,
    remove_rack,
    remove_rack_refusal,
    remove_row,
    remove_row_refusal,
    unplace,
    unplace_refusal,
)

comptime _R = LayoutRefusal


# Proves: a placement that overlaps another, one past the rack's top, and one with a U or height of 0 are refused as `overlap`,
# `out_of_rack` and `invalid_request`, a row or a rack that holds something is `in_use`, and each refusal changes nothing and
# writes no audit line.
# Catches: a refusal that leaves half a change, or an audit line for a change that did not happen.
def test_a_refused_write_changes_nothing_and_leaves_no_audit_line() raises:
    var rig = GroupsRig()
    _ = layout_add_row(rig.c, caller(), add_row())
    _ = layout_put_rack(rig.c, caller(), rack_of(String("row-1"), 10))
    _ = layout_place(rig.c, caller(), place_at(host_subject("a"), String("rack-1"), 3, 2))
    var before = rig.c.layout.snapshot()
    var lines = len(rig.fake.audit())

    var rack = String("rack-1")
    assert_equal(place_refusal(rig, place_at(host_subject("b"), rack, 4, 2)), _R.LAYOUT_REFUSAL_OVERLAP)
    assert_equal(place_refusal(rig, place_at(host_subject("b"), rack, 10, 2)), _R.LAYOUT_REFUSAL_OUT_OF_RACK)
    assert_equal(place_refusal(rig, place_at(host_subject("b"), String("rack-9"), 1, 1)), _R.LAYOUT_REFUSAL_UNKNOWN_RACK)
    assert_equal(place_refusal(rig, place_at(host_subject("b"), rack, 0, 1)), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    assert_equal(place_refusal(rig, place_at(host_subject("b"), rack, 1, 0)), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    assert_equal(place_refusal(rig, place_at(Optional[LayoutSubject](), rack, 1, 1)), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    var nokind = Optional[LayoutSubject](LayoutSubject(kind=LayoutSubjectKind(0), id=String("x")))
    assert_equal(place_refusal(rig, place_at(nokind, rack, 1, 1)), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    var reasoned = place_at(host_subject("b"), rack, 1, 1)
    reasoned.reason = String("x") * 300
    assert_equal(place_refusal(rig, reasoned), _R.LAYOUT_REFUSAL_INVALID_REQUEST)

    assert_equal(remove_row_refusal(rig, remove_row(String("row-1"))), _R.LAYOUT_REFUSAL_IN_USE)
    assert_equal(remove_rack_refusal(rig, remove_rack(String("rack-1"))), _R.LAYOUT_REFUSAL_IN_USE)
    var shorter = rack_of(String(), 3)
    shorter.id = String("rack-1")
    assert_equal(rack_refusal(rig, shorter), _R.LAYOUT_REFUSAL_OUT_OF_RACK)
    assert_equal(unplace_refusal(rig, unplace(String("zz"))), _R.LAYOUT_REFUSAL_UNKNOWN_PLACEMENT)
    assert_equal(remove_row_refusal(rig, remove_row(String("row-7"))), _R.LAYOUT_REFUSAL_UNKNOWN_ROW)
    assert_equal(rack_refusal(rig, rack_of(String("row-7"), 5)), _R.LAYOUT_REFUSAL_UNKNOWN_ROW)
    assert_equal(name_refusal(rig, name_of(String("<b>"), String())), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    assert_true(rig.c.layout.snapshot() == before)
    assert_equal(len(rig.fake.audit()), lines)


# Proves: the layout holds at most 64 rows, and the 65th `AddRow` is `capacity`, with nothing added.
# Catches: a layout grown without bound through the API.
def test_the_sixty_fifth_row_is_refused_as_capacity() raises:
    var rig = GroupsRig()
    for _ in range(64):
        _ = layout_add_row(rig.c, caller(), add_row())
    assert_equal(add_row_refusal(rig), _R.LAYOUT_REFUSAL_CAPACITY)
    assert_equal(len(get(rig).rows), 64)


def _all_refused(rig: GroupsRig, who: Caller, wanted: Int) -> Bool:
    """Whether each of the twelve calls is refused `wanted` to `who`."""
    var refused = List[Int]()
    try:
        _ = layout_get(rig.c, who, GetLayoutRequest())
        refused.append(-1)
    except why:
        refused.append(why.refusal.value)
    try:
        _ = layout_put_name(rig.c, who, name_of(String(), String()))
        refused.append(-1)
    except why:
        refused.append(why.refusal.value)
    try:
        _ = layout_add_row(rig.c, who, add_row())
        refused.append(-1)
    except why:
        refused.append(why.refusal.value)
    try:
        _ = layout_remove_row(rig.c, who, remove_row(String()))
        refused.append(-1)
    except why:
        refused.append(why.refusal.value)
    try:
        _ = layout_put_rack(rig.c, who, rack_of(String(), 0))
        refused.append(-1)
    except why:
        refused.append(why.refusal.value)
    try:
        _ = layout_remove_rack(rig.c, who, remove_rack(String()))
        refused.append(-1)
    except why:
        refused.append(why.refusal.value)
    try:
        _ = layout_place(rig.c, who, place_at(Optional[LayoutSubject](), String(), 0, 0))
        refused.append(-1)
    except why:
        refused.append(why.refusal.value)
    try:
        _ = layout_unplace(rig.c, who, UnplaceLayoutRequest(subject=Optional[LayoutSubject](), reason=String()))
        refused.append(-1)
    except why:
        refused.append(why.refusal.value)
    try:
        _ = layout_put_device(
            rig.c,
            who,
            PutLayoutDeviceRequest(
                id=String(),
                name=String(),
                role=NetworkRole(0),
                console_host=String(),
                console_device=String(),
                management_mac=String(),
                notes=String(),
                reason=String(),
            ),
        )
        refused.append(-1)
    except why:
        refused.append(why.refusal.value)
    try:
        _ = layout_remove_device(rig.c, who, RemoveLayoutDeviceRequest(id=String(), reason=String()))
        refused.append(-1)
    except why:
        refused.append(why.refusal.value)
    try:
        _ = layout_put_sled(
            rig.c,
            who,
            PutLayoutSledRequest(
                id=String(), rack=String(), u=0, height_u=0, label=String(), reason=String(), slots=0
            ),
        )
        refused.append(-1)
    except why:
        refused.append(why.refusal.value)
    try:
        _ = layout_remove_sled(rig.c, who, RemoveLayoutSledRequest(id=String(), reason=String()))
        refused.append(-1)
    except why:
        refused.append(why.refusal.value)
    if len(refused) != 12:
        return False
    for i in range(len(refused)):
        if refused[i] != wanted:
            return False
    return True


# Proves: only the operator's token reaches `Layout`: a CI token is `forbidden` and no credential `unauthorized`, on each of the
# twelve calls, and nothing changes.
# Catches: a call that skips the credential check.
def test_only_the_operator_reaches_the_layout() raises:
    var rig = GroupsRig()
    assert_true(_all_refused(rig, Caller.ci(), _R.LAYOUT_REFUSAL_FORBIDDEN))
    assert_true(_all_refused(rig, Caller.anonymous(), _R.LAYOUT_REFUSAL_UNAUTHORIZED))
    assert_true(rig.c.layout.snapshot().is_empty())
    assert_equal(len(rig.fake.audit()), 0)


# Proves: a commit that fails is `store_failed` and one whose audit line cannot be kept `audit_unavailable`, each leaving the
# layout as it was; once the store takes commits again the same call lands.
# Catches: a layout in memory that the store does not hold.
def test_a_commit_that_fails_changes_nothing_and_a_resend_lands() raises:
    var rig = GroupsRig()
    rig.fake.refuse(store_failure())
    assert_equal(add_row_refusal(rig), _R.LAYOUT_REFUSAL_STORE_FAILED)
    assert_equal(len(get(rig).rows), 0)
    rig.fake.heal()
    rig.fake.refuse(audit_failure())
    assert_equal(add_row_refusal(rig), _R.LAYOUT_REFUSAL_AUDIT_UNAVAILABLE)
    assert_equal(len(get(rig).rows), 0)
    rig.fake.heal()
    _ = layout_add_row(rig.c, caller(), add_row())
    assert_equal(len(get(rig).rows), 1)


# Proves: a change whose store cannot begin an edit is `store_failed`, with nothing changed and no audit line kept; the same call
# lands once the store takes edits again.
# Catches: a layout that is changed in memory anyway, or an audit line for a change that did not happen.
def test_a_store_that_cannot_begin_an_edit_is_store_failed_with_no_audit_line() raises:
    var rig = GroupsRig()
    var fresh_row = layout_add_row(rig.c, caller(), add_row())
    assert_equal(fresh_row.row.value().id, "row-1")
    var lines = len(rig.fake.audit())
    rig.fake.refuse_begin(store_failure())
    assert_equal(add_row_refusal(rig), _R.LAYOUT_REFUSAL_STORE_FAILED)
    assert_equal(len(get(rig).rows), 1)
    assert_equal(len(rig.fake.audit()), lines)
    rig.fake.heal()
    _ = layout_add_row(rig.c, caller(), add_row())
    assert_equal(len(get(rig).rows), 2)


# Proves: each error of the layout is the refusal of the call it is: a name or number taken, a store that cannot write and a
# stored layout that cannot be read are `name_taken` and `store_failed`, each other error its own token.
# Catches: an error that reaches the operator as another token.
def test_each_error_of_the_layout_is_a_refusal() raises:
    var io = LayoutError.io(StoreError.io(String("fake"), IoError.other(String("no"))))
    var cases = List[LayoutError]()
    var wanted = List[Int]()
    cases.append(LayoutError.name_taken(String("row 1")))
    wanted.append(_R.LAYOUT_REFUSAL_NAME_TAKEN)
    cases.append(io^)
    wanted.append(_R.LAYOUT_REFUSAL_STORE_FAILED)
    cases.append(LayoutError.stored(String("p"), String("w")))
    wanted.append(_R.LAYOUT_REFUSAL_STORE_FAILED)
    cases.append(LayoutError.unknown_placement(String("host:a")))
    wanted.append(_R.LAYOUT_REFUSAL_UNKNOWN_PLACEMENT)
    cases.append(LayoutError.unknown_device(String("net.1")))
    wanted.append(_R.LAYOUT_REFUSAL_UNKNOWN_DEVICE)
    cases.append(LayoutError.unknown_sled(String("sled-1")))
    wanted.append(_R.LAYOUT_REFUSAL_UNKNOWN_SLED)
    var items = List[String]()
    items.append(String("host:a"))
    cases.append(LayoutError.sled_in_use(String("sled-1"), items))
    wanted.append(_R.LAYOUT_REFUSAL_IN_USE)
    cases.append(LayoutError.slot_taken(String("sled-1"), 1, String("host:a"), String("host:b")))
    wanted.append(_R.LAYOUT_REFUSAL_OVERLAP)
    cases.append(LayoutError.invalid(String("x")))
    wanted.append(_R.LAYOUT_REFUSAL_INVALID_REQUEST)
    cases.append(LayoutError.unknown_row(String("row-1")))
    wanted.append(_R.LAYOUT_REFUSAL_UNKNOWN_ROW)
    cases.append(LayoutError.unknown_rack(String("rack-1")))
    wanted.append(_R.LAYOUT_REFUSAL_UNKNOWN_RACK)
    cases.append(LayoutError.in_use(String("rack-1")))
    wanted.append(_R.LAYOUT_REFUSAL_IN_USE)
    cases.append(LayoutError.overlap(String("rack-1"), String("sled-1"), String("sled-2")))
    wanted.append(_R.LAYOUT_REFUSAL_OVERLAP)
    cases.append(LayoutError.out_of_rack(String("rack-1"), String("sled-1"), 10))
    wanted.append(_R.LAYOUT_REFUSAL_OUT_OF_RACK)
    cases.append(LayoutError.capacity(String("64 rows")))
    wanted.append(_R.LAYOUT_REFUSAL_CAPACITY)
    for i in range(len(cases)):
        assert_equal(layout_refusal(cases[i]).value, wanted[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
