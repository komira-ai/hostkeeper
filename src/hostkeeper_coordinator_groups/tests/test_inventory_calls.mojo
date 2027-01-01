# =============================================================================
# test_inventory_calls.mojo -- the host inventory's calls: `Enrollment.AddRecord`, `ListRecords` and `RemoveRecord`.
# =============================================================================
#
# Ports ten of the eleven record-call tests of crates/hostkeeper-coordinator/src/inventory_tests.rs (the two matching tests are
# in test_inventory_matching.mojo). Ported in part:
# - `the_record_calls_take_the_operator_token_only` is ported but for its last call, `enrollment_list`, which reads the
#   enrollment store's pending requests (step H10).
# Not ported:
# - `the_ops_file_has_no_inventory_key_until_a_record_is_added`, which reads the ops file and the reader of the release before:
#   the ops file's format is the store's, tested in its package.
# Differences: the rig's enrollment store is the fake that holds nothing, so a record answers `host_held` as `none` where the Rust
# rig, which has no enrollment, says unspecified; the rig is the Fake backend on the manual clock, so a restart is a new coordinator over what the Fake holds; the
# test of two operators racing (`concurrent_record_edits_...`) is run as the interleaving the lock allows, one call after the
# other, since the Mojo coordinator holds no thread to race.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.inventory_window import DEFAULT_APPROVE_FOR_SECS

from hostkeeper_proto.enrollment import AddRecordRequest, EnrollmentRefusal, ListRecordsRequest, RemoveRecordRequest

from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_groups.inventory_calls import add_record, list_records, remove_record
from hostkeeper_coordinator_groups.inventory_match import MAX_RECORDS
from hostkeeper_coordinator_groups.testing_host_groups import NONE
from hostkeeper_coordinator_groups.testing_inventory import Inv, add_of, record, shown, strs

comptime _E = EnrollmentRefusal
comptime MAX_DATA_MACS = 16


def _mac(prefix: String, n: Int) -> String:
    var digits = String("0123456789abcdef")
    return prefix + String(digits[byte = n // 16]) + String(digits[byte = n % 16])


# Proves: an added record keeps one spelling of each MAC (lower case, colons, sorted, without repeats), the serial and the notes
# trimmed, the operator's name and the time, an approval window of the default length and the state open; it is listed as it was
# answered and audited `record_add` with what it holds; a Mac's record (a serial, no MAC, no role) is audited with the serial alone.
# Catches: a record kept in the spelling the operator typed (so `AA-BB-..` never meets the host's `aa:bb:..`), a duplicate data
# MAC kept twice, an add that reaches neither the list nor the audit, and the operator's name or the time left off the record.
def test_an_added_record_keeps_one_spelling_of_each_mac_and_is_listed_and_audited() raises:
    var inv = Inv()
    var request = add_of(
        "db-1", strs("0C-C4-7A-00-00-02", "0c:c4:7a:00:00:02", "0CC47A000003"), "0C:C4:7A:00:00:01"
    )
    request.serial = " SN-1 "
    request.notes = "  rack 4, slot 2 "
    var added = inv.add(request)
    var at = added.record.value().added_unix
    var until = at + DEFAULT_APPROVE_FOR_SECS
    var want = (
        "host_id=db-1 role=storage macs=0c:c4:7a:00:00:02,0c:c4:7a:00:00:03, bmc=0c:c4:7a:00:00:01 serial=SN-1 notes=rack 4,"
        " slot 2 added_by=operator added_unix="
        + String(at)
        + " enrolled=False held=1 until="
        + String(until)
        + " state=1 used_by= used_unix=0 platform=0 group= enrolled_host= memory=0/0"
    )
    assert_equal(shown(added.record.value()), want)
    var entry = added.entry.value().copy()
    assert_equal(entry.action, "record_add")
    assert_equal(entry.node_id.value(), "db-1")
    assert_equal(
        entry.reason.value(),
        "role storage; data 0c:c4:7a:00:00:02 0c:c4:7a:00:00:03; bmc 0c:c4:7a:00:00:01; serial SN-1; approve until "
        + String(until),
    )
    assert_equal(entry.by.value, 1)
    var listed = inv.list(0, "")
    assert_equal(len(listed.records), 1)
    assert_equal(shown(listed.records[0]), want)

    # A Mac's record: a serial, no MAC, no role; its audit line says only the serial.
    var mac = AddRecordRequest(
        "mac-1", "", List[String](), "", "C02X1", "", 0, 0, add_of("x", List[String](), "").platform.copy(), ""
    )
    var mac_added = inv.add(mac)
    assert_equal(mac_added.entry.value().reason.value(), "serial C02X1")
    var hosts = inv.hosts()
    assert_equal(len(hosts), 2)
    assert_equal(hosts[0], "db-1")
    assert_equal(hosts[1], "mac-1")


# Proves: an add whose field is outside its grammar is refused with the refusal that names the field (`invalid_host_id`,
# `invalid_role`, `invalid_request` for a MAC, the BMC MAC, a record that identifies no server, more than 16 data MACs, a serial
# with a space or over 64 bytes, notes with a control character), and each refusal changes nothing; 16 data MACs and a 64-byte
# serial are a record.
# Catches: a record that cannot identify a server (no data MAC and no serial), a field let through outside its grammar, more data
# MACs than a record holds, and a BMC MAC that is also a data MAC (which would match a request through its BMC claim alone).
def test_an_add_outside_the_grammar_is_refused_and_changes_nothing() raises:
    var inv = Inv()
    var good = add_of("db-1", strs("0c:c4:7a:00:00:02"), "")
    var many = List[String]()
    for n in range(MAX_DATA_MACS + 1):
        many.append(_mac("0c:c4:7a:00:01:", n))

    var bad_id = good.copy()
    bad_id.host_id = "DB_1"
    assert_equal(inv.add_refusal(bad_id), _E.ENROLLMENT_REFUSAL_INVALID_HOST_ID)
    var bad_role = good.copy()
    bad_role.role = "Storage"
    assert_equal(inv.add_refusal(bad_role), _E.ENROLLMENT_REFUSAL_INVALID_ROLE)
    assert_equal(inv.add_refusal(add_of("db-1", strs("0c:c4:7a:00:00"), "")), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    assert_equal(inv.add_refusal(add_of("db-1", strs("0c:c4:7a-00-00-02"), "")), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    assert_equal(
        inv.add_refusal(add_of("db-1", strs("0c:c4:7a:00:00:02"), "zz:c4:7a:00:00:01")), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST
    )
    assert_equal(
        inv.add_refusal(add_of("db-1", strs("0c:c4:7a:00:00:02"), "0C-C4-7A-00-00-02")), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST
    )
    assert_equal(inv.add_refusal(add_of("db-1", List[String](), "")), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    var too_many = good.copy()
    too_many.data_macs = many^
    assert_equal(inv.add_refusal(too_many), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    var spaced = good.copy()
    spaced.serial = "SN 1"
    assert_equal(inv.add_refusal(spaced), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    var long = good.copy()
    long.serial = "S" * 65
    assert_equal(inv.add_refusal(long), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    var tabbed = good.copy()
    tabbed.notes = "tab\there"
    assert_equal(inv.add_refusal(tabbed), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)

    var sixteen = List[String]()
    for n in range(MAX_DATA_MACS):
        sixteen.append(_mac("0c:c4:7a:00:01:", n))
    var at_most = good.copy()
    at_most.data_macs = sixteen^
    at_most.serial = "S" * 64
    _ = inv.add(at_most)
    var hosts = inv.hosts()
    assert_equal(len(hosts), 1)
    assert_equal(hosts[0], "db-1")
    assert_equal(len(inv.w.audit()), 1)


# Proves: a record cannot share a host id (`record_exists`), a MAC (data or BMC, in any spelling, against the other's data or BMC
# MAC) or a serial (in any case) with another (`record_conflict`); a record that shares nothing is added.
# Catches: a second record for one host id, or a record that shares a MAC or a serial with another, which would make one machine
# match two records forever.
def test_a_record_cannot_share_a_host_id_a_mac_or_a_serial_with_another() raises:
    var inv = Inv()
    var first = add_of("db-1", strs("0c:c4:7a:00:00:02"), "0c:c4:7a:00:00:01")
    first.serial = "sn-1"
    _ = inv.add(first)
    assert_equal(inv.add_refusal(add_of("db-1", strs("0c:c4:7a:00:00:09"), "")), _E.ENROLLMENT_REFUSAL_RECORD_EXISTS)
    assert_equal(inv.add_refusal(add_of("db-2", strs("0C-C4-7A-00-00-02"), "")), _E.ENROLLMENT_REFUSAL_RECORD_CONFLICT)
    assert_equal(inv.add_refusal(add_of("db-2", strs("0c:c4:7a:00:00:01"), "")), _E.ENROLLMENT_REFUSAL_RECORD_CONFLICT)
    assert_equal(
        inv.add_refusal(add_of("db-2", strs("0c:c4:7a:00:00:09"), "0c:c4:7a:00:00:02")), _E.ENROLLMENT_REFUSAL_RECORD_CONFLICT
    )
    assert_equal(
        inv.add_refusal(add_of("db-2", strs("0c:c4:7a:00:00:09"), "0c:c4:7a:00:00:01")), _E.ENROLLMENT_REFUSAL_RECORD_CONFLICT
    )
    var serial = add_of("db-2", strs("0c:c4:7a:00:00:09"), "")
    serial.serial = "SN-1"
    assert_equal(inv.add_refusal(serial), _E.ENROLLMENT_REFUSAL_RECORD_CONFLICT)
    _ = inv.add(add_of("db-2", strs("0c:c4:7a:00:00:09"), ""))
    var hosts = inv.hosts()
    assert_equal(len(hosts), 2)
    assert_equal(hosts[1], "db-2")


# Proves: a remove without a reason (`invalid_request`), of a host id outside the grammar (`invalid_host_id`) or of a record that
# is not there (`no_record`) is refused; a remove audits `record_remove` with the reason; the removed record frees its host id and
# its MACs.
# Catches: a remove of a record that is not there answered as done, a remove without a reason or of a host id outside the grammar,
# and a removed record that still blocks its host id or its MACs.
def test_a_removed_record_frees_its_host_id_and_its_macs() raises:
    var inv = Inv()
    _ = inv.add(add_of("db-1", strs("0c:c4:7a:00:00:02"), "0c:c4:7a:00:00:01"))
    assert_equal(inv.remove_refusal("db-1", " "), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    assert_equal(inv.remove_refusal("DB-1", "gone"), _E.ENROLLMENT_REFUSAL_INVALID_HOST_ID)
    assert_equal(inv.remove_refusal("db-2", "gone"), _E.ENROLLMENT_REFUSAL_NO_RECORD)
    var removed = inv.remove("db-1", "returned to the vendor")
    var entry = removed.entry.value().copy()
    assert_equal(entry.action, "record_remove")
    assert_equal(entry.node_id.value(), "db-1")
    assert_equal(entry.reason.value(), "returned to the vendor")
    assert_equal(len(inv.hosts()), 0)
    assert_equal(inv.remove_refusal("db-1", "again"), _E.ENROLLMENT_REFUSAL_NO_RECORD)
    _ = inv.add(add_of("db-3", strs("0c:c4:7a:00:00:02"), "0c:c4:7a:00:00:01"))


# Proves: the records are listed by host id in pages: a page holds at most `limit`, names the last host id as the next page's
# token only when more follow, a page of exactly the rest has no token, a page past the end is empty, and a token that is no host
# id is `invalid_request`.
# Catches: a page that repeats or skips a record, a next-page token on the last page, a limit above the cap honoured, and a page
# token that is no host id let through.
def test_records_page_by_host_id() raises:
    var inv = Inv()
    for n in range(1, 4):
        _ = inv.add(add_of("db-" + String(n), strs("0c:c4:7a:00:00:0" + String(n)), ""))
        # The ones added first sort last, so the order is not the order of adding.
    var first = inv.list(2, "")
    assert_equal(len(first.records), 2)
    assert_equal(first.records[0].host_id, "db-1")
    assert_equal(first.records[1].host_id, "db-2")
    assert_equal(first.next_page_token, "db-2")
    var second = inv.list(2, first.next_page_token)
    assert_equal(len(second.records), 1)
    assert_equal(second.records[0].host_id, "db-3")
    assert_equal(second.next_page_token, "")
    var exact = inv.list(3, "")
    assert_equal(len(exact.records), 3)
    assert_equal(exact.next_page_token, "")
    var past = inv.list(UInt32.max, "db-3")
    assert_equal(len(past.records), 0)
    assert_equal(past.next_page_token, "")
    assert_equal(inv.list_refusal(0, "DB 1"), _E.ENROLLMENT_REFUSAL_INVALID_REQUEST)


# Proves: the three record calls refuse a CI token (`forbidden`) and no token (`unauthorized`) before the request is read.
# Catches: an inventory call that a CI token, or no token, reaches.
def test_the_record_calls_take_the_operator_token_only() raises:
    var inv = Inv()
    var ci = Caller.ci()
    var anonymous = Caller.anonymous()
    var forbidden = _E.ENROLLMENT_REFUSAL_FORBIDDEN
    var unauthorized = _E.ENROLLMENT_REFUSAL_UNAUTHORIZED
    for pair in range(2):
        var who = ci.copy()
        var want = forbidden
        if pair == 1:
            who = anonymous.copy()
            want = unauthorized
        var added = NONE
        try:
            _ = add_record(inv.w.rig.c, inv.w.seams, inv.w.enrolled, inv.baselines, who, add_of("db-1", strs("0c:c4:7a:00:00:02"), ""))
        except refused:
            added = refused.number
        assert_equal(added, want)
        var listed = NONE
        try:
            _ = list_records(inv.w.rig.c, inv.w.enrolled, inv.baselines, who, ListRecordsRequest(0, "", Optional[Bool]()))
        except refused:
            listed = refused.number
        assert_equal(listed, want)
        var removed = NONE
        try:
            _ = remove_record(inv.w.rig.c, who, RemoveRecordRequest("", ""))
        except refused:
            removed = refused.number
        assert_equal(removed, want)
    assert_equal(len(inv.w.audit()), 0)


# Proves: an add and a remove the store cannot write are `store_failed` and leave the records as they were.
# Catches: a record that is in memory when the ops file could not be written (so a restart would lose it), or a remove that
# stands in memory after its write failed.
def test_a_failed_write_keeps_the_records_as_they_were() raises:
    var inv = Inv()
    var seeded = List[type_of(record("x", List[String](), "", ""))]()
    seeded.append(record("db-1", strs("0c:c4:7a:00:00:02"), "", ""))
    inv.keep(seeded^)
    inv.w.rig.fake.refuse(store_failure())
    assert_equal(inv.add_refusal(add_of("db-2", strs("0c:c4:7a:00:00:03"), "")), _E.ENROLLMENT_REFUSAL_STORE_FAILED)
    assert_equal(inv.remove_refusal("db-1", "gone"), _E.ENROLLMENT_REFUSAL_STORE_FAILED)
    inv.w.rig.fake.heal()
    var hosts = inv.hosts()
    assert_equal(len(hosts), 1)
    assert_equal(hosts[0], "db-1")


# Proves: the records a coordinator started over what the store holds lists are the records it listed before, in the same order
# and spelling.
# Catches: records that a restart loses, or reads back in another order or spelling.
def test_records_survive_a_restart() raises:
    var inv = Inv()
    _ = inv.add(add_of("db-2", strs("0C-C4-7A-00-00-02"), ""))
    _ = inv.add(add_of("db-1", strs("0c:c4:7a:00:00:01"), ""))
    var before = inv.list(0, "")
    inv.w.rig.restart()
    var after = inv.list(0, "")
    assert_equal(len(after.records), len(before.records))
    for i in range(len(before.records)):
        assert_equal(shown(after.records[i]), shown(before.records[i]))
    var hosts = inv.hosts()
    assert_equal(hosts[0], "db-1")
    assert_equal(hosts[1], "db-2")


# Proves: records changed one call after the other, as the ops file's lock lets two operators' calls follow (twelve adds of
# distinct hosts, six adds of one host id, a remove), keep every record, refuse every add of the one host id after the first with
# `record_exists`, number each audit entry once, and reach the store so a restart lists them all.
# Catches: a record lost because two adds each wrote the file from what they read before the other's write, two records for one
# host id because both checked before either wrote, or an audit number given twice.
def test_record_edits_in_turn_keep_every_record_and_refuse_the_second_of_one_host_id() raises:
    var inv = Inv()
    _ = inv.add(add_of("old-1", strs("0c:c4:7a:00:0f:01"), ""))
    for n in range(12):
        _ = inv.add(add_of("db-" + String(n), strs(_mac("0c:c4:7a:00:01:", n)), ""))
    var won = 0
    var lost = 0
    for n in range(6):
        var refusal = inv.add_refusal(add_of("twin", strs(_mac("0c:c4:7a:00:02:", n)), ""))
        if refusal == NONE:
            won += 1
        elif refusal == _E.ENROLLMENT_REFUSAL_RECORD_EXISTS:
            lost += 1
    _ = inv.remove("old-1", "rebuilt")
    assert_equal(won, 1)
    assert_equal(lost, 5)
    var want = List[String]()
    for n in range(12):
        want.append("db-" + String(n))
    want.append("twin")
    var hosts = inv.hosts()
    assert_equal(len(hosts), 13)
    for i in range(len(want)):
        var found = False
        for j in range(len(hosts)):
            if hosts[j] == want[i]:
                found = True
        assert_true(found, want[i])
    var audit = inv.w.audit()
    assert_equal(len(audit), 12 + 1 + 2)
    for i in range(1, len(audit)):
        assert_true(audit[i].seq > audit[i - 1].seq)
    inv.w.rig.restart()
    assert_equal(len(inv.hosts()), 13)


# Proves: an add past `MAX_RECORDS` records is refused `capacity`.
# Catches: a capacity check that lets the file grow past `MAX_RECORDS`.
def test_an_add_past_the_cap_is_refused() raises:
    var inv = Inv()
    var many = List[type_of(record("x", List[String](), "", ""))]()
    for n in range(MAX_RECORDS):
        many.append(record("h-" + String(n), List[String](), "", "s" + String(n)))
    inv.keep(many^)
    assert_equal(inv.add_refusal(add_of("db-1", strs("0c:c4:7a:00:00:02"), "")), _E.ENROLLMENT_REFUSAL_CAPACITY)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
