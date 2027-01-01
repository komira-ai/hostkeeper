# =============================================================================
# test_inventory_edges.mojo -- the refusals and absences at the edges of the inventory row.
# =============================================================================
#
# Ports no test of crates/hostkeeper-coordinator by name: it holds the branches of crates/hostkeeper-coordinator/src/inventory.rs,
# inventory_update.rs, inventory_enrolled.rs, hosts.rs and claims.rs that the tests of those files reach through the enrollment's
# approval and the HTTP layer (steps H10 and H11), as direct calls: a host id that is no host id, a store that cannot be read or
# written, a coordinator with no enrollment, and the order a match answers its records in.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.enrollment import (
    AddRecordResponse,
    EnrollmentRefusal,
    HostHeld,
    InventoryRecord as ProtoRecord,
    UpdateRecordRequest,
)
from hostkeeper_proto.operator import HostsRefusal, RetireRequest

from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.inventory import InventoryRecord

from hostkeeper_coordinator_groups.claims import Claims, is_universal_unicast
from hostkeeper_coordinator_groups.hosts import retire_host
from hostkeeper_coordinator_groups.inventory_calls import host_held, request_host_id
from hostkeeper_coordinator_groups.inventory_enrolled import record_approved
from hostkeeper_coordinator_groups.inventory_match import RecordIndex
from hostkeeper_coordinator_groups.seams import EnrolledHost, NoEnrollment
from hostkeeper_coordinator_groups.testing import FakeBaselines, FakeEnrolled, caller
from hostkeeper_coordinator_groups.testing_host_groups import NONE
from hostkeeper_coordinator_groups.testing_inventory import Inv, add_of, strs

comptime _E = EnrollmentRefusal
comptime DATA = "0c:c4:7a:00:00:02"


# Proves: a host id that is no host id holds nothing (`none`), a coordinator with no enrollment answers unspecified for any id, and
# the id of an enrolled host is read from the store.
# Catches: an id that cannot be a host's looked up in the store (a file name made of the request), and no-enrollment answered as none.
def test_host_held_answers_none_for_an_id_no_host_can_have() raises:
    var inv = Inv()
    assert_equal(host_held(inv.w.enrolled, "Not A Host!"), Int(HostHeld.HOST_HELD_NONE))
    assert_equal(host_held(NoEnrollment(), "Not A Host!"), Int(HostHeld.HOST_HELD_UNSPECIFIED))
    assert_equal(host_held(inv.w.enrolled, "db-1"), Int(HostHeld.HOST_HELD_NONE))


# Proves: the host id of an answer that holds no record is empty.
# Catches: an approval run for a made-up host id after an answer without a record.
def test_an_answer_without_a_record_names_no_host() raises:
    assert_equal(request_host_id(AddRecordResponse(Optional[ProtoRecord](), Optional[ProtoEntry]())), "")


# Proves: an approved host is recorded from its claims only when the coordinator has an enrollment, the id is a host id, and the
# store reads and holds the host; a host that is gone, or an id that cannot be a host's, is left without a record.
# Catches: a record written for a host the store does not hold (a ghost of a denied host), and a made-up id read in the store.
def test_a_host_that_is_not_there_to_record_is_left_without_a_record() raises:
    var inv = Inv()
    assert_false(record_approved(inv.w.rig.c, NoEnrollment(), "db-1"))
    assert_false(record_approved(inv.w.rig.c, inv.w.enrolled, "Not A Host!"))
    assert_false(record_approved(inv.w.rig.c, inv.w.enrolled, "db-1"))
    assert_equal(len(inv.list(0, "").records), 0)


# Proves: a MAC that cannot be read as one is no universally administered address, and the address of a maker is.
# Catches: an unparsable claim taken for a maker's address, which the record would then be written with.
def test_a_text_that_is_no_mac_is_not_universal() raises:
    assert_false(is_universal_unicast("not a mac"))
    assert_false(is_universal_unicast("02:42:ac:11:00:02"))
    assert_true(is_universal_unicast(DATA))


# Proves: a coordinator with no enrollment refuses to deny a host (the refusal says there is none, and that it is not a failure of
# the store), retires and approves nothing, and has no baselines to give a record.
# Catches: a coordinator without enrollment that answers a deny as done.
def test_a_coordinator_with_no_enrollment_holds_and_denies_nothing() raises:
    var none = NoEnrollment()
    var said = String()
    try:
        _ = none.deny_host("db-1")
    except e:
        said = String(e)
    assert_equal(said, "there is no enrollment")
    none.retire("db-1")
    none.approve_matching("db-1", List[InventoryRecord]())
    assert_equal(none.held("db-1"), Int(HostHeld.HOST_HELD_UNSPECIFIED))


# Proves: the enrollment fake refuses to move a host it does not hold, and the baselines fake answers 0 and 0 for a host with no
# memory and keeps none for a host given 0 and 0.
# Catches: a fake that invents a host or a memory, which would make the tests of the callers pass over nothing.
def test_the_fakes_hold_nothing_they_were_not_given() raises:
    var held = FakeEnrolled()
    var said = String()
    try:
        _ = held.set_membership("db-1", "lab", Optional[String]())
    except e:
        said = String(e)
    assert_equal(said, "the host is not enrolled")
    var baselines = FakeBaselines()
    assert_equal(baselines.memory_of("db-1").bytes, 0)
    baselines.set_installed_memory("db-1", 0, 0)
    assert_equal(len(baselines.installed_memories()), 0)


# Proves: a claim that matches two records answers them in the order of the records, not in the order of the MACs claimed.
# Catches: a match answered in an order that changes with the MACs a host lists first, which would pick a different record to
# refuse for the same request.
def test_a_claim_matching_two_records_answers_them_in_record_order() raises:
    var inv = Inv()
    _ = inv.add(add_of("a-1", strs("0c:c4:7a:00:00:12"), ""))
    _ = inv.add(add_of("z-1", strs("0c:c4:7a:00:00:11"), ""))
    var index = RecordIndex(inv.w.rig.c.core.ops.state().inventory.copy())
    var found = index.matching(Claims(strs("0c:c4:7a:00:00:11", "0c:c4:7a:00:00:12"), ""))
    assert_equal(len(found), 2)
    assert_true(found[0] < found[1])


# Proves: an update the store cannot write is refused `store_failed` and leaves the record as it was.
# Catches: an update answered as done after the store refused it.
def test_an_update_the_store_cannot_write_is_store_failed() raises:
    var inv = Inv()
    _ = inv.add(add_of("db-1", strs(DATA), ""))
    inv.w.rig.fake.refuse(store_failure())
    var update = UpdateRecordRequest(
        "db-1", strs(DATA, "0c:c4:7a:00:00:03"), "", "new notes", Optional[UInt64](), Optional[UInt32]()
    )
    assert_equal(inv.update_refusal(update), Int(_E.ENROLLMENT_REFUSAL_STORE_FAILED))
    inv.w.rig.fake.heal()
    assert_equal(inv.list(0, "").records[0].notes, "")


# Proves: asking again to retire a host already denied, while the audit log cannot be read, is refused `store_failed` (the log is
# what says whether the retirement was audited), and once it reads again the repeat is answered with no second entry.
# Catches: a repeat that audits the retirement a second time because the log could not be read.
def test_a_repeated_retirement_whose_audit_cannot_be_read_is_store_failed() raises:
    var inv = Inv()
    inv.w.enroll("s1")
    var first = retire_host(inv.w.rig.c, inv.w.seams, inv.w.enrolled, caller(), RetireRequest("s1", "lost"))
    assert_true(Bool(first.entry))
    inv.w.rig.fake.refuse_reads(store_failure())
    var number = NONE
    try:
        _ = retire_host(inv.w.rig.c, inv.w.seams, inv.w.enrolled, caller(), RetireRequest("s1", "lost"))
    except e:
        number = e.number
    assert_equal(number, Int(HostsRefusal.HOSTS_REFUSAL_STORE_FAILED))
    inv.w.rig.fake.heal()
    var again = retire_host(inv.w.rig.c, inv.w.seams, inv.w.enrolled, caller(), RetireRequest("s1", "lost"))
    assert_false(Bool(again.entry))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
