# =============================================================================
# test_inventory_window.mojo -- the approval window of an inventory record, as `AddRecord` opens it.
# =============================================================================
#
# Ports, of crates/hostkeeper-coordinator/src/inventory_window_tests.rs, the tests of how `Enrollment.AddRecord` opens the window
# of a record, of the limits `--record-approve-for` and `--record-approve-max` set, and of the state `Enrollment.ListRecords` shows
# (open, closed, used): `a_role_record_is_added_with_the_default_window_and_a_roleless_one_with_none`,
# `an_add_names_its_window_by_end_or_length_within_the_most`, `the_limits_are_the_coordinators` and
# `the_list_shows_open_closed_and_used`. The tests of `OpenRecord` are in test_inventory_open.mojo and the two matching tests in
# test_inventory_matching.mojo. Not ported: `the_ops_file_reads_a_record_without_the_new_keys_and_writes_them_only_when_set`
# (the ops file is the store's, and its tests are in its package).
# Differences: the time is the rig's clock (the rig starts at 2000 s after the origin of its wall clock), so the ends are counted
# from the time the rig started where the Rust counts from a fixed time; the approval's use of a record is `mark_used` in an
# audited change of the ops store.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.inventory_window import (
    DEFAULT_APPROVE_FOR_SECS,
    DEFAULT_APPROVE_MAX_SECS,
    RecordWindow,
    WindowAboveMax,
)

from hostkeeper_proto.enrollment import AddRecordRequest, EnrollmentRefusal, RecordState

from hostkeeper_coordinator_groups.testing_host_groups import NONE
from hostkeeper_coordinator_groups.testing_inventory import Inv, add_of, strs, use_record

comptime _E = EnrollmentRefusal
comptime _R = RecordState


def _state_of(mut inv: Inv, host: String) raises -> Int:
    var all = inv.list(0, "")
    for i in range(len(all.records)):
        if all.records[i].host_id == host:
            return all.records[i].state.value
    return -1


# Proves: a record that names a role is added with a window of the coordinator's default length from now, and one that names none
# with no window; the state each shows is open while the time is before the window's end and closed from it on; and the audit line
# of the add says the end of the window.
# Catches: a window that is not the default, a record with no role given one, or a state that does not follow the clock.
def test_a_role_record_is_added_with_the_default_window_and_a_roleless_one_with_none() raises:
    var inv = Inv()
    inv.with_window(600, 3600)
    var now = inv.start()
    var added = inv.add(add_of("db-1", strs("0c:c4:7a:00:00:02"), ""))
    var serial = add_of("mac-1", List[String](), "", role="")
    serial.serial = "C02X1"
    var mac = inv.add(serial)
    var role_serial = add_of("mac-2", List[String](), "", role="build")
    role_serial.serial = "C02X2"
    var mac_role = inv.add(role_serial)

    var db = added.record.value().copy()
    assert_equal(db.approve_until_unix, now + 600)
    assert_equal(db.state.value, _R.RECORD_STATE_OPEN)
    assert_equal(
        added.entry.value().reason.value(), "role storage; data 0c:c4:7a:00:00:02; approve until " + String(now + 600)
    )
    var none = mac.record.value().copy()
    assert_equal(none.approve_until_unix, 0)
    assert_equal(none.state.value, _R.RECORD_STATE_CLOSED)
    assert_equal(mac.entry.value().reason.value(), "serial C02X1")
    assert_equal(mac_role.record.value().approve_until_unix, now + 600)

    inv.after(599)
    assert_equal(_state_of(inv, "db-1"), _R.RECORD_STATE_OPEN)
    inv.after(600)
    var all = inv.list(0, "")
    assert_equal(all.records[0].state.value, _R.RECORD_STATE_CLOSED)
    assert_equal(all.records[0].approve_until_unix, now + 600)
    assert_equal(_state_of(inv, "mac-1"), _R.RECORD_STATE_CLOSED)


def _with(host: String, until: UInt64, secs: UInt64, role: String) -> AddRecordRequest:
    var request = add_of(host, strs("0c:c4:7a:00:00:02"), "", role=role)
    request.approve_until_unix = until
    request.approve_for_secs = secs
    return request^


# Proves: the window an add asks for is its end or its length, never both, after now, and no longer than the coordinator's most;
# an add that asks for a window for a record with no role is refused too. Each refusal is `invalid_window` and changes nothing; the
# longest allowed window and the shortest are taken as asked.
# Catches: a window outside the limits taken, or a refusal that writes.
def test_an_add_names_its_window_by_end_or_length_within_the_most() raises:
    var inv = Inv()
    inv.with_window(600, 3600)
    var now = inv.start()
    var before = len(inv.w.audit())
    var refused = _E.ENROLLMENT_REFUSAL_INVALID_WINDOW
    assert_equal(inv.add_refusal(_with("a-1", now + 60, 60, "storage")), refused, "both")
    assert_equal(inv.add_refusal(_with("a-2", now, 0, "storage")), refused, "an end that is now")
    assert_equal(inv.add_refusal(_with("a-3", now - 1, 0, "storage")), refused, "an end before now")
    assert_equal(inv.add_refusal(_with("a-4", now + 3601, 0, "storage")), refused, "an end past the most")
    assert_equal(inv.add_refusal(_with("a-5", 0, 3601, "storage")), refused, "a length past the most")
    assert_equal(inv.add_refusal(_with("a-6", now + 60, 0, "")), refused, "an end for no role")
    assert_equal(inv.add_refusal(_with("a-7", 0, 60, "")), refused, "a length for no role")
    assert_equal(inv.add_refusal(_with("a-8", now + 60, 60, "")), refused, "both for no role")
    assert_equal(len(inv.w.audit()), before)
    assert_equal(len(inv.w.rig.c.core.ops.state().inventory), 0)

    var asks = List[UInt64]()
    var secs = List[UInt64]()
    var ends = List[UInt64]()
    asks.append(now + 3600)
    secs.append(0)
    ends.append(now + 3600)
    asks.append(now + 1)
    secs.append(0)
    ends.append(now + 1)
    asks.append(0)
    secs.append(3600)
    ends.append(now + 3600)
    asks.append(0)
    secs.append(1)
    ends.append(now + 1)
    for n in range(4):
        var request = _with("b-" + String(n + 1), asks[n], secs[n], "storage")
        request.data_macs = strs("0c:c4:7a:00:01:0" + String(n))
        var added = inv.add(request)
        assert_equal(added.record.value().approve_until_unix, ends[n], "b-" + String(n + 1))


# Proves: the limits are the coordinator's: the same end or length that one allows another refuses, and the defaults are 24 hours
# and 7 days; a window whose default is above its most is refused when it is made, naming the two flags.
# Catches: limits that are the same for every coordinator.
def test_the_limits_are_the_coordinators() raises:
    var default = RecordWindow()
    assert_equal(default.for_secs(), DEFAULT_APPROVE_FOR_SECS)
    assert_equal(default.max_secs(), DEFAULT_APPROVE_MAX_SECS)
    assert_equal(DEFAULT_APPROVE_FOR_SECS, 86_400)
    assert_equal(DEFAULT_APPROVE_MAX_SECS, 7 * 86_400)
    var inv = Inv()
    var week = add_of("db-1", strs("0c:c4:7a:00:00:02"), "")
    week.approve_for_secs = DEFAULT_APPROVE_MAX_SECS
    _ = inv.add(week)
    var longer = add_of("db-2", strs("0c:c4:7a:00:00:03"), "")
    longer.approve_for_secs = DEFAULT_APPROVE_MAX_SECS + 1
    assert_equal(inv.add_refusal(longer), _E.ENROLLMENT_REFUSAL_INVALID_WINDOW)
    assert_true(inv.w.rig.c.core.ops.record_window() == default)

    assert_equal(RecordWindow.new(60, 60).for_secs(), 60)
    var above = Optional[WindowAboveMax]()
    try:
        _ = RecordWindow.new(61, 60)
    except why:
        above = Optional[WindowAboveMax](why)
    assert_true(above.value() == WindowAboveMax(61, 60))
    var text = String(above.value())
    assert_true("--record-approve-for" in text and "--record-approve-max" in text, text)


# Proves: the list shows where each record's window stands at the time of the call: open before its end, closed from it on and for
# a record with none, and used, with the request and the time, whatever its window.
# Catches: a state taken at the time the record was added, or a used record shown closed once its window ends.
def test_the_list_shows_open_closed_and_used() raises:
    var inv = Inv()
    inv.with_window(600, 3600)
    var now = inv.start()
    _ = inv.add(add_of("a-open", strs("0c:c4:7a:00:00:01"), ""))
    var short = add_of("b-short", strs("0c:c4:7a:00:00:02"), "")
    short.approve_for_secs = 10
    _ = inv.add(short)
    _ = inv.add(add_of("c-none", strs("0c:c4:7a:00:00:03"), "", role=""))
    _ = inv.add(add_of("d-used", strs("0c:c4:7a:00:00:04"), ""))
    var request = "b" * 64
    use_record(inv, "d-used", request, now + 5)
    inv.after(20)

    var all = inv.list(0, "").records.copy()
    assert_equal(len(all), 4)
    assert_equal(all[0].host_id, "a-open")
    assert_equal(all[0].state.value, _R.RECORD_STATE_OPEN)
    assert_equal(all[0].approve_until_unix, now + 600)
    assert_equal(all[1].state.value, _R.RECORD_STATE_CLOSED)
    assert_equal(all[1].approve_until_unix, now + 10)
    assert_equal(all[2].state.value, _R.RECORD_STATE_CLOSED)
    assert_equal(all[2].approve_until_unix, 0)
    assert_equal(all[3].state.value, _R.RECORD_STATE_USED)
    assert_equal(all[3].approve_until_unix, now + 600)
    assert_equal(all[3].used_by_request_id, request)
    assert_equal(all[3].used_unix, now + 5)
    for i in range(3):
        assert_equal(all[i].used_by_request_id, "")
        assert_equal(all[i].used_unix, 0)
    inv.after(10_000)
    assert_equal(_state_of(inv, "d-used"), _R.RECORD_STATE_USED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
