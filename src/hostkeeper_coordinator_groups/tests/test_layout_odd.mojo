# =============================================================================
# test_layout_odd.mojo -- the odd inputs of the layout's changes, and a change judged on a copy the store has moved past.
# =============================================================================
#
# No Rust counterpart as a test of its own: the Rust `parse::<u64>` of an id's number, the saturating next number, the text of a
# refusal, the conversion of a backend's error and the refusal of a change whose fresh copy differs from the snapshot it was
# judged on are covered there by the language or by the crate's other tests. Here each is a small behaviour with its own test.
# `place_entry` (operator_layout.rs), which the Rust calls from the approval of an enrollment (operator_enrollment.rs, step H10),
# is tested here alone.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.layout import LayoutRefusal

from hostkeeper_coordinator_store.audit import Named
from hostkeeper_coordinator_store.edit import Fresh
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.layout import Layout

from hostkeeper_coordinator_groups.layout_edit import _next_number, parse_u64
from hostkeeper_coordinator_groups.layout_proto import LayoutRefused, place_entry
from hostkeeper_coordinator_groups.layout_store import layout_error
from hostkeeper_coordinator_groups.operator_layout import layout_add_row
from hostkeeper_coordinator_groups.testing import GroupsRig, caller
from hostkeeper_coordinator_groups.testing_calls import add_row, get, remove_row, remove_row_refusal
from hostkeeper_coordinator_groups.testing_layout import kind_of


# Proves: the number of an id is read as Rust's `u64::from_str` reads it: digits that fit in 64 bits, with an optional leading
# `+`; an empty text, a sign alone, a text with another character and a number past 64 bits are no number.
# Catches: an id `row-+` or `row-18446744073709551616` read as a number, which would put a second row under an id.
def test_the_number_of_an_id_is_read_as_a_u64() raises:
    assert_equal(parse_u64("7").value(), 7)
    assert_equal(parse_u64("007").value(), 7)
    assert_equal(parse_u64("+5").value(), 5)
    assert_equal(parse_u64("18446744073709551615").value(), 0xFFFF_FFFF_FFFF_FFFF)
    assert_false(Bool(parse_u64("")))
    assert_false(Bool(parse_u64("+")))
    assert_false(Bool(parse_u64("5x")))
    assert_false(Bool(parse_u64("-5")))
    assert_false(Bool(parse_u64("18446744073709551616")))
    assert_false(Bool(parse_u64("99999999999999999999")))


# Proves: the next number is one more than the highest, 0 for none, and stays at the highest when it cannot grow.
# Catches: a number that wraps to 0 and gives a second row the number of the first.
def test_the_next_number_saturates() raises:
    assert_equal(_next_number(Optional[UInt32]()), 0)
    assert_equal(_next_number(Optional[UInt32](0)), 1)
    assert_equal(_next_number(Optional[UInt32](41)), 42)
    assert_equal(_next_number(Optional[UInt32](UInt32(0xFFFFFFFF))), UInt32(0xFFFFFFFF))


# Proves: a refusal is written with its number, and the backend's error is the layout's own when it is one, and a store failure
# otherwise.
# Catches: a refusal that reaches a log with no number, and a layout error of the backend taken as a failure to write.
def test_a_refusal_has_its_words_and_a_backend_error_its_layout_kind() raises:
    assert_equal(String(LayoutRefused(LayoutRefusal.LAYOUT_REFUSAL_IN_USE)), "layout refusal " + String(LayoutRefusal.LAYOUT_REFUSAL_IN_USE))
    var own = layout_error(BackendError.of_layout(LayoutError.name_taken(String("row 1"))))
    assert_equal(Int(own.kind), Int(LayoutError.NAME_TAKEN))
    assert_equal(own.name, "row 1")
    var other = layout_error(store_failure())
    assert_equal(Int(other.kind), Int(LayoutError.IO))


# Proves: a change judged on the coordinator's copy and refused on the fresh one the store reads is refused with the fresh
# one's error, and memory then holds the fresh copy (as `begin` of the Rust store makes it): a row another coordinator already
# removed is `unknown_row`, not removed twice. The audit line of the call stays, as in the Rust `change_layout`, which writes it
# before the layout changes.
# Catches: a change applied over a copy the store has moved past, which loses the other coordinator's edit.
def test_a_change_the_fresh_copy_refuses_is_refused() raises:
    var rig = GroupsRig()
    _ = layout_add_row(rig.c, caller(), add_row())
    var fresh = Fresh()
    fresh.layout = Optional[Layout](Layout())
    rig.fake.hold_edits(fresh^, Optional[UInt64]())
    var lines = len(rig.fake.audit())
    assert_equal(remove_row_refusal(rig, remove_row(String("row-1"))), LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_ROW)
    assert_equal(len(rig.fake.audit()), lines + 1)
    assert_equal(len(get(rig).rows), 0)
    rig.fake.release_edits()


# Proves: the audit entry an approval's placement writes is a `layout_place` by the approver about the subject's key, with the
# reason `approval` and no other field set.
# Catches: a placement audited under another action, about another subject, or with the default reason, so the audit cannot
# tell an approval's placement from an operator's.
def test_an_approvals_placement_is_audited_as_a_layout_place_for_approval() raises:
    var entry = place_entry(Named(String("coordinator")), String("sled:sled-1"))
    assert_equal(entry.by, "coordinator")
    assert_equal(entry.action, "layout_place")
    assert_equal(entry.subject.value(), "sled:sled-1")
    assert_equal(entry.reason.value(), "approval")
    assert_false(Bool(entry.api_token))
    assert_false(Bool(entry.service))
    assert_false(Bool(entry.node_id))
    assert_false(Bool(entry.host_group))
    assert_false(Bool(entry.source))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
