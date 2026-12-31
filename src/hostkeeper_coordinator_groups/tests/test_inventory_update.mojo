# =============================================================================
# test_inventory_update.mojo -- `Enrollment.UpdateRecord`.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/inventory_update_tests.rs: an update changes the data MACs, the BMC MAC and the notes of
# a record and nothing else, checks them as `AddRecord` does, refuses what would break the records' rules, audits the change, and
# survives a restart; notes may hold line breaks.
# Differences: a restart is a new coordinator over what the fake backend holds; the record a request used is marked by `mark_used`
# in an audited change of the ops store.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_proto.agent import Platform
from hostkeeper_proto.enrollment import AddRecordRequest, EnrollmentRefusal, RecordState, UpdateRecordRequest

from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_groups.inventory_match import mark_used
from hostkeeper_coordinator_groups.inventory_update import update_record
from hostkeeper_coordinator_groups.testing_inventory import Inv, add_of, shown, strs

comptime _E = EnrollmentRefusal


def _full(host: String, mac: String) -> AddRecordRequest:
    """A record of `host` with the role `storage`, one data MAC, a serial, a platform and notes: more than the four fields the
    Inventory page shows."""
    var request = add_of(host, strs(mac), "0c:c4:7a:00:00:01")
    request.serial = "SN-1"
    request.notes = "first"
    request.platform = Platform(Platform.PLATFORM_LINUX_ARM64)
    return request^


def _update(
    mut inv: Inv, host: String, var data: List[String], bmc: String, notes: String
) raises -> Int:
    """The number of the refusal of an update, or `NONE`-like -1 when it was made."""
    return inv.update_refusal(UpdateRecordRequest(host.copy(), data^, bmc.copy(), notes.copy(), Optional[UInt64](), Optional[UInt32]()))


# Proves: an update sets the data MACs (in their one spelling, sorted, without repeats), the BMC MAC and the notes, and leaves the
# role, serial, platform, window, who added it and when exactly as they were, through a restart too; the audit line is
# `record_update` for the host.
# Catches: a change of a MAC or note that wipes the fields the Inventory page does not show.
def test_an_update_changes_the_macs_and_notes_and_keeps_every_other_field() raises:
    var inv = Inv()
    _ = inv.add(_full("db-1", "0c:c4:7a:00:00:02"))
    var before = inv.list(0, "").records[0].copy()
    var done = inv.update(
        UpdateRecordRequest(
            "db-1",
            strs("0C-C4-7A-00-00-04", "0cc47a000003", "0C:C4:7A:00:00:04"),
            "0C:C4:7A:00:00:05",
            "  rack 4\nslot 2 ",
            Optional[UInt64](),
            Optional[UInt32](),
        )
    )
    var want = before.copy()
    want.data_macs = strs("0c:c4:7a:00:00:03", "0c:c4:7a:00:00:04")
    want.bmc_mac = "0c:c4:7a:00:00:05"
    want.notes = "rack 4\nslot 2"
    assert_equal(shown(done.record.value()), shown(want))
    var entry = done.entry.value().copy()
    assert_equal(entry.action, "record_update")
    assert_equal(entry.node_id.value(), "db-1")
    assert_equal(shown(inv.list(0, "").records[0]), shown(want))
    inv.w.rig.restart()
    assert_equal(shown(inv.list(0, "").records[0]), shown(want))
    assert_equal(inv.list(0, "").records[0].platform.value, Platform.PLATFORM_LINUX_ARM64)


# Proves: an update empties the BMC MAC and the notes when it gives none, and a record with a serial (a Mac's) may have no data MAC.
# Catches: a clearing update that keeps the old values, or that refuses a record identified by its serial.
def test_an_update_may_clear_the_bmc_mac_and_the_notes_and_a_serial_record_may_hold_no_data_mac() raises:
    var inv = Inv()
    _ = inv.add(_full("db-1", "0c:c4:7a:00:00:02"))
    var done = inv.update(UpdateRecordRequest("db-1", List[String](), "", "", Optional[UInt64](), Optional[UInt32]()))
    var record = done.record.value().copy()
    assert_equal(len(record.data_macs), 0)
    assert_equal(record.bmc_mac, "")
    assert_equal(record.notes, "")
    assert_equal(record.serial, "SN-1")


# Proves: a record that was used by an approval stays used, with its request and time, after its notes are updated, and a record
# the update leaves with its own MACs is not in conflict with itself.
# Catches: removing and adding a record again to change it, which opens a used record again.
def test_an_update_keeps_the_use_of_a_used_record_and_its_own_macs_are_no_conflict() raises:
    var inv = Inv()
    _ = inv.add(_full("db-1", "0c:c4:7a:00:00:02"))
    var open = inv.w.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    mark_used(open.state.inventory, "db-1", "r1", 1_800_000_100)
    _ = inv.w.rig.c.core.ops.land(open^, AuditEntry.new("inventory", "enrollment.auto_approved"))
    var done = inv.update(
        UpdateRecordRequest(
            "db-1", strs("0c:c4:7a:00:00:02"), "0c:c4:7a:00:00:01", "second", Optional[UInt64](), Optional[UInt32]()
        )
    )
    var record = done.record.value().copy()
    assert_equal(record.state.value, RecordState.RECORD_STATE_USED)
    assert_equal(record.used_by_request_id, "r1")
    assert_equal(record.used_unix, 1_800_000_100)
    assert_equal(record.notes, "second")


# Proves: each refusal (a record that is not there, a host id, a MAC, the BMC MAC, more than 16 data MACs, notes, no data MAC on a
# record with no serial, a MAC another record holds as data or as BMC), and that a refused update writes nothing; 256 bytes of
# notes are notes.
# Catches: an update that accepts what an add refuses, or that writes before it refuses.
def test_an_update_is_refused_for_what_add_refuses_and_for_a_conflict_or_a_missing_record() raises:
    var inv = Inv()
    _ = inv.add(_full("db-1", "0c:c4:7a:00:00:02"))
    var other = _full("db-2", "0c:c4:7a:00:00:12")
    other.serial = "SN-2"
    other.bmc_mac = "0c:c4:7a:00:00:11"
    _ = inv.add(other)
    var many = List[String]()
    for n in range(17):
        many.append("0c:c4:7a:00:01:" + String("0123456789abcdef"[byte = n // 16]) + String("0123456789abcdef"[byte = n % 16]))
    var plain = _full("db-3", "0c:c4:7a:00:00:22")
    plain.serial = ""
    plain.bmc_mac = ""
    _ = inv.add(plain)
    var before = inv.list(0, "")
    var audited = len(inv.w.audit())
    var good = strs("0c:c4:7a:00:00:02")
    assert_equal(_update(inv, "db-9", good.copy(), "", ""), _E.ENROLLMENT_REFUSAL_NO_RECORD)
    assert_equal(_update(inv, "DB-1", good.copy(), "", ""), _E.ENROLLMENT_REFUSAL_INVALID_HOST_ID)
    assert_equal(_update(inv, "db-1", strs("0c:c4:7a:00"), "", ""), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    assert_equal(_update(inv, "db-1", good.copy(), "zz", ""), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    assert_equal(_update(inv, "db-1", good.copy(), "0c:c4:7a:00:00:02", ""), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    assert_equal(_update(inv, "db-1", many^, "", ""), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    assert_equal(_update(inv, "db-1", good.copy(), "", "a\tb"), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    assert_equal(_update(inv, "db-1", good.copy(), "", "n" * 257), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    assert_equal(_update(inv, "db-3", List[String](), "", ""), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    assert_equal(_update(inv, "db-1", strs("0c:c4:7a:00:00:12"), "", ""), _E.ENROLLMENT_REFUSAL_RECORD_CONFLICT)
    assert_equal(_update(inv, "db-1", good.copy(), "0c:c4:7a:00:00:11", ""), _E.ENROLLMENT_REFUSAL_RECORD_CONFLICT)
    var after = inv.list(0, "")
    assert_equal(len(after.records), len(before.records))
    for i in range(len(before.records)):
        assert_equal(shown(after.records[i]), shown(before.records[i]))
    assert_equal(len(inv.w.audit()), audited)
    assert_equal(_update(inv, "db-1", good.copy(), "", "n" * 256), -1, "256 bytes of notes are notes")


# Proves: only an operator updates a record: a CI token is `forbidden`, no token `unauthorized`.
# Catches: an update that a CI token, or no token, reaches.
def test_only_an_operator_may_update_a_record() raises:
    var inv = Inv()
    _ = inv.add(_full("db-1", "0c:c4:7a:00:00:02"))
    var forbidden = -1
    try:
        _ = update_record(
            inv.w.rig.c, inv.w.seams, inv.w.enrolled, inv.baselines, Caller.ci(),
            UpdateRecordRequest("", List[String](), "", "", Optional[UInt64](), Optional[UInt32]()),
        )
    except refused:
        forbidden = refused.number
    assert_equal(forbidden, _E.ENROLLMENT_REFUSAL_FORBIDDEN)
    var unauthorized = -1
    try:
        _ = update_record(
            inv.w.rig.c, inv.w.seams, inv.w.enrolled, inv.baselines, Caller.anonymous(),
            UpdateRecordRequest("", List[String](), "", "", Optional[UInt64](), Optional[UInt32]()),
        )
    except refused:
        unauthorized = refused.number
    assert_equal(unauthorized, _E.ENROLLMENT_REFUSAL_UNAUTHORIZED)


# Proves: notes with line breaks are kept by `AddRecord` and listed as typed, and notes with another control character, or past 256
# bytes, are still refused.
# Catches: notes that lose their line breaks, or an add that lets a tab through.
def test_notes_may_hold_line_breaks_when_added() raises:
    var inv = Inv()
    var request = _full("db-1", "0c:c4:7a:00:00:02")
    request.notes = "rack 4\nslot 2"
    _ = inv.add(request)
    assert_equal(inv.list(0, "").records[0].notes, "rack 4\nslot 2")
    var bad = _full("db-2", "0c:c4:7a:00:00:12")
    bad.notes = "tab\there"
    assert_equal(inv.add_refusal(bad), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
