# =============================================================================
# test_host_held.mojo -- what each record says the enrollment store holds for its host id.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/host_held_tests.rs: `Enrollment.ListRecords` and `Enrollment.AddRecord` say, for each
# record, what the enrollment store holds for its host id (no host, an approved host, a denied one or a retired one), read from the
# store by host id. It holds after a coordinator restart and for a host never heard from; a coordinator without enrollment says
# nothing (`HOST_HELD_UNSPECIFIED`); and a store that cannot be read is refused, never answered as "no host".
# Differences: the enrollment store is the fake, which holds what it is told (an approval is its `enroll`, a denial its
# `deny_host`, a retirement `Hosts.Retire` over it); the host whose deny file does not decode is the fake's `break_host`; the Rust
# test of the restart also reads `Hosts.List` (step H11), here the enrolled hosts the fake lists.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.enrollment import AddRecordRequest, EnrollmentRefusal, HostHeld, ListRecordsRequest
from hostkeeper_proto.operator import RetireRequest

from hostkeeper_coordinator_groups.hosts import retire_host
from hostkeeper_coordinator_groups.inventory_calls import add_record, list_records
from hostkeeper_coordinator_groups.seams import NoEnrollment
from hostkeeper_coordinator_groups.testing import FakeBaselines, caller
from hostkeeper_coordinator_groups.testing_inventory import Inv, add_of, strs

comptime _E = EnrollmentRefusal
comptime _H = HostHeld


def _held(mut inv: Inv) raises -> String:
    """Each record's host id, `enrolled` and `host_held`, every record on one page."""
    var all = inv.list(0, "")
    var text = String()
    for i in range(len(all.records)):
        text += all.records[i].host_id + "=" + String(all.records[i].enrolled) + "/" + String(all.records[i].host_held.value) + ";"
    return text^


def _retire(mut inv: Inv, host: String) raises:
    """`Hosts.Retire` of `host`, which holds no update, so its retirement is final at once."""
    var done = retire_host(
        inv.w.rig.c, inv.w.seams, inv.w.enrolled, caller(), RetireRequest(host.copy(), "decommissioned")
    )
    assert_false(done.update_in_flight)


# Proves: after a coordinator restart, `ListRecords` says `RETIRED` for the record of a host retired before it, `DENIED` for one
# denied whose retirement is not final, `APPROVED` for one approved and never heard from, and `NONE` only for the record no host id
# holds; each answer is the one given before the restart; and only the approved hosts are the enrollment's enrolled hosts after the
# restart, with no `enrolled` record (their claims match none).
# Catches: `host_held` read from the hosts heard from since start (the fleet), which after a restart would answer `NONE` for a
# retired, a denied and a silent approved host, so that a network install would be offered to each.
def test_list_records_says_what_the_store_holds_for_each_host_id_after_a_restart() raises:
    var inv = Inv()
    for n in range(5):
        _ = inv.add(add_of("db-" + String(n), strs("0c:c4:7a:00:00:" + String(n) + "2"), ""))
    inv.w.enrolled.enroll("db-1", "storage", "")
    inv.w.enrolled.enroll("db-2", "storage", "")
    inv.w.enrolled.enroll("db-3", "storage", "")
    _retire(inv, "db-3")
    inv.w.enrolled.enroll("db-4", "storage", "")
    assert_true(inv.w.enrolled.deny_host("db-4"))
    var want = String(
        "db-0=False/1;db-1=False/2;db-2=False/2;db-3=False/4;db-4=False/3;"
    )
    assert_equal(_held(inv), want, "before the restart")

    inv.w.rig.restart()
    # Hosts enrolled and not denied are listed though none was heard since the restart.
    var enrolled = inv.w.enrolled.enrolled_hosts()
    assert_equal(len(enrolled), 2)
    assert_equal(enrolled[0].node_id, "db-1")
    assert_equal(enrolled[1].node_id, "db-2")
    assert_equal(_held(inv), want, "after the restart")


# Proves: `AddRecord` answers `host_held` for the id it records: `RETIRED` for an id retired before the record existed, `APPROVED`
# for an id approved and never heard from, and `NONE` for an id no host holds; `ListRecords` then answers the same.
# Catches: `host_held` set only by `ListRecords`, so the add's answer says `UNSPECIFIED` and contradicts the next list.
def test_add_record_answers_what_the_store_holds_for_its_host_id() raises:
    var inv = Inv()
    inv.w.enrolled.enroll("db-1", "storage", "")
    _retire(inv, "db-1")
    inv.w.enrolled.enroll("db-2", "storage", "")
    var one = inv.add(add_of("db-1", strs("0c:c4:7a:00:00:12"), ""))
    var two = inv.add(add_of("db-2", strs("0c:c4:7a:00:00:22"), ""))
    var three = inv.add(add_of("db-3", strs("0c:c4:7a:00:00:32"), ""))
    assert_equal(one.record.value().host_held.value, _H.HOST_HELD_RETIRED)
    assert_equal(two.record.value().host_held.value, _H.HOST_HELD_APPROVED)
    assert_equal(three.record.value().host_held.value, _H.HOST_HELD_NONE)
    assert_equal(_held(inv), "db-1=False/4;db-2=False/2;db-3=False/1;")


# Proves: a coordinator without enrollment answers `host_held` `UNSPECIFIED` in `AddRecord` and `ListRecords`, never `NONE`.
# Catches: a coordinator that has no store to read saying that no host holds the id.
def test_without_enrollment_host_held_is_unspecified() raises:
    var inv = Inv()
    var none = NoEnrollment()
    var request = AddRecordRequest(
        "db-1", "", List[String](), "", "SN-1", "", 0, 0, add_of("x", List[String](), "").platform.copy(), ""
    )
    var added = add_record(inv.w.rig.c, inv.w.seams, none, inv.baselines, caller(), request)
    assert_equal(added.record.value().host_held.value, _H.HOST_HELD_UNSPECIFIED)
    var listed = list_records(inv.w.rig.c, none, inv.baselines, caller(), ListRecordsRequest(0, "", Optional[Bool]()))
    assert_equal(len(listed.records), 1)
    assert_equal(listed.records[0].host_held.value, _H.HOST_HELD_UNSPECIFIED)


# Proves: when the records of a record's host id cannot be read, `ListRecords` refuses `store_failed` for the page that holds the
# record, and answers the page before it, which does not; and `AddRecord` of that id refuses `store_failed` without writing the
# record.
# Catches: an unreadable deny row answered as `NONE` (a retired host's record would then look free), the whole inventory refused
# for one record a page does not show, and a record written whose answer is a refusal.
def test_an_unreadable_deny_file_refuses_the_page_of_its_record_and_its_add() raises:
    var inv = Inv()
    _ = inv.add(add_of("db-1", strs("0c:c4:7a:00:00:12"), ""))
    _ = inv.add(add_of("db-2", strs("0c:c4:7a:00:00:22"), ""))
    inv.w.enrolled.break_host("db-2")
    inv.w.enrolled.break_host("db-3")
    var first = inv.list(1, "")
    assert_equal(len(first.records), 1)
    assert_equal(first.records[0].host_id, "db-1")
    assert_equal(first.records[0].host_held.value, _H.HOST_HELD_NONE)
    assert_equal(first.next_page_token, "db-1")
    assert_equal(inv.list_refusal(1, "db-1"), _E.ENROLLMENT_REFUSAL_STORE_FAILED)
    assert_equal(inv.add_refusal(add_of("db-3", strs("0c:c4:7a:00:00:32"), "")), _E.ENROLLMENT_REFUSAL_STORE_FAILED)
    var hosts = inv.hosts_unchecked()
    for i in range(len(hosts)):
        assert_false(hosts[i] == "db-3", "nothing is written")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
