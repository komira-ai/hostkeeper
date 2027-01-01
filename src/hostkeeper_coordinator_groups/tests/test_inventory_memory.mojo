# =============================================================================
# test_inventory_memory.mojo -- the memory an inventory record says is installed.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/inventory_memory_tests.rs: what `Enrollment.UpdateRecord` takes of the memory (both
# fields or neither, 0 exactly when the other is), the audit line that names it, and the records every `Enrollment` call answers it
# with (list, add, update, open), and what is answered when the baseline store's reads fail and when its writes fail.
# Differences: the baseline store is the `Baselines` seam (step H12), here the fake that holds the memory in memory with the
# switches `fail_reads` and `fail_writes` (the Rust `FlakyBaselines`); the warning the failed read logs is not asserted (a log is
# no behaviour of the call).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.enrollment import EnrollmentRefusal, OpenRecordRequest, UpdateRecordRequest

from hostkeeper_coordinator_groups.inventory_memory import describe, memory_of
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused
from hostkeeper_coordinator_groups.testing_host_groups import NONE
from hostkeeper_coordinator_groups.testing_inventory import Inv, add_of, shown, strs

comptime _E = EnrollmentRefusal
comptime BYTES: UInt64 = 274_877_906_944
"""256 GiB, the memory of 16 modules of 16 GiB."""
comptime MAC = "0c:c4:7a:00:00:02"


def _update_of(host: String, mac: String, bytes: Optional[UInt64], modules: Optional[UInt32]) -> UpdateRecordRequest:
    """An update of `host` that keeps its MAC `mac` and gives the memory `bytes` and `modules`."""
    return UpdateRecordRequest(host.copy(), strs(mac), "", "", bytes.copy(), modules.copy())



def _listed(mut inv: Inv) raises -> String:
    """The records of `Enrollment.ListRecords` by host id, the memory each says."""
    var all = inv.list(0, "")
    var text = String()
    for i in range(len(all.records)):
        text += all.records[i].host_id + "=" + String(all.records[i].installed_memory_bytes) + "/" + String(
            all.records[i].memory_modules
        ) + ";"
    return text^


def _held(inv: Inv, host: String) -> String:
    """The installed memory the coordinator holds of `host` in its baselines: bytes and modules, 0 and 0 when it holds none."""
    var memory = inv.baselines.memory_of(host)
    return String(memory.bytes) + "/" + String(memory.modules)


def _gives(request: UpdateRecordRequest) -> String:
    """What `memory_of` says of `request`: `none`, `bytes/modules`, or `refused`."""
    try:
        var given = memory_of(request)
        if not given.given:
            return String("none")
        return String(given.bytes) + "/" + String(given.modules)
    except refused:
        return String("refused ", refused.number)


# Proves: a request gives no memory when it gives neither field, both when it gives both with bytes that are 0 exactly when its
# modules are (0 and 0 clears), and is refused for one field alone or for 0 bytes with modules or bytes with 0 modules.
# Catches: a memory half set, which would leave a host judged against 16 modules of no size.
def test_a_request_gives_both_fields_of_the_memory_or_neither() raises:
    assert_equal(_gives(_update_of("db-1", MAC, Optional[UInt64](), Optional[UInt32]())), "none")
    assert_equal(_gives(_update_of("db-1", MAC, Optional[UInt64](BYTES), Optional[UInt32](16))), String(BYTES) + "/16")
    assert_equal(_gives(_update_of("db-1", MAC, Optional[UInt64](0), Optional[UInt32](0))), "0/0")
    var refused = String("refused ", _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    assert_equal(_gives(_update_of("db-1", MAC, Optional[UInt64](BYTES), Optional[UInt32]())), refused)
    assert_equal(_gives(_update_of("db-1", MAC, Optional[UInt64](), Optional[UInt32](16))), refused)
    assert_equal(_gives(_update_of("db-1", MAC, Optional[UInt64](0), Optional[UInt32](16))), refused)
    assert_equal(_gives(_update_of("db-1", MAC, Optional[UInt64](BYTES), Optional[UInt32](0))), refused)
    assert_equal(_gives(_update_of("db-1", MAC, Optional[UInt64](0), Optional[UInt32]())), refused)
    assert_equal(_gives(_update_of("db-1", MAC, Optional[UInt64](), Optional[UInt32](0))), refused)


# Proves: the audit line names the memory an update set, in bytes and modules, and says cleared when it set none.
# Catches: an audit line that leaves the memory out.
def test_the_audit_line_names_the_memory_set_or_cleared() raises:
    assert_equal(describe(BYTES, 16), "installed memory 274877906944 bytes in 16 modules")
    assert_equal(describe(0, 0), "installed memory cleared")


# Proves: an update that gives the memory sets it, and the record it answers, `ListRecords`, and the coordinator's own reading of
# the host's installed memory all say it, with the audit line of the update naming it; an update that gives none leaves it as it
# was; an update of 0 and 0 clears it; and a record of another host says none throughout.
# Catches: a memory the inventory takes and never says again, one an update of the MACs wipes, and one a record answers for
# another host.
def test_an_update_sets_keeps_and_clears_the_installed_memory() raises:
    var inv = Inv()
    _ = inv.add(add_of("db-1", strs(MAC), ""))
    _ = inv.add(add_of("db-2", strs("0c:c4:7a:00:00:03"), ""))

    var done = inv.update(_update_of("db-1", MAC, Optional[UInt64](BYTES), Optional[UInt32](16)))
    assert_equal(done.record.value().installed_memory_bytes, BYTES)
    assert_equal(done.record.value().memory_modules, 16)
    var reason = done.entry.value().reason.value()
    assert_true(reason.endswith("; installed memory 274877906944 bytes in 16 modules"), reason)
    assert_equal(_held(inv, "db-1"), String(BYTES) + "/16")
    assert_equal(_listed(inv), "db-1=" + String(BYTES) + "/16;db-2=0/0;")

    var kept = inv.update(_update_of("db-1", MAC, Optional[UInt64](), Optional[UInt32]()))
    assert_equal(kept.record.value().installed_memory_bytes, BYTES)
    assert_equal(kept.record.value().memory_modules, 16)
    assert_false("installed memory" in kept.entry.value().reason.value())

    var cleared = inv.update(_update_of("db-1", MAC, Optional[UInt64](0), Optional[UInt32](0)))
    assert_equal(cleared.record.value().installed_memory_bytes, 0)
    assert_equal(cleared.record.value().memory_modules, 0)
    assert_true(cleared.entry.value().reason.value().endswith("; installed memory cleared"))
    assert_equal(_held(inv, "db-1"), "0/0")
    assert_equal(_listed(inv), "db-1=0/0;db-2=0/0;")


# Proves: `AddRecord` and `OpenRecord` answer the record with the memory the coordinator holds of its host, as `UpdateRecord` and
# `ListRecords` do: a record added for a host whose memory was set before it (a record removed and added again) says it at once,
# and so does the record an open answers.
# Catches: two of the four answers of a record left with the zeros the record had before it could hold memory.
def test_add_and_open_answer_the_memory_the_host_holds() raises:
    var inv = Inv()
    inv.baselines.set_installed_memory("db-1", BYTES, 16)
    var added = inv.add(add_of("db-1", strs(MAC), ""))
    assert_equal(added.record.value().installed_memory_bytes, BYTES)
    assert_equal(added.record.value().memory_modules, 16)
    var opened = inv.open(OpenRecordRequest("db-1", 0, 60, ""))
    assert_equal(opened.record.value().installed_memory_bytes, BYTES)
    assert_equal(opened.record.value().memory_modules, 16)


# Proves: a memory that breaks its rule (one field alone, 0 with a count, a count with 0) is `invalid_request` and changes nothing:
# the record, the audit and the memory stay as they were, even when the MACs and notes of the same request are good and new.
# Catches: the MACs of a refused update kept, or the memory half set before the refusal.
def test_an_update_with_an_unsound_memory_changes_nothing() raises:
    var inv = Inv()
    _ = inv.add(add_of("db-1", strs(MAC), ""))
    inv.baselines.set_installed_memory("db-1", BYTES, 16)
    var audited = len(inv.w.audit())
    var cases = List[Tuple[Optional[UInt64], Optional[UInt32]]]()
    cases.append((Optional[UInt64](BYTES), Optional[UInt32]()))
    cases.append((Optional[UInt64](), Optional[UInt32](8)))
    cases.append((Optional[UInt64](0), Optional[UInt32](8)))
    for i in range(len(cases)):
        var request = _update_of("db-1", "0c:c4:7a:00:00:09", cases[i][0], cases[i][1])
        request.notes = "moved"
        assert_equal(inv.update_refusal(request), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST, String(i))
    assert_equal(len(inv.w.audit()), audited)
    assert_equal(_held(inv, "db-1"), String(BYTES) + "/16")
    var records = inv.list(0, "").records.copy()
    assert_equal(len(records[0].data_macs), 1)
    assert_equal(records[0].data_macs[0], MAC)
    assert_equal(records[0].notes, "")


# Proves: a baseline store that cannot be read gives the records no memory instead of refusing the list; the memory is back once
# the store reads again.
# Catches: `Enrollment.ListRecords` refused because the baselines could not be read, which would hide the inventory behind the
# capacity judge's table.
def test_records_say_no_memory_while_the_baselines_cannot_be_read() raises:
    var inv = Inv()
    _ = inv.add(add_of("db-1", strs(MAC), ""))
    inv.baselines.set_installed_memory("db-1", BYTES, 16)
    inv.baselines.fail_reads(True)
    assert_equal(_listed(inv), "db-1=0/0;")
    inv.baselines.fail_reads(False)
    assert_equal(_listed(inv), "db-1=" + String(BYTES) + "/16;")


# Proves: when the memory cannot be written, the update is `store_failed`, and the record's change (its notes, its audit entry)
# stands, as the proto says of a call that could not finish.
# Catches: a memory that fails to be kept answered as done, and a record change rolled back halfway.
def test_a_memory_that_cannot_be_kept_is_store_failed_with_the_record_changed() raises:
    var inv = Inv()
    _ = inv.add(add_of("db-1", strs(MAC), ""))
    inv.baselines.fail_writes(True)
    var request = _update_of("db-1", MAC, Optional[UInt64](BYTES), Optional[UInt32](16))
    request.notes = "rack 4"
    assert_equal(inv.update_refusal(request), _E.ENROLLMENT_REFUSAL_STORE_FAILED)
    var records = inv.list(0, "").records.copy()
    assert_equal(records[0].notes, "rack 4")
    assert_equal(records[0].installed_memory_bytes, 0)
    assert_equal(records[0].memory_modules, 0)
    var audit = inv.w.audit()
    assert_equal(audit[len(audit) - 1].action, "record_update")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
