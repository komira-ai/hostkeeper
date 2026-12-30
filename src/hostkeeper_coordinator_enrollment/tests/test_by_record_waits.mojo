# =============================================================================
# test_by_record_waits.mojo -- what leaves a request to an operator when a record could approve it: each condition of
# `approve_by_record`, tried against records built by hand (the ops file may be edited), and a store that cannot be read.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/enrollment/tests/by_record_waits.rs: `each_condition_that_fails_leaves_the_request_
# pending_and_says_which`, `an_ambiguous_match_and_a_request_that_is_not_plainly_pending_wait`, `a_contested_record_approves_
# neither_of_its_requests`, `a_refusal_of_the_store_leaves_the_request_pending_with_its_refusal`, `a_store_that_fails_at_any_
# operation_leaves_the_request_pending` and `only_the_requests_that_match_the_record_are_tried`. The store that fails is the
# in-memory records with `fail_at`; the operation numbers are those the records count, which differ from the Rust file
# system's, so the test counts them itself.
#
# Not ported: none (the Rust file's tests are all ported).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.platform import Platform
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.store_reject import deny
from hostkeeper_enrollment.testing import NOW, HostKey, host_id
from hostkeeper_proto.agent import Claims, EnrollRequest

from hostkeeper_coordinator_enrollment.approve import approve, token_of
from hostkeeper_coordinator_enrollment.by_record import ByRecord, Waits, approve_by_record, approve_matching
from hostkeeper_coordinator_enrollment.testing import Rig, approval, enroll_request, enrolled

comptime BMC = "0c:c4:7a:00:00:01"


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _none() -> Optional[HostGroups]:
    return Optional[HostGroups]()


def _open_record(host: String, data: String) -> InventoryRecord:
    """A record of `host` with the data MAC `data`, a storage host whose window is open until an hour after NOW and which no
    approval used."""
    return InventoryRecord(
        host,
        "storage",
        "",
        _strings(data),
        "",
        "",
        "",
        "operator",
        NOW,
        NOW + 3600,
        Optional[RecordUse](),
        Optional[Platform](),
    )


def _records(*items: InventoryRecord) -> List[InventoryRecord]:
    var out = List[InventoryRecord]()
    for item in items:
        out.append(item.copy())
    return out^


def _claiming(key: HostKey, machine: String, addresses: List[String], bmc: String) raises -> EnrollRequest:
    var request = enroll_request(key, machine)
    request.claims = Optional[Claims](Claims(machine, "", "", addresses.copy(), "", "", bmc))
    return request^


def _post(mut rig: Rig[MemoryRecords], machine: String, data: String, bmc: String) raises -> HostKey:
    """Posts a request of a new key from `machine` claiming the data MAC `data` and the BMC MAC `bmc`."""
    var key = HostKey.new()
    _ = rig.enrollment.enroll(_claiming(key, machine, _strings(data), bmc))
    return key^


def _state(rig: Rig[MemoryRecords], key: HostKey) raises -> String:
    return rig.enrollment.store.request(key.key_hash(), NOW).value().state


def _tried(mut rig: Rig[MemoryRecords], key: HostKey, records: List[InventoryRecord]) raises -> ByRecord:
    return approve_by_record(rig.enrollment, key.key_hash(), _none(), records, NOW)


def _waits(done: ByRecord) -> Int:
    """The condition the request waits for, or -1 when it was approved."""
    if Int(done.kind) == Int(ByRecord.APPROVED):
        return -1
    return Int(done.waits.kind)


def _described(done: ByRecord) raises -> String:
    """What the outcome is, for the failures that name it."""
    if Int(done.kind) == Int(ByRecord.APPROVED):
        return String("approved")
    if Int(done.waits.kind) == Int(Waits.REFUSED):
        return String("refused ") + token_of(done.waits.refusal)
    if Int(done.waits.kind) == Int(Waits.UNREADABLE):
        return String("unreadable")
    return String("waits ") + String(Int(done.waits.kind))


# Proves: each condition of the approval by a record, when it is false, leaves the request pending and says which it was: the
# record is another's (no match), is used, names no role, has closed (at its end exactly, or has no window), holds a host id
# or a role that breaks its rule, or holds a BMC MAC the request does not claim; no approval is written; and a record that
# holds every condition approves, as its host id.
# Catches: a condition of the approval by a record that is not checked, or one that is answered as another.
def test_each_condition_that_fails_leaves_the_request_pending_and_says_which() raises:
    var rig = Rig[MemoryRecords].memory()
    var whys = List[String]()
    var records = List[InventoryRecord]()
    var datas = List[String]()
    var kinds = List[Int]()

    whys.append("the record holds another MAC")
    records.append(_open_record("db-1", "0c:c4:7a:00:00:99"))
    datas.append("0c:c4:7a:00:01:01")
    kinds.append(Int(Waits.UNMATCHED))

    whys.append("used")
    var used = _open_record("db-2", "0c:c4:7a:00:01:02")
    used.used = Optional[RecordUse](RecordUse(_repeat("0", 64), NOW - 1))
    records.append(used^)
    datas.append("0c:c4:7a:00:01:02")
    kinds.append(Int(Waits.USED))

    whys.append("no role")
    var no_role = _open_record("db-3", "0c:c4:7a:00:01:03")
    no_role.role = ""
    records.append(no_role^)
    datas.append("0c:c4:7a:00:01:03")
    kinds.append(Int(Waits.NO_ROLE))

    whys.append("no window")
    var no_window = _open_record("db-4", "0c:c4:7a:00:01:04")
    no_window.approve_until_unix = 0
    records.append(no_window^)
    datas.append("0c:c4:7a:00:01:04")
    kinds.append(Int(Waits.CLOSED))

    whys.append("closed at its end")
    var closed = _open_record("db-5", "0c:c4:7a:00:01:05")
    closed.approve_until_unix = NOW
    records.append(closed^)
    datas.append("0c:c4:7a:00:01:05")
    kinds.append(Int(Waits.CLOSED))

    whys.append("a host id that breaks its rule")
    records.append(_open_record("Not_A_Host", "0c:c4:7a:00:01:06"))
    datas.append("0c:c4:7a:00:01:06")
    kinds.append(Int(Waits.BAD_RECORD))

    whys.append("a role that breaks its rule")
    var bad_role = _open_record("db-7", "0c:c4:7a:00:01:07")
    bad_role.role = "9lives"
    records.append(bad_role^)
    datas.append("0c:c4:7a:00:01:07")
    kinds.append(Int(Waits.BAD_RECORD))

    whys.append("the request claims no BMC MAC the record holds")
    var inexact = _open_record("db-8", "0c:c4:7a:00:01:08")
    inexact.bmc_mac = BMC
    records.append(inexact^)
    datas.append("0c:c4:7a:00:01:08")
    kinds.append(Int(Waits.INEXACT))

    for i in range(len(whys)):
        var key = _post(rig, whys[i], datas[i], "")
        var before = len(rig.enrollment.store.recorded_approvals())

        var done = _tried(rig, key, _records(records[i]))

        assert_equal(_waits(done), kinds[i], whys[i] + ": " + _described(done))
        assert_equal(_state(rig, key), "pending", whys[i])
        assert_equal(len(rig.enrollment.store.recorded_approvals()), before, whys[i])

    var key = _post(rig, "m-ok", "0c:c4:7a:01:ff:01", BMC)
    var good = _open_record("db-ok", "0c:c4:7a:01:ff:01")
    good.bmc_mac = BMC
    var done = _tried(rig, key, _records(good))
    assert_equal(_described(done), "approved")
    assert_equal(done.approved.value().host_id.as_str(), "db-ok")
    assert_equal(_state(rig, key), "approved")


# Proves: more than one record matching a request is ambiguous, and a request the store does not hold, one already approved,
# a renewal and a duplicate claim each wait with the reason of their own; none of them is approved by an open record that
# matches it.
# Catches: a request that is not plainly pending approved by a record, or answered with another request's reason.
def test_an_ambiguous_match_and_a_request_that_is_not_plainly_pending_wait() raises:
    var rig = Rig[MemoryRecords].memory()
    var both = HostKey.new()
    _ = rig.enrollment.enroll(_claiming(both, "m-both", _strings("0c:c4:7a:02:00:01", "0c:c4:7a:02:00:02"), ""))
    var two = _records(_open_record("db-1", "0c:c4:7a:02:00:01"), _open_record("db-2", "0c:c4:7a:02:00:02"))
    assert_equal(_waits(_tried(rig, both, two)), Int(Waits.AMBIGUOUS))

    var unknown = HostKey.new()
    assert_equal(_waits(_tried(rig, unknown, two)), Int(Waits.NOT_PENDING))

    var approved = _post(rig, "m-approved", "0c:c4:7a:02:00:03", "")
    _ = approve(rig.enrollment, approval(approved, "s-approved"), _none(), "operator")
    assert_equal(
        _waits(_tried(rig, approved, _records(_open_record("db-3", "0c:c4:7a:02:00:03")))), Int(Waits.NOT_PENDING)
    )

    var renewing = HostKey.new()
    _ = enrolled(rig, renewing, "m-renew", "s6")
    var renewal = _claiming(renewing, "m-renew", _strings("0c:c4:7a:02:00:04"), "")
    renewal.renewal_of = "s6"
    _ = rig.enrollment.enroll(renewal)
    assert_equal(
        _waits(_tried(rig, renewing, _records(_open_record("db-4", "0c:c4:7a:02:00:04")))), Int(Waits.RENEWAL)
    )

    var holder = _post(rig, "m-holder", "0c:c4:7a:02:00:05", "")
    _ = approve(rig.enrollment, approval(holder, "s-holder"), _none(), "operator")
    var copy = _post(rig, "m-copy", "0c:c4:7a:02:00:05", "")
    assert_equal(_state(rig, copy), "duplicate_claim")
    assert_equal(
        _waits(_tried(rig, copy, _records(_open_record("db-5", "0c:c4:7a:02:00:05")))), Int(Waits.DUPLICATE_CLAIM)
    )


# Proves: two pending requests that match one record contest it, and neither is approved by it: both wait `contested` and
# both stay pending.
# Catches: a contested record that approves the first request it is asked about.
def test_a_contested_record_approves_neither_of_its_requests() raises:
    var rig = Rig[MemoryRecords].memory()
    var first = _post(rig, "m-1", "0c:c4:7a:03:00:01", "")
    var second = _post(rig, "m-2", "0c:c4:7a:03:00:01", "")
    var records = _records(_open_record("db-1", "0c:c4:7a:03:00:01"))

    assert_equal(_waits(_tried(rig, first, records)), Int(Waits.CONTESTED))
    assert_equal(_state(rig, first), "pending")
    assert_equal(_waits(_tried(rig, second, records)), Int(Waits.CONTESTED))
    assert_equal(_state(rig, second), "pending")


# Proves: the store's checks under its lock are the operator's: a host id another key holds leaves the request pending as
# `host_id_taken`, and a denied one as `denied`; the refusal is the outcome and nothing is approved.
# Catches: an auto approval that takes a host id another key holds or one that is denied.
def test_a_refusal_of_the_store_leaves_the_request_pending_with_its_refusal() raises:
    var rig = Rig[MemoryRecords].memory()
    var holder = HostKey.new()
    _ = enrolled(rig, holder, "m-holder", "db-1")
    var taken = _post(rig, "m-1", "0c:c4:7a:04:00:01", "")
    var done = _tried(rig, taken, _records(_open_record("db-1", "0c:c4:7a:04:00:01")))
    assert_equal(_waits(done), Int(Waits.REFUSED), _described(done))
    assert_equal(token_of(done.waits.refusal), "host_id_taken")

    assert_true(deny(rig.enrollment.store, host_id("db-2")))
    var denied = _post(rig, "m-2", "0c:c4:7a:04:00:02", "")
    done = _tried(rig, denied, _records(_open_record("db-2", "0c:c4:7a:04:00:02")))
    assert_equal(_waits(done), Int(Waits.REFUSED), _described(done))
    assert_equal(token_of(done.waits.refusal), "denied")
    assert_equal(_state(rig, taken), "pending")
    assert_equal(_state(rig, denied), "pending")


# Proves: a store that fails at any one operation of the approval never leaves it half done: every operation of a successful
# approval is made to fail in turn, and each time the outcome is the request unreadable or the store refusing (`store_failed`),
# never an approval; the request is pending, or, when the failing operation came after the write that approved it, approved,
# and a second try finds it so (`not_pending`) or approves it; both outcomes happen.
# Catches: a failure of the store taken for an approval, or a half written approval that a second try cannot finish.
def test_a_store_that_fails_at_any_operation_leaves_the_request_pending() raises:
    var counted = MemoryRecords()
    var counting = Rig[MemoryRecords].over(counted.copy(), NOW)
    var key = _post(counting, "m-1", "0c:c4:7a:05:00:01", "")
    var at = counted.count()
    var succeeded = _tried(counting, key, _records(_open_record("db-1", "0c:c4:7a:05:00:01")))
    assert_equal(_described(succeeded), "approved")
    var operations = counted.count() - at
    assert_true(operations >= 3, String(operations))

    var refused = 0
    var unreadable = 0
    for n in range(1, operations + 1):
        var records = MemoryRecords()
        var rig = Rig[MemoryRecords].over(records.copy(), NOW)
        var one = _post(rig, "m-1", "0c:c4:7a:05:00:01", "")
        var held = _records(_open_record("db-1", "0c:c4:7a:05:00:01"))

        records.fail_at(records.count() + n)
        var done = _tried(rig, one, held)

        var what = _described(done)
        assert_true(_waits(done) >= 0, String("operation ") + String(n) + " failed and the request was approved")
        if what == "refused store_failed":
            refused += 1
        else:
            assert_equal(what, "unreadable", String("operation ") + String(n))
            unreadable += 1
        var state = _state(rig, one)
        var again = _tried(rig, one, held)
        if state == "pending":
            assert_equal(_described(again), "approved", String("operation ") + String(n))
        else:
            assert_equal(state, "approved", String("operation ") + String(n))
            assert_equal(_waits(again), Int(Waits.NOT_PENDING), String("operation ") + String(n))
    assert_true(refused > 0, "a write that fails is a refusal of the store")
    assert_true(unreadable > 0, "a read that fails is an unreadable request")


# Proves: trying the requests that match one record reaches those, in the store's order, and no other: a request that matches
# another record is left alone, and a store whose requests cannot be listed tries none.
# Catches: a record that approves a request it does not match, or a listing that fails taken for an empty one that is then
# not tried again.
def test_only_the_requests_that_match_the_record_are_tried() raises:
    var records = MemoryRecords()
    var rig = Rig[MemoryRecords].over(records.copy(), NOW)
    var mine = _post(rig, "m-1", "0c:c4:7a:06:00:01", "")
    var other = _post(rig, "m-2", "0c:c4:7a:06:00:02", "")
    var held = _records(_open_record("db-1", "0c:c4:7a:06:00:01"), _open_record("db-2", "0c:c4:7a:06:00:02"))

    records.fail_at(records.count() + 1)
    assert_equal(len(approve_matching(rig.enrollment, held[0], _none(), held, NOW)), 0)
    assert_equal(_state(rig, mine), "pending")

    var tried = approve_matching(rig.enrollment, held[0], _none(), held, NOW)
    assert_equal(len(tried), 1)
    assert_equal(_described(tried[0]), "approved")
    assert_true(tried[0].approved.value().request.request_id == mine.key_hash())
    assert_equal(_state(rig, mine), "approved")
    assert_equal(_state(rig, other), "pending")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
