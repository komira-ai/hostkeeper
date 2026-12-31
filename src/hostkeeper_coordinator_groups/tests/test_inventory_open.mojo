# =============================================================================
# test_inventory_open.mojo -- `Enrollment.OpenRecord`.
# =============================================================================
#
# Ports, of crates/hostkeeper-coordinator/src/inventory_window_tests.rs, the tests of `Enrollment.OpenRecord`:
# `open_record_sets_the_window_from_now_and_changes_nothing_else`, `open_record_refuses_what_it_must_and_changes_nothing` and
# `an_open_whose_audit_line_cannot_be_written_changes_nothing`. The window of an add and the list's states are in
# test_inventory_window.mojo.
# Differences: the time is the rig's clock (see test_inventory_window.mojo); the audit line that cannot be written is the fake
# backend's refusal of audit lines.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.fake import audit_failure

from hostkeeper_proto.enrollment import EnrollmentRefusal, OpenRecordRequest

from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_groups.inventory_open import open_record
from hostkeeper_coordinator_groups.testing_inventory import Inv, add_of, shown, strs
from hostkeeper_coordinator_groups.testing_inventory import use_record

comptime _E = EnrollmentRefusal


def _open_for(host: String, secs: UInt64) -> OpenRecordRequest:
    """An open of `host` for `secs` seconds."""
    return OpenRecordRequest(host.copy(), 0, secs, "")


def _kept(mut inv: Inv, host: String) raises -> String:
    """The record of `host` as the ops state keeps it, as text."""
    var all = inv.w.rig.c.core.ops.state().inventory.copy()
    for i in range(len(all)):
        if all[i].host_id == host:
            return String(all[i])
    return String()


# Proves: `OpenRecord` sets the window of an existing record from now (for the default length when none is asked) and changes
# nothing else of it; it moves the end of a window still open, earlier or later; and its audit line says the end, with the reason
# when there is one.
# Catches: an open that resets the other fields of the record, counts the end from the record's add, or leaves the end off the audit.
def test_open_record_sets_the_window_from_now_and_changes_nothing_else() raises:
    var inv = Inv()
    inv.with_window(600, 3600)
    var now = inv.start()
    _ = inv.add(add_of("mac-1", strs("0c:c4:7a:00:00:09"), "", role=""))
    _ = inv.add(add_of("db-1", strs("0c:c4:7a:00:00:02"), ""))
    var kept = inv.w.rig.c.core.ops.state().inventory.copy()
    var before = String()
    for i in range(len(kept)):
        if kept[i].host_id == "db-1":
            before = String(kept[i])
            kept[i].approve_until_unix = now + 1600

    inv.after(1000)
    assert_equal(inv.list(0, "").records[1].state.value, 2)
    var reopened = inv.open(OpenRecordRequest("db-1", 0, 0, ""))
    var record = reopened.record.value().copy()
    assert_equal(record.approve_until_unix, now + 1000 + 600)
    assert_equal(record.state.value, 1)
    var entry = reopened.entry.value().copy()
    assert_equal(entry.action, "record_open")
    assert_equal(entry.node_id.value(), "db-1")
    assert_equal(entry.reason.value(), "until " + String(now + 1600))
    var after = _kept(inv, "db-1")
    for i in range(len(kept)):
        if kept[i].host_id == "db-1":
            assert_equal(after, String(kept[i]), "only the window changed")
    assert_false(before == after)

    # An open window moves, later or earlier, and an end can be asked for.
    var later = inv.open(_open_for("db-1", 3600))
    assert_equal(later.record.value().approve_until_unix, now + 1000 + 3600)
    var earlier = inv.open(OpenRecordRequest("db-1", now + 1000 + 30, 0, "  too long  "))
    assert_equal(earlier.record.value().approve_until_unix, now + 1030)
    assert_equal(earlier.entry.value().reason.value(), "until " + String(now + 1030) + "; too long")


# Proves: `OpenRecord` refuses what it must and changes nothing: no operator (`unauthorized`, `forbidden`), a host id outside its
# grammar, a reason with a control character, a host id no record holds, a window both ways, not after now, or past the most, a
# record that names no role (it has no window to open), and a record an approval used (`record_used`, whatever window it asks for).
# Catches: an open that writes before it refuses, or that reopens a used record.
def test_open_record_refuses_what_it_must_and_changes_nothing() raises:
    var inv = Inv()
    inv.with_window(600, 3600)
    var now = inv.start()
    _ = inv.add(add_of("db-1", strs("0c:c4:7a:00:00:02"), ""))
    _ = inv.add(add_of("mac-1", strs("0c:c4:7a:00:00:09"), "", role=""))
    _ = inv.add(add_of("used-1", strs("0c:c4:7a:00:00:03"), ""))
    use_record(inv, "used-1", "a" * 64, now)
    var before_state = inv.w.rig.c.core.ops.state().inventory.copy()
    var before = len(inv.w.audit())

    var anonymous = -1
    try:
        _ = open_record(inv.w.rig.c, inv.w.seams, inv.w.enrolled, inv.baselines, Caller.anonymous(), _open_for("db-1", 60))
    except refused:
        anonymous = refused.number
    assert_equal(anonymous, _E.ENROLLMENT_REFUSAL_UNAUTHORIZED)
    var ci = -1
    try:
        _ = open_record(inv.w.rig.c, inv.w.seams, inv.w.enrolled, inv.baselines, Caller.ci(), _open_for("db-1", 60))
    except refused:
        ci = refused.number
    assert_equal(ci, _E.ENROLLMENT_REFUSAL_FORBIDDEN)

    assert_equal(inv.open_refusal(_open_for("Not A Host!", 60)), _E.ENROLLMENT_REFUSAL_INVALID_HOST_ID, "a host id outside the grammar")
    assert_equal(inv.open_refusal(_open_for("", 60)), _E.ENROLLMENT_REFUSAL_INVALID_HOST_ID, "no host id")
    assert_equal(
        inv.open_refusal(OpenRecordRequest("db-1", 0, 60, "bad\x07")), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST, "a reason with a control character"
    )
    assert_equal(inv.open_refusal(_open_for("db-9", 60)), _E.ENROLLMENT_REFUSAL_NO_RECORD, "no such record")
    assert_equal(inv.open_refusal(OpenRecordRequest("db-1", now + 60, 60, "")), _E.ENROLLMENT_REFUSAL_INVALID_WINDOW, "both")
    assert_equal(inv.open_refusal(OpenRecordRequest("db-1", now, 0, "")), _E.ENROLLMENT_REFUSAL_INVALID_WINDOW, "an end that is now")
    assert_equal(
        inv.open_refusal(OpenRecordRequest("db-1", now + 3601, 0, "")), _E.ENROLLMENT_REFUSAL_INVALID_WINDOW, "an end past the most"
    )
    assert_equal(inv.open_refusal(_open_for("db-1", 3601)), _E.ENROLLMENT_REFUSAL_INVALID_WINDOW, "a length past the most")
    assert_equal(inv.open_refusal(_open_for("mac-1", 60)), _E.ENROLLMENT_REFUSAL_INVALID_WINDOW, "a record with no role")
    assert_equal(inv.open_refusal(_open_for("used-1", 60)), _E.ENROLLMENT_REFUSAL_RECORD_USED, "a used record")
    assert_equal(
        inv.open_refusal(OpenRecordRequest("used-1", 1, 60, "")), _E.ENROLLMENT_REFUSAL_RECORD_USED, "a used record and an impossible window"
    )
    var now_state = inv.w.rig.c.core.ops.state().inventory.copy()
    assert_equal(len(now_state), len(before_state))
    for i in range(len(now_state)):
        assert_equal(String(now_state[i]), String(before_state[i]))
    assert_equal(len(inv.w.audit()), before)


# Proves: `OpenRecord` writes nothing when the audit cannot be written (`audit_unavailable`): the window stands as it was.
# Catches: a window changed in memory by a call that answered it could not be audited.
def test_an_open_whose_audit_line_cannot_be_written_changes_nothing() raises:
    var inv = Inv()
    _ = inv.add(add_of("db-1", strs("0c:c4:7a:00:00:02"), ""))
    var before = _kept(inv, "db-1")
    inv.w.rig.fake.refuse(audit_failure())
    assert_equal(inv.open_refusal(_open_for("db-1", 60)), _E.ENROLLMENT_REFUSAL_AUDIT_UNAVAILABLE)
    inv.w.rig.fake.heal()
    assert_equal(_kept(inv, "db-1"), before)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
