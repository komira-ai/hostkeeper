# =============================================================================
# test_store_heartbeat.mojo -- the first heartbeat and the first serving heartbeat the coordinator accepted from an approved
# host, the duplicate mark beside them, and the host group the host record keeps.
# =============================================================================
#
# Ports, over `MemoryRecords`, crates/hostkeeper-enrollment/tests/first_heartbeat.rs (all but the file-corruption test),
# tests/first_serving.rs (all but the file-corruption test) and tests/membership.rs (all five).
#
# Not ported, and why:
#   first_heartbeat.rs `a_host_file_that_cannot_be_read_is_refused` and first_serving.rs
#     `a_host_file_that_cannot_be_read_is_refused_its_serving_time`: they write the byte 0xff over a host file; the fake
#     holds typed records, so a record that does not decode cannot be written to it (the Postgres store's own tests cover
#     that refusal).
# Re-expressed: a store "opened again over the same files" is a second store over a copy of the records handle; "touches no
# file" is `MemoryRecords.count()` (every call to the records is counted) not moving; the failure of the third file-system
# operation (lock, read, write) is `MemoryRecords.fail_at` at the third operation (lock, host, commit); "no host file is
# made" is the records' `host` read answering none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_proto

from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import HostId
from hostkeeper_enrollment.rows import EnrolledHost, Membership
from hostkeeper_enrollment.store_approve import ApprovalRecord, approve, approve_recorded
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_errors import StoreError as EnrollStoreError
from hostkeeper_enrollment.store_issue import issue
from hostkeeper_enrollment.store_post import post
from hostkeeper_enrollment.store_reject import deny
from hostkeeper_enrollment.record_key import MacNonceHash
from hostkeeper_enrollment.store_running import (
    note_heartbeat,
    note_serving,
    report_live,
    set_membership,
)
from hostkeeper_enrollment.testing import (
    NOW,
    HostKey,
    SettableClock,
    decision,
    fixture_ca,
    host_id,
    new_request,
    renewal_request,
)

comptime Store = EnrollmentStore[MemoryRecords]


def _store(records: MemoryRecords) -> Store:
    """A store over the records: a second one over a copy of the handle is the same store opened again."""
    return Store(records.copy())


def _enroll(mut store: Store, key: HostKey, machine: String, host: String, replace: Bool) raises:
    """Posts and approves `key`'s request from `machine` as `host`, taking the id over when `replace`."""
    var id = post(store, new_request(key, machine), NOW).view.request_id.copy()
    _ = approve(store, id, key.key_hash(), decision(host, replace), NOW)


def _enrolled(mut store: Store, host: String) raises -> EnrolledHost:
    var held = store.enrolled_host(host_id(host))
    if not held:
        raise Error("not enrolled: " + host)
    return held.take()


def _first(mut store: Store, host: String) raises -> Optional[UInt64]:
    """The first heartbeat time `store` answers for `host`."""
    return _enrolled(store, host).first_heartbeat_unix.copy()


def _serving(mut store: Store, host: String) raises -> Optional[UInt64]:
    """The first serving heartbeat time `store` answers for `host`."""
    return _enrolled(store, host).first_serving_unix.copy()


def _assert_at(got: Optional[UInt64], want: UInt64, label: String) raises:
    assert_true(Bool(got), label)
    assert_equal(got.value(), want, label)


def _assert_none(got: Optional[UInt64], label: String) raises:
    assert_false(Bool(got), label)


def _beat_fails(mut store: Store, host: String, now: UInt64) raises -> Bool:
    """Whether noting the first heartbeat fails with the failure the fake was told to inject."""
    try:
        note_heartbeat(store, host_id(host), now)
    except e:
        return "injected failure at operation" in String(e)
    return False


def _serving_fails(mut store: Store, host: String, now: UInt64) raises -> Bool:
    try:
        note_serving(store, host_id(host), now)
    except e:
        return "injected failure at operation" in String(e)
    return False


# Proves: no time is answered before the first heartbeat; the first heartbeat's time is written once (a later heartbeat does
# not replace it), is not given to another host, and is read by a second store over the same records, which does not move it.
# Catches: no time before the first heartbeat, the time of a later heartbeat replacing the first, a time noted for one host
# given to another, and a time kept in memory only.
def test_the_first_heartbeat_is_written_once_and_read_by_a_second_store() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    _enroll(store, HostKey.new(), "m-2", "web-2", False)
    _assert_none(_first(store, "web-1"), "not heard yet")

    note_heartbeat(store, host_id("web-1"), NOW + 60)
    note_heartbeat(store, host_id("web-1"), NOW + 75)
    _assert_at(_first(store, "web-1"), NOW + 60, "the first time")
    _assert_none(_first(store, "web-2"), "another host")

    var reopened = _store(records)
    note_heartbeat(reopened, host_id("web-1"), NOW + 90)
    _assert_at(_first(reopened, "web-1"), NOW + 60, "a second store")


# Proves: a renewal's repost changes nothing, and each approval of the host id, by a renewal or by a new key that takes the
# id over, clears the first heartbeat, which is then noted again with the time of the heartbeat after it.
# Catches: a re-enrollment keeping the first heartbeat of the approval before.
def test_every_approval_of_the_host_clears_the_first_heartbeat() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var store = _store(MemoryRecords())
    var key = HostKey.new()
    _enroll(store, key, "m-1", "web-1", False)
    var web = host_id("web-1")
    note_heartbeat(store, web, NOW + 60)

    _ = issue(store, ca, key.key_hash())
    var renewing = post(store, renewal_request(key, "m-1", "web-1"), NOW + 100)
    _assert_at(_first(store, "web-1"), NOW + 60, "a repost changes nothing")
    _ = approve(store, renewing.view.request_id, key.key_hash(), decision("web-1", False), NOW + 100)
    _assert_none(_first(store, "web-1"), "after a renewal")
    note_heartbeat(store, web, NOW + 200)
    _assert_at(_first(store, "web-1"), NOW + 200, "noted again")

    _enroll(store, HostKey.new(), "m-9", "web-1", True)
    _assert_none(_first(store, "web-1"), "after a new key")
    note_heartbeat(store, web, NOW + 300)
    _assert_at(_first(store, "web-1"), NOW + 300, "noted again")


# Proves: a heartbeat of a host id never approved is accepted and records nothing: no host record is made and the host is not
# enrolled.
# Catches: a heartbeat of a host id never approved (an updater of the farm CA, or a pending request) refused, or making a host
# record for it.
def test_a_host_never_approved_records_nothing() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _ = post(store, new_request(HostKey.new(), "m-1"), NOW)
    note_heartbeat(store, host_id("web-1"), NOW + 60)
    assert_false(Bool(records.host(host_id("web-1"))))
    assert_false(Bool(store.enrolled_host(host_id("web-1"))))


# Proves: the duplicate mark (written into the same host record by `report_live`) keeps the first heartbeat, and the first
# heartbeat keeps the duplicate mark, whichever is written first.
# Catches: a duplicate mark losing the first heartbeat, and the first heartbeat losing the duplicate mark.
def test_the_duplicate_mark_and_the_first_heartbeat_keep_each_other() raises:
    var store = _store(MemoryRecords())
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    var web = host_id("web-1")
    assert_false(report_live(store, web, "m-1", NOW + 10))
    note_heartbeat(store, web, NOW + 10)
    assert_true(report_live(store, web, "m-2", NOW + 20))
    _assert_at(_first(store, "web-1"), NOW + 10, "the mark kept the time")

    _enroll(store, HostKey.new(), "m-3", "web-3", False)
    var other = host_id("web-3")
    _ = report_live(store, other, "m-3", NOW + 10)
    assert_true(report_live(store, other, "m-4", NOW + 20))
    note_heartbeat(store, other, NOW + 30)
    assert_true(store.is_duplicate(other, NOW + 30))
    _assert_at(_first(store, "web-3"), NOW + 30, "the time kept the mark")


# Proves: a heartbeat after the first touches the records not at all (the fake's count of calls does not move); a first write
# that fails is not remembered as written; an approval of the host id forgets it, so the next first heartbeat is written; a
# second store reads the record once and then answers from memory.
# Catches: every heartbeat after the first taking the store's lock and reading the host record, and a host remembered as heard
# past an approval (its next first heartbeat never written) or past a write that failed (never written at all).
def test_a_heartbeat_after_the_first_touches_no_record_until_the_host_is_approved_again() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    var web = host_id("web-1")

    # Noting takes the lock (1), reads the host record (2), then writes it anew (3): that fails.
    records.fail_at(records.count() + 3)
    assert_true(_beat_fails(store, "web-1", NOW + 50))
    _assert_none(_first(store, "web-1"), "not written")
    note_heartbeat(store, web, NOW + 60)
    var before = records.count()
    note_heartbeat(store, web, NOW + 75)
    assert_equal(records.count(), before, "answered from memory")
    _assert_at(_first(store, "web-1"), NOW + 60, "the first time")

    _enroll(store, HostKey.new(), "m-9", "web-1", True)
    note_heartbeat(store, web, NOW + 300)
    _assert_at(_first(store, "web-1"), NOW + 300, "after an approval")

    var reopened = _store(records)
    note_heartbeat(reopened, web, NOW + 400)
    before = records.count()
    note_heartbeat(reopened, web, NOW + 415)
    assert_equal(records.count(), before, "remembered after one read")
    _assert_at(_first(reopened, "web-1"), NOW + 300, "the first time")


# Proves: no serving time is answered before the host serves; the first serving heartbeat's time is written once beside the
# first heartbeat (a later report does not replace it), is not given to another host, is kept by a second store over the
# records, and neither the duplicate mark nor the first heartbeat is lost to it, nor it to them.
# Catches: a time before the host served, a later report replacing the first, a time noted for one host given to another, a
# time kept in memory only, and the serving time written over the first heartbeat or the duplicate mark, or they over it.
def test_the_first_serving_heartbeat_is_written_once_beside_the_first_heartbeat() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    _enroll(store, HostKey.new(), "m-2", "web-2", False)
    var web = host_id("web-1")
    note_heartbeat(store, web, NOW + 60)
    _assert_at(_first(store, "web-1"), NOW + 60, "heard")
    _assert_none(_serving(store, "web-1"), "not serving")

    note_serving(store, web, NOW + 120)
    note_serving(store, web, NOW + 135)
    _assert_at(_first(store, "web-1"), NOW + 60, "the first heartbeat is kept")
    _assert_at(_serving(store, "web-1"), NOW + 120, "the first serving report")
    _assert_none(_first(store, "web-2"), "another host")
    _assert_none(_serving(store, "web-2"), "another host")

    assert_false(report_live(store, web, "m-1", NOW + 140))
    assert_true(report_live(store, web, "m-9", NOW + 150))
    var reopened = _store(records)
    note_serving(reopened, web, NOW + 200)
    note_heartbeat(reopened, web, NOW + 200)
    _assert_at(_first(reopened, "web-1"), NOW + 60, "a second store")
    _assert_at(_serving(reopened, "web-1"), NOW + 120, "a second store")
    assert_true(reopened.is_duplicate(web, NOW + 200), "the mark kept")


# Proves: a renewal's repost changes nothing, and each approval of the host id, by a renewal or by a new key that takes the
# id over, clears the first serving heartbeat, which is then noted again with the time of the report after it.
# Catches: a re-enrollment keeping the serving time of the approval before, in the record or in memory.
def test_every_approval_of_the_host_clears_the_first_serving_heartbeat() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var store = _store(MemoryRecords())
    var key = HostKey.new()
    _enroll(store, key, "m-1", "web-1", False)
    var web = host_id("web-1")
    note_serving(store, web, NOW + 60)

    _ = issue(store, ca, key.key_hash())
    var renewing = post(store, renewal_request(key, "m-1", "web-1"), NOW + 100)
    _assert_at(_serving(store, "web-1"), NOW + 60, "a repost")
    _ = approve(store, renewing.view.request_id, key.key_hash(), decision("web-1", False), NOW + 100)
    _assert_none(_serving(store, "web-1"), "after a renewal")
    note_serving(store, web, NOW + 200)
    _assert_at(_serving(store, "web-1"), NOW + 200, "noted again")

    _enroll(store, HostKey.new(), "m-9", "web-1", True)
    _assert_none(_serving(store, "web-1"), "after a new key")
    note_serving(store, web, NOW + 300)
    _assert_at(_serving(store, "web-1"), NOW + 300, "noted again")


# Proves: a serving report of a host id never approved is accepted and writes no host record.
# Catches: a report of a host id never approved refused, or making a host record for it.
def test_a_host_never_approved_records_no_serving_time() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _ = post(store, new_request(HostKey.new(), "m-1"), NOW)
    note_serving(store, host_id("web-1"), NOW + 60)
    assert_false(Bool(records.host(host_id("web-1"))))


# Proves: a serving report after the first touches the records not at all; a first write that fails is not remembered as
# written; an approval of the host id forgets it, so the next serving time is written.
# Catches: every report after the first taking the store's lock and reading the host record, and a host remembered as serving
# past a write that failed (never written at all) or past an approval (its next serving time never written).
def test_a_report_after_the_first_touches_no_record_until_the_host_is_approved_again() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    var web = host_id("web-1")

    # Noting takes the lock (1), reads the host record (2), then writes it anew (3): that fails.
    records.fail_at(records.count() + 3)
    assert_true(_serving_fails(store, "web-1", NOW + 50))
    _assert_none(_serving(store, "web-1"), "not written")
    note_serving(store, web, NOW + 60)
    var before = records.count()
    note_serving(store, web, NOW + 75)
    assert_equal(records.count(), before, "answered from memory")
    _assert_at(_serving(store, "web-1"), NOW + 60, "the first time")

    _enroll(store, HostKey.new(), "m-9", "web-1", True)
    note_serving(store, web, NOW + 300)
    _assert_at(_serving(store, "web-1"), NOW + 300, "after an approval")


# The approval record of `alice` at the time every approval of these tests carries.
def _alice() -> ApprovalRecord:
    return ApprovalRecord(
        String("alice"), UInt64(1_800_000_000), String("new rack"), Optional[MacNonceHash](), Optional[UInt64]()
    )


def _store_with(records: MemoryRecords, names: List[String]) raises -> Store:
    """A store over `records` with the hosts `names` approved, in that order."""
    var store = _store(records)
    for n in range(len(names)):
        var key = HostKey.new()
        var id = post(store, new_request(key, "m-" + String(n)), 1).view.request_id.copy()
        _ = approve_recorded(store, id, key.key_hash(), decision(names[n], False), _alice())
    return store^


def _names1(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _names2(a: String, b: String) -> List[String]:
    var out = _names1(a)
    out.append(b)
    return out^


def _names3(a: String, b: String, c: String) -> List[String]:
    var out = _names2(a, b)
    out.append(c)
    return out^


def _assert_membership(got: Membership, group: String, moving_from: Optional[String], label: String) raises:
    assert_equal(got.host_group, group, label)
    assert_equal(Bool(got.moving_from), Bool(moving_from), label)
    if moving_from:
        assert_equal(got.moving_from.value(), moving_from.value(), label)


def _assert_held(mut store: Store, host: HostId, group: String, moving_from: Optional[String], label: String) raises:
    var got = store.membership(host)
    assert_true(Bool(got), label)
    _assert_membership(got.value(), group, moving_from, label)


def _moving(from_group: String) -> Optional[String]:
    return Optional[String](from_group)


def _not_moving() -> Optional[String]:
    return Optional[String]()


# Proves: a host just approved is in no group and not moving; a write puts it in the group `web`, moving from none, and
# answers the membership it held; the next write, to `db` moving from `web`, answers that; a write that ends the move (no
# `moving_from`) leaves the group. Each is read back by `membership` and by `enrolled_host`.
# Catches: a group that is not kept, a previous membership answered wrong (a caller writing it back would restore the wrong
# group), or a move that cannot be ended.
def test_a_write_changes_the_group_and_the_move_and_answers_what_was_there() raises:
    var records = MemoryRecords()
    var store = _store_with(records, _names1("db-1"))
    var host = host_id("db-1")
    _assert_held(store, host, "", _not_moving(), "just approved")

    var before = set_membership(store, host, "web", _moving(""))
    assert_true(Bool(before))
    _assert_membership(before.value(), "", _not_moving(), "what was there")
    _assert_held(store, host, "web", _moving(""), "moving from none")
    var enrolled = _enrolled(store, "db-1")
    assert_equal(enrolled.host_group, "web")
    assert_true(Bool(enrolled.moving_from))
    assert_equal(enrolled.moving_from.value(), "")

    before = set_membership(store, host, "db", _moving("web"))
    assert_true(Bool(before))
    _assert_membership(before.value(), "web", _moving(""), "what was there")

    before = set_membership(store, host, "db", _not_moving())
    assert_true(Bool(before))
    _assert_membership(before.value(), "db", _moving("web"), "what was there")
    _assert_held(store, host, "db", _not_moving(), "the move ended")


# Proves: a write of the group changes the host record's `host_group` and `moving_from` and no other field: the key, the
# machine, the role, the services, the first-heartbeat time and the generation of the host's facts are as they were.
# Catches: a write that rebuilds the record and loses a time or the key, or one that raises the facts' generation, which is
# another change's.
def test_a_write_of_the_group_changes_no_other_field_of_the_host_record() raises:
    var records = MemoryRecords()
    var store = _store_with(records, _names1("db-1"))
    var host = host_id("db-1")
    note_heartbeat(store, host, 1_800_000_050)
    var before = records.host(host).value().copy()

    _ = set_membership(store, host, "web", _moving(""))

    var after = records.host(host).value().copy()
    var masked = after.copy()
    masked.host_group = String()
    masked.moving_from = Optional[String]()
    var masked_bytes = encode_proto(masked)
    var before_bytes = encode_proto(before)
    assert_equal(len(masked_bytes), len(before_bytes))
    for i in range(len(masked_bytes)):
        assert_equal(masked_bytes[i], before_bytes[i])
    assert_equal(after.first_heartbeat_unix.value(), UInt64(1_800_000_050))
    assert_equal(Bool(after.facts_generation), Bool(before.facts_generation))
    assert_equal(after.host_group, "web")


# Proves: a host id never approved and a host denied have no membership, and a write for either is refused naming the host
# (`no host <id> was approved`) and writes nothing.
# Catches: a denied host moved into a group (it would be counted in it), or a write that makes a host record for an id never
# approved.
def test_a_host_never_approved_or_denied_has_no_group_to_read_or_write() raises:
    var records = MemoryRecords()
    var store = _store_with(records, _names2("db-1", "db-2"))
    _ = deny(store, host_id("db-2"))

    var names = _names2("db-2", "db-9")
    for name in names:
        var host = host_id(name)
        assert_false(Bool(store.membership(host)), name)
        var refused = Optional[EnrollStoreError]()
        try:
            _ = set_membership(store, host, "web", _not_moving())
        except e:
            refused = Optional[EnrollStoreError](e^)
        assert_true(Bool(refused), name)
        assert_equal(refused.value().kind, EnrollStoreError.NO_HOST, name)
        assert_equal(String(refused.value()), "no host " + name + " was approved", name)
    assert_equal(records.host(host_id("db-2")).value().host_group, "")
    assert_false(Bool(records.host(host_id("db-9"))))


# Proves: `memberships` lists every enrolled host by host id with its group and move, a denied host left out.
# Catches: a count of a group's hosts that includes a retired host, or a list out of order.
def test_memberships_list_the_enrolled_hosts_by_id_with_their_groups() raises:
    var records = MemoryRecords()
    var store = _store_with(records, _names3("db-2", "db-1", "db-3"))
    _ = set_membership(store, host_id("db-1"), "web", _moving("db"))
    _ = set_membership(store, host_id("db-2"), "db", _not_moving())
    _ = deny(store, host_id("db-3"))

    var listed = store.memberships()
    assert_equal(len(listed), 2)
    assert_equal(listed[0][0].as_str(), "db-1")
    _assert_membership(listed[0][1], "web", _moving("db"), "db-1")
    assert_equal(listed[1][0].as_str(), "db-2")
    _assert_membership(listed[1][1], "db", _not_moving(), "db-2")


def _fails_with_injection(mut store: Store, host: HostId, which: Int) raises -> Bool:
    """Whether a read or a write of the membership fails with the injected failure: 0 `membership`, 1 `memberships`, 2 `set_membership`."""
    try:
        if which == 0:
            _ = store.membership(host)
        elif which == 1:
            _ = store.memberships()
        else:
            _ = set_membership(store, host, "web", _not_moving())
    except e:
        return "injected failure at operation" in String(e)
    return False


# Proves: a read or write that fails in the records is an error from each of `membership`, `memberships` and
# `set_membership`, whichever of its steps (2, 3 and 4 calls to the records) fails, and a failed write leaves the host's
# group as it was.
# Catches: a failed read taken for a host in no group, or a half-made write.
def test_a_failing_record_is_an_error_and_a_failed_write_changes_nothing() raises:
    var records = MemoryRecords()
    var store = _store_with(records, _names1("db-1"))
    var host = host_id("db-1")

    for step in range(1, 3):
        records.fail_at(records.count() + step)
        assert_true(_fails_with_injection(store, host, 0), "membership step " + String(step))
    for step in range(1, 4):
        records.fail_at(records.count() + step)
        assert_true(_fails_with_injection(store, host, 1), "memberships step " + String(step))
    for step in range(1, 5):
        records.fail_at(records.count() + step)
        assert_true(_fails_with_injection(store, host, 2), "set_membership step " + String(step))
    records.fail_at(0)
    _assert_held(store, host, "", _not_moving(), "a failed write changed nothing")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
