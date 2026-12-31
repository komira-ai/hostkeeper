# =============================================================================
# test_inventory_contested.mojo -- contested records (network-install design section 7): two pending requests that match one
# inventory record are each listed `contested_by` the others, and `Approve` of any of them is refused `record_contested`,
# replace or not, until all but one are rejected.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/enrollment/tests/contested.rs: `two_pending_requests_that_match_one_record_each_
# name_the_other`, `a_contested_request_is_refused_until_the_other_is_rejected`, `three_requests_on_one_record_stay_
# contested_until_all_but_one_are_rejected`, `a_request_that_matches_two_records_contests_the_requests_of_each`, `the_contest_
# is_named_on_every_page`, `only_pending_requests_contest_and_duplicate_claims_are_pending`, `two_mac_requests_with_one_serial_
# contest_its_record` and `a_contest_the_store_cannot_read_is_store_failed`. The records' windows are closed (they ended long
# before the enrollment's clock), so no record approves a request by itself.
#
# Differences: the failing store is the in-memory records with `fail_at`; the operation numbers are the records', so the
# last test counts the operations of a list itself and fails each in turn, and its log assertions (no capture sink) are not
# made: the refusal, the audit entry and the unchanged request are.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.platform import Platform
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.testing import NOW, HostKey
from hostkeeper_proto.agent import Claims, EnrollState
from hostkeeper_proto.enrollment import InventoryMatch, ListPendingRequest, ListPendingResponse, PendingEnrollment, RejectRequest

from hostkeeper_coordinator_enrollment.approve import ApproveInput, Refused, approve, token_of
from hostkeeper_coordinator_enrollment.pending_list import list_pending
from hostkeeper_coordinator_enrollment.reject import reject
from hostkeeper_coordinator_enrollment.testing import LONG_BEFORE, Rig, approval, enroll_request, mac_request

comptime DB1_DATA = "0c:c4:7a:00:00:02"
comptime DB1_BMC = "0c:c4:7a:00:00:01"
comptime DB2_DATA = "0c:c4:7a:00:00:12"
comptime DAY: UInt64 = 86_400


def _text(value: Optional[String]) -> String:
    if value:
        return String("some:") + value.value()
    return String("none")


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _none() -> Optional[HostGroups]:
    return Optional[HostGroups]()


def _record(mut rig: Rig[MemoryRecords], host: String, data: String, bmc: String, serial: String) raises:
    """Records the storage host `host` with the data MAC `data`, the BMC MAC `bmc` and the serial `serial` (each empty for
    none), its window ended long before the enrollment's clock."""
    var macs = List[String]()
    if data != "":
        macs.append(data)
    rig.ops.add_record(
        InventoryRecord(
            host,
            "storage",
            "",
            macs^,
            bmc,
            serial,
            "",
            "operator",
            LONG_BEFORE,
            LONG_BEFORE + DAY,
            Optional[RecordUse](),
            Optional[Platform](),
        )
    )


def _post(mut rig: Rig[MemoryRecords], key: HostKey, machine: String, addresses: List[String]) raises -> EnrollState:
    """Posts the request of `key` from `machine` claiming `addresses` and no BMC MAC."""
    var request = enroll_request(key, machine)
    request.claims = Optional[Claims](Claims(machine, "", "", addresses.copy(), "", "", ""))
    return rig.enrollment.enroll(request).state


def _approval(key: HostKey, host: String, replace: Bool) raises -> ApproveInput:
    var input = approval(key, host)
    input.services = List[String]()
    input.replace = replace
    input.reason = "built today"
    return input^


def _tried(mut rig: Rig[MemoryRecords], input: ApproveInput) raises -> String:
    """The token the approval is refused with, or the host id it approved."""
    try:
        return approve(rig.enrollment, input, _none(), "operator").host_id.as_str()
    except refusal:
        return token_of(refusal)


def _reject(mut rig: Rig[MemoryRecords], key: HostKey) raises:
    _ = reject(rig.enrollment, RejectRequest(key.key_hash().to_hex(), "not the machine on the console"), "operator")


def _page(mut rig: Rig[MemoryRecords], limit: UInt32, page_token: String) raises -> ListPendingResponse:
    return list_pending(rig.enrollment, ListPendingRequest(limit, page_token, False), rig.ops.records(), rig.clock.now_unix())


def _page_of(
    mut rig: Rig[MemoryRecords], limit: UInt32, page_token: String, records: List[InventoryRecord]
) raises Refused -> ListPendingResponse:
    """`_page` over `records` already read, so that only a refusal can be raised."""
    return list_pending(rig.enrollment, ListPendingRequest(limit, page_token, False), records, rig.clock.now_unix())


def _shown(mut rig: Rig[MemoryRecords], key: HostKey) raises -> PendingEnrollment:
    """The one listed request of `key`."""
    var hex = key.key_hash().to_hex()
    var found = Optional[PendingEnrollment]()
    var all = _page(rig, 0, "").requests.copy()
    for i in range(len(all)):
        if all[i].request_id == hex:
            assert_false(Bool(found), "listed twice")
            found = Optional[PendingEnrollment](all[i].copy())
    assert_true(Bool(found), String("request ") + hex + " is not listed")
    return found.take()


def _ids(*keys: HostKey) raises -> List[String]:
    """The request ids of `keys`, sorted, as `contested_by` lists them."""
    var ids = List[String]()
    for key in keys:
        ids.append(key.key_hash().to_hex())
    for i in range(1, len(ids)):
        var j = i
        while j > 0 and ids[j] < ids[j - 1]:
            var held = ids[j]
            ids[j] = ids[j - 1]
            ids[j - 1] = held
            j -= 1
    return ids^


def _same(got: List[String], want: List[String], why: String) raises:
    assert_equal(len(got), len(want), why)
    for i in range(len(want)):
        assert_equal(got[i], want[i], why)


def _state(rig: Rig[MemoryRecords], key: HostKey) raises -> String:
    return rig.enrollment.store.request(key.key_hash(), NOW).value().state


def _after(rig: Rig[MemoryRecords], skip: Int) raises -> List[AuditEntry]:
    var all = rig.ops.entries()
    var out = List[AuditEntry]()
    for i in range(skip, len(all)):
        out.append(all[i].copy())
    return out^


# Proves: two requests matching one record are listed matched, each contested by the other (and not by itself), the record's
# serial and BMC MAC shown on both; a request of another record, or of none, is not contested.
# Catches: two requests matching one record listed as plain matched rows, a contest that names only one side, or names the
# request itself; a request of another record, or of none, marked contested; and the record's serial and BMC MAC left off a
# matched request.
def test_two_pending_requests_that_match_one_record_each_name_the_other() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "db-1", DB1_DATA, DB1_BMC, "SN-1")
    _record(rig, "db-2", DB2_DATA, "", "")
    var real = HostKey.new()
    var copy = HostKey.new()
    var other = HostKey.new()
    var stray = HostKey.new()
    _ = _post(rig, real, "m-real", _strings(DB1_DATA))
    _ = _post(rig, copy, "m-copy", _strings("0C-C4-7A-00-00-02"))
    _ = _post(rig, other, "m-other", _strings(DB2_DATA))
    _ = _post(rig, stray, "m-stray", _strings("0c:c4:7a:00:00:99"))

    var real_view = _shown(rig, real)
    var copy_view = _shown(rig, copy)
    _same(real_view.contested_by, _ids(copy), "real")
    _same(copy_view.contested_by, _ids(real), "copy")
    assert_equal(real_view.inventory_match.value, InventoryMatch.INVENTORY_MATCH_MATCHED)
    assert_equal(real_view.record_host_id, "db-1")
    assert_equal(real_view.record_serial, "SN-1")
    assert_equal(real_view.record_bmc_mac, DB1_BMC)
    assert_equal(copy_view.inventory_match.value, InventoryMatch.INVENTORY_MATCH_MATCHED)
    assert_equal(copy_view.record_host_id, "db-1")
    assert_equal(copy_view.record_serial, "SN-1")
    assert_equal(copy_view.record_bmc_mac, DB1_BMC)
    var other_view = _shown(rig, other)
    assert_equal(len(other_view.contested_by), 0)
    assert_equal(other_view.record_host_id, "db-2")
    assert_equal(other_view.record_serial, "")
    assert_equal(other_view.record_bmc_mac, "")
    var stray_view = _shown(rig, stray)
    assert_equal(stray_view.inventory_match.value, InventoryMatch.INVENTORY_MATCH_UNMATCHED)
    assert_equal(len(stray_view.contested_by), 0)


# Proves: a contested request is refused `record_contested` whatever the approval names (no host id, the record's, another,
# with or without `replace`), each refusal audited with the host named and changing nothing; once the other request is
# rejected the contest ends and the real machine is approved as the record's host, the rejected request denied.
# Catches: a contested request approved by a hurried click, a refusal under another token, one that is not audited or changes
# the request; and a contest that outlives the rejection of the other request.
def test_a_contested_request_is_refused_until_the_other_is_rejected() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "db-1", DB1_DATA, "", "")
    var real = HostKey.new()
    var copy = HostKey.new()
    _ = _post(rig, copy, "m-copy", _strings(DB1_DATA))
    _ = _post(rig, real, "m-real", _strings(DB1_DATA))
    var before = len(rig.ops.entries())

    assert_equal(_tried(rig, _approval(copy, "", False)), "record_contested")
    assert_equal(_tried(rig, _approval(real, "", False)), "record_contested")
    assert_equal(_tried(rig, _approval(real, "db-1", False)), "record_contested")
    assert_equal(_tried(rig, _approval(real, "db-1", True)), "record_contested")
    assert_equal(_tried(rig, _approval(real, "db-9", True)), "record_contested")

    assert_equal(_state(rig, real), "pending")
    assert_equal(_state(rig, copy), "pending")
    var lines = _after(rig, before)
    assert_equal(len(lines), 5)
    var hexes = _strings(copy.key_hash().to_hex(), real.key_hash().to_hex(), real.key_hash().to_hex(), real.key_hash().to_hex(), real.key_hash().to_hex())
    var nodes = List[Optional[String]]()
    nodes.append(Optional[String]())
    nodes.append(Optional[String]())
    nodes.append(Optional[String]("db-1"))
    nodes.append(Optional[String]("db-1"))
    nodes.append(Optional[String]("db-9"))
    for i in range(len(lines)):
        assert_equal(lines[i].by, "operator")
        assert_equal(lines[i].action, "enroll_approve_refused")
        assert_equal(_text(lines[i].node_id), _text(nodes[i]))
        assert_equal(_text(lines[i].reason), String("some:record_contested; request ") + hexes[i])

    _reject(rig, copy)
    assert_equal(len(_shown(rig, real).contested_by), 0)
    assert_equal(_tried(rig, _approval(real, "", False)), "db-1")
    assert_equal(_state(rig, real), "approved")
    assert_equal(_state(rig, copy), "denied")


# Proves: three requests on one record stay contested until all but one are rejected: each names the two others; after one
# rejection the real one is still contested by the other and refused; after the second it is approved.
# Catches: a contest that ends when one of several others is rejected, and a contest that names only some of the others.
def test_three_requests_on_one_record_stay_contested_until_all_but_one_are_rejected() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "db-1", DB1_DATA, "", "")
    var real = HostKey.new()
    var first = HostKey.new()
    var second = HostKey.new()
    _ = _post(rig, real, "m-0", _strings(DB1_DATA))
    _ = _post(rig, first, "m-1", _strings(DB1_DATA))
    _ = _post(rig, second, "m-2", _strings(DB1_DATA))
    _same(_shown(rig, real).contested_by, _ids(first, second), "real")
    _same(_shown(rig, first).contested_by, _ids(real, second), "first")

    _reject(rig, first)
    _same(_shown(rig, real).contested_by, _ids(second), "real after one rejection")
    assert_equal(_tried(rig, _approval(real, "", False)), "record_contested")

    _reject(rig, second)
    assert_equal(_tried(rig, _approval(real, "", False)), "db-1")


# Proves: a request that matches two records (ambiguous) contests the requests of each record, and they contest it: it is
# listed ambiguous contested by both, each of theirs is contested by it, and both it and the request of one record are
# refused `record_contested` (the ambiguous one even with a host id named).
# Catches: a request that matches several records left out of the contest of each, so a request of one of them is approved
# while the ambiguous one stands; and two requests of different records contesting each other through it.
def test_a_request_that_matches_two_records_contests_the_requests_of_each() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "db-1", DB1_DATA, "", "")
    _record(rig, "db-2", DB2_DATA, "", "")
    var one = HostKey.new()
    var two = HostKey.new()
    var both = HostKey.new()
    _ = _post(rig, one, "m-1", _strings(DB1_DATA))
    _ = _post(rig, two, "m-2", _strings(DB2_DATA))
    _ = _post(rig, both, "m-both", _strings(DB1_DATA, DB2_DATA))

    assert_equal(_shown(rig, both).inventory_match.value, InventoryMatch.INVENTORY_MATCH_AMBIGUOUS)
    _same(_shown(rig, both).contested_by, _ids(one, two), "both")
    _same(_shown(rig, one).contested_by, _ids(both), "one")
    _same(_shown(rig, two).contested_by, _ids(both), "two")
    assert_equal(_tried(rig, _approval(one, "", False)), "record_contested")
    assert_equal(_tried(rig, _approval(both, "db-3", False)), "record_contested")


# Proves: the contest is computed over every pending request, not over the page shown: with two contesting requests listed a
# page of one at a time, each page names the other request of the other page.
# Catches: the contest computed over the page shown, so a page of one request shows it uncontested.
def test_the_contest_is_named_on_every_page() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "db-1", DB1_DATA, "", "")
    var first = HostKey.new()
    var second = HostKey.new()
    _ = _post(rig, first, "m-1", _strings(DB1_DATA))
    _ = _post(rig, second, "m-2", _strings(DB1_DATA))

    var one = _page(rig, 1, "")
    assert_equal(len(one.requests), 1)
    var two = _page(rig, 1, one.next_page_token)
    assert_equal(len(two.requests), 1)
    assert_equal(len(one.requests[0].contested_by), 1)
    assert_equal(one.requests[0].contested_by[0], two.requests[0].request_id)
    assert_equal(len(two.requests[0].contested_by), 1)
    assert_equal(two.requests[0].contested_by[0], one.requests[0].request_id)


# Proves: only pending requests contest, and duplicate claims are pending: a request already approved is not a contester (the
# next request of its record, a reinstall whose MACs make it a duplicate claim, is not contested by it); two duplicate claims
# of one record contest each other, so `replace` takes the host for neither until one is rejected, and then for the other.
# Catches: a request already approved counted as a contester, so the next request of its record is refused for ever; and two
# duplicate claims of one record not contesting each other, so `replace` takes the host for the request that posted first.
def test_only_pending_requests_contest_and_duplicate_claims_are_pending() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "db-1", DB1_DATA, "", "")
    var installed = HostKey.new()
    _ = _post(rig, installed, "m-1", _strings(DB1_DATA))
    assert_equal(_tried(rig, _approval(installed, "db-1", False)), "db-1")

    var copy = HostKey.new()
    var reinstalled = HostKey.new()
    var posted = _post(rig, copy, "m-copy", _strings(DB1_DATA))
    assert_equal(posted.value, EnrollState.ENROLL_STATE_DUPLICATE_CLAIM)
    assert_equal(len(_shown(rig, copy).contested_by), 0)
    posted = _post(rig, reinstalled, "m-1", _strings(DB1_DATA))
    assert_equal(posted.value, EnrollState.ENROLL_STATE_DUPLICATE_CLAIM)
    _same(_shown(rig, copy).contested_by, _ids(reinstalled), "copy")
    _same(_shown(rig, reinstalled).contested_by, _ids(copy), "reinstalled")
    assert_equal(_tried(rig, _approval(copy, "", True)), "record_contested")

    _reject(rig, copy)
    assert_equal(_tried(rig, _approval(reinstalled, "", True)), "db-1")


# Proves: Mac requests are in the contest: two requests claiming one Mac serial (in any case) match its record by serial and
# contest it as Linux requests contest a data MAC.
# Catches: Mac requests left out of the contest.
def test_two_mac_requests_with_one_serial_contest_its_record() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "mac-1", "", "", "C02XK1ABJG5J")
    var real = HostKey.new()
    var copy = HostKey.new()
    var no_nonce = List[UInt8]()
    _ = rig.enrollment.enroll(mac_request(real, "m-1", "C02XK1ABJG5J", Span(no_nonce)))
    _ = rig.enrollment.enroll(mac_request(copy, "m-2", "c02xk1abjg5j", Span(no_nonce)))

    _same(_shown(rig, real).contested_by, _ids(copy), "real")
    assert_equal(_tried(rig, _approval(copy, "", False)), "record_contested")


# Proves: a store that cannot be read while the contest is looked for is `store_failed`, not an uncontested request: the
# approval whose read of the contest fails is refused `store_failed`, audited with the request, and the request stays
# pending; and a list in which any one operation fails, in turn, is refused `store_failed` too.
# Catches: a store that cannot be read answered as an uncontested request (approved) or an uncontested list.
def test_a_contest_the_store_cannot_read_is_store_failed() raises:
    var records = MemoryRecords()
    var rig = Rig[MemoryRecords].over(records.copy(), NOW)
    _record(rig, "db-1", DB1_DATA, "", "")
    var key = HostKey.new()
    _ = _post(rig, key, "m-1", _strings(DB1_DATA))
    var at = records.count()
    _ = _page(rig, 0, "")
    var operations = records.count() - at
    assert_true(operations > 0, "a list reads the store")
    var before = len(rig.ops.entries())

    # The read of the request (1), then the contest's read of the pending requests (2).
    records.fail_at(records.count() + 2)
    assert_equal(_tried(rig, _approval(key, "", False)), "store_failed")
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    assert_equal(lines[0].by, "operator")
    assert_equal(lines[0].action, "enroll_approve_refused")
    assert_equal(_text(lines[0].node_id), "none")
    assert_equal(_text(lines[0].reason), String("some:store_failed; request ") + key.key_hash().to_hex())
    assert_equal(_state(rig, key), "pending")

    for n in range(1, operations + 1):
        records.fail_at(records.count() + n)
        var token = String("listed")
        var held_records = rig.ops.records()
        try:
            _ = _page_of(rig, 0, "", held_records)
        except refusal:
            token = token_of(refusal)
        assert_equal(token, "store_failed", String("operation ") + String(n))
    assert_equal(len(_shown(rig, key).contested_by), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
