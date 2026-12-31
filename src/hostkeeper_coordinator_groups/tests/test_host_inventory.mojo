# =============================================================================
# test_host_inventory.mojo -- a host joined to its host-inventory record.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/host_inventory_tests.rs: `Enrollment.ListRecords` marks each record a host is enrolled
# against and filters by it; `Enrollment.AddRecord` answers a record an enrolled host already matches as enrolled; the host's own
# answer carries the record its claims match (`show_inventory`) and when it was approved; the index answers what `match_claims`
# answers.
# Differences: the hosts are the enrollment's fake with their claims and approval times set where the Rust approves them through
# the enrollment store; `Hosts.Get` and `Hosts.List` (step H11) are `show_inventory` over a blank `Hosts` answer; the denied host
# is the fake's, and the unreadable store is the fake's broken reads (the Rust removes a request file).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.inventory import InventoryRecord

from hostkeeper_proto.enrollment import EnrollmentRefusal, ListRecordsRequest

from hostkeeper_coordinator_groups.claims import Claims
from hostkeeper_coordinator_groups.inventory_calls import list_records, show_inventory
from hostkeeper_coordinator_groups.inventory_match import InventoryMatch, RecordIndex, match_claims
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import NONE
from hostkeeper_coordinator_groups.testing_inventory import (
    Inv,
    add_of,
    blank_host,
    enrolled_by,
    linux,
    record,
    strs,
)

comptime _E = EnrollmentRefusal
comptime DB1_BMC = "0c:c4:7a:00:00:01"
comptime DB1_SERIAL = "SN-1"
comptime DB2_DATA = "0c:c4:7a:00:00:12"
comptime DB3_DATA = "0c:c4:7a:00:00:22"
comptime DB4_DATA = "0c:c4:7a:00:00:42"
comptime DB5_DATA = "0c:c4:7a:00:00:52"
comptime WEB9_DATA = "0c:c4:7a:00:00:92"
comptime NOW: UInt64 = 1_800_000_000
comptime DB1_APPROVED: UInt64 = NOW + 4_321
comptime WEB9_APPROVED: UInt64 = NOW + 5_000
comptime AMB1_APPROVED: UInt64 = NOW + 6_000


def _db1_data() -> List[String]:
    return strs("0c:c4:7a:00:00:02", "0c:c4:7a:00:00:03")


def _records(mut inv: Inv, host: String, var data: List[String], bmc: String, serial: String) raises -> Bool:
    """Records `host` as the operator would, and answers whether the record is said enrolled."""
    var request = add_of(host, data^, bmc, role="")
    request.serial = serial
    return inv.add(request).record.value().enrolled


def _seeded() raises -> Inv:
    """The records `db-1` to `db-5`; `db-1` enrolled by MAC, `web-9` enrolled matching no record, and `amb-1` enrolled matching
    both `db-4` and `db-5`."""
    var inv = Inv()
    _ = _records(inv, "db-1", _db1_data(), DB1_BMC, DB1_SERIAL)
    _ = _records(inv, "db-2", strs(DB2_DATA), "0c:c4:7a:00:00:11", "SN-2")
    _ = _records(inv, "db-3", strs(DB3_DATA), "", "")
    _ = _records(inv, "db-4", strs(DB4_DATA), "", "")
    _ = _records(inv, "db-5", strs(DB5_DATA), "", "")
    inv.w.enrolled.enroll_host(enrolled_by("db-1", linux(strs("192.0.2.10", "0c:c4:7a:00:00:03"), DB1_BMC), DB1_APPROVED))
    inv.w.enrolled.enroll_host(enrolled_by("web-9", linux(strs(WEB9_DATA), ""), WEB9_APPROVED))
    inv.w.enrolled.enroll_host(enrolled_by("amb-1", linux(strs(DB4_DATA, DB5_DATA), ""), AMB1_APPROVED))
    return inv^


def _marks(mut inv: Inv, enrolled: Optional[Bool]) raises -> String:
    """Each listed record's host id and `enrolled`, with `enrolled` asked for."""
    var all = list_records(
        inv.w.rig.c, inv.w.enrolled, inv.baselines, caller(), ListRecordsRequest(0, "", enrolled)
    )
    var text = String()
    for i in range(len(all.records)):
        text += all.records[i].host_id + "=" + String(all.records[i].enrolled) + ";"
    return text^


def _inventory_of(mut inv: Inv, host: String) raises -> String:
    """What the host inventory says of the host `host`: its record id, data MACs, BMC MAC, serial and approval time."""
    var shown = blank_host(host)
    var enrolled = inv.w.enrolled.enrolled_host(host)
    var records = inv.w.rig.c.core.ops.state().inventory.copy()
    show_inventory(shown, enrolled, RecordIndex(records))
    var text = shown.inventory_record_id + "|"
    for i in range(len(shown.data_macs)):
        text += shown.data_macs[i] + ","
    return text + "|" + shown.bmc_mac + "|" + shown.serial + "|" + String(shown.enrolled_unix)


# Proves: a host enrolled by one of its record's data MACs answers that record's host id, every data MAC of it (not only the one
# it matched by), its BMC MAC and serial, and the time its approval was made; a host whose claims match no record, or two records,
# answers with every record field empty and its approval time; a host not enrolled answers none of it.
# Catches: the fields left unset, filled from the host's claims instead of the record, the time taken from another host, an
# ambiguous match resolved to one of its records, and a host without a record refused.
def test_a_host_answers_the_record_it_enrolled_against_and_when() raises:
    var inv = _seeded()
    assert_equal(
        _inventory_of(inv, "db-1"),
        "db-1|0c:c4:7a:00:00:02,0c:c4:7a:00:00:03,|" + DB1_BMC + "|" + DB1_SERIAL + "|" + String(DB1_APPROVED),
    )
    assert_equal(_inventory_of(inv, "web-9"), "|||" + "|" + String(WEB9_APPROVED))
    assert_equal(_inventory_of(inv, "amb-1"), "|||" + "|" + String(AMB1_APPROVED))
    assert_equal(_inventory_of(inv, "stranger"), "|||" + "|0")
    var shown = blank_host("db-1")
    show_inventory(shown, inv.w.enrolled.enrolled_host("db-1"), RecordIndex(inv.w.rig.c.core.ops.state().inventory.copy()))
    assert_false(Bool(shown.first_heartbeat_unix))


# Proves: `ListRecords` marks only the record a host enrolled against; `enrolled` unset lists every record with its mark, `true`
# only the enrolled one, `false` only the others (records an ambiguous host claims included); the filter pages by host id over the
# records it keeps.
# Catches: a mark on a record no host matched (by an ambiguous claim above all), the filter ignored or inverted, and a page token
# that counts the records the filter left out.
def test_list_records_marks_and_filters_the_enrolled_records() raises:
    var inv = _seeded()
    assert_equal(_marks(inv, Optional[Bool]()), "db-1=True;db-2=False;db-3=False;db-4=False;db-5=False;")
    assert_equal(_marks(inv, Optional[Bool](True)), "db-1=True;")
    assert_equal(_marks(inv, Optional[Bool](False)), "db-2=False;db-3=False;db-4=False;db-5=False;")
    var first = list_records(inv.w.rig.c, inv.w.enrolled, inv.baselines, caller(), ListRecordsRequest(3, "", Optional[Bool](False)))
    assert_equal(len(first.records), 3)
    assert_equal(first.records[0].host_id, "db-2")
    assert_equal(first.records[2].host_id, "db-4")
    assert_equal(first.next_page_token, "db-4")
    var second = list_records(
        inv.w.rig.c, inv.w.enrolled, inv.baselines, caller(), ListRecordsRequest(3, "db-4", Optional[Bool](False))
    )
    assert_equal(len(second.records), 1)
    assert_equal(second.records[0].host_id, "db-5")
    assert_equal(second.next_page_token, "")
    var only = list_records(inv.w.rig.c, inv.w.enrolled, inv.baselines, caller(), ListRecordsRequest(1, "", Optional[Bool](True)))
    assert_equal(len(only.records), 1)
    assert_equal(only.next_page_token, "", "no enrolled record after db-1")


# Proves: `ListRecords` names the host enrolled against a record (`enrolled_host_id`), empty for a record no host is enrolled
# against, and an ambiguous host names none.
# Catches: the Inventory row saying "enrolled" without saying which host, and a host named on a record it only half matched.
def test_list_records_names_the_host_enrolled_against_each_record() raises:
    var inv = _seeded()
    var all = inv.list(0, "")
    var text = String()
    for i in range(len(all.records)):
        text += all.records[i].host_id + ">" + all.records[i].enrolled_host_id + ";"
    assert_equal(text, "db-1>db-1;db-2>;db-3>;db-4>;db-5>;")


# Proves: a record added after its host enrolled (by that host's data MAC) is answered by `AddRecord` as enrolled, and from then on
# the host answers it; a record no host matches is answered as not enrolled.
# Catches: `enrolled` computed only by `ListRecords`, so the add's answer contradicts the next list, and a host's record read once
# at its enrollment instead of at each call.
def test_a_record_added_after_its_host_enrolled_is_enrolled_at_once() raises:
    var inv = _seeded()
    assert_false(_records(inv, "db-6", strs("0c:c4:7a:00:00:62"), "", ""))
    assert_true(_records(inv, "web-9", strs(WEB9_DATA), "", "SN-9"))
    assert_equal(_inventory_of(inv, "web-9"), "web-9|" + WEB9_DATA + ",||SN-9|" + String(WEB9_APPROVED))


# Proves: a host whose id is denied is no longer enrolled: the host inventory answers no record and an approval time of 0, and its
# record is still listed, as not enrolled, among the records the "not enrolled" filter keeps.
# Catches: a retired host kept as its record's enrolled host, which would hide the record from the "not enrolled" view when the
# server is rebuilt.
def test_a_denied_host_is_no_longer_enrolled_against_its_record() raises:
    var inv = _seeded()
    inv.w.enrolled.deny("db-1")
    assert_equal(_inventory_of(inv, "db-1"), "|||" + "|0")
    assert_equal(_marks(inv, Optional[Bool](True)), "")
    var all = _marks(inv, Optional[Bool]())
    assert_equal(all, "db-1=False;db-2=False;db-3=False;db-4=False;db-5=False;")
    assert_equal(_marks(inv, Optional[Bool](False)), all, "db-1 is among the not enrolled")


# Proves: when the enrollment store cannot be read, `ListRecords` refuses `store_failed` and `AddRecord` refuses it without
# writing the record.
# Catches: an unreadable store answered as "no host enrolled", which would show every record as not enrolled, and an add written
# whose answer then claims nothing changed.
def test_an_unreadable_enrollment_store_is_refused_not_shown_empty() raises:
    var inv = _seeded()
    inv.w.enrolled.break_reads()
    assert_equal(inv.list_refusal(0, ""), _E.ENROLLMENT_REFUSAL_STORE_FAILED)
    var request = add_of("db-8", List[String](), "", role="")
    request.serial = "SN-8"
    assert_equal(inv.add_refusal(request), _E.ENROLLMENT_REFUSAL_STORE_FAILED)
    inv.w.enrolled.mend()
    var hosts = inv.hosts()
    for i in range(len(hosts)):
        assert_false(hosts[i] == "db-8", "nothing is written")


def _claims(addresses: List[String], bmc: String, serial: String) -> Claims:
    var made = linux(addresses.copy(), bmc)
    made.mac_serial = serial
    return made^


# Proves: the record index answers what `match_claims` answers for each kind of claim: one data MAC of one record, two data MACs
# of one record, data MACs of two records, a data MAC with the record's BMC MAC, with another BMC MAC, an InfiniBand or IP address
# only, no address, a Mac serial in another case, a Mac serial no record holds, and a Mac serial that would match while its data
# MACs are another record's (the serial decides).
# Catches: an index that misses a record `match_claims` finds (a serial compared with its case, a MAC in another spelling), finds
# one it does not (a BMC MAC not checked, a serial matched for a Linux request), or resolves an ambiguous match.
def test_the_index_matches_as_match_claims_does() raises:
    var records = List[InventoryRecord]()
    records.append(record("db-1", _db1_data(), DB1_BMC, "SN-1"))
    records.append(record("db-2", strs(DB2_DATA), "", ""))
    records.append(record("mac-1", List[String](), "", "C02XK1ABJG5J"))
    var index = RecordIndex(records)

    var cases = List[Claims]()
    var wants = List[String]()

    cases.append(_claims(strs("0C-C4-7A-00-00-02"), "", ""))
    wants.append("db-1")
    cases.append(_claims(_db1_data(), "", ""))
    wants.append("db-1")
    cases.append(_claims(strs("0c:c4:7a:00:00:02", DB2_DATA), "", ""))
    wants.append("")
    cases.append(_claims(strs("0c:c4:7a:00:00:03"), DB1_BMC, ""))
    wants.append("db-1")
    cases.append(_claims(strs("0c:c4:7a:00:00:03"), "0c:c4:7a:00:00:99", ""))
    wants.append("")
    cases.append(_claims(strs("192.0.2.10", "80:00:02:08:fe:80:00:00:00:00:00:00:00:02"), "", ""))
    wants.append("")
    cases.append(_claims(List[String](), "", ""))
    wants.append("")
    cases.append(_claims(List[String](), "", "c02xk1abjg5j"))
    wants.append("mac-1")
    cases.append(_claims(List[String](), "", "C02OTHER"))
    wants.append("")
    cases.append(_claims(strs(DB2_DATA), "", "C02XK1ABJG5J"))
    wants.append("mac-1")
    cases.append(_claims(strs(DB2_DATA), "", "SN-1"))
    wants.append("db-1")
    for i in range(len(cases)):
        var by_index = index.matched(cases[i])
        var by_scan = match_claims(cases[i], records)
        var indexed = String()
        if by_index:
            indexed = records[by_index.value()].host_id.copy()
        var scanned = String()
        if by_scan.kind == InventoryMatch.MATCHED:
            scanned = records[by_scan.at].host_id.copy()
        assert_equal(indexed, wants[i], String(i))
        assert_equal(scanned, wants[i], String(i))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
