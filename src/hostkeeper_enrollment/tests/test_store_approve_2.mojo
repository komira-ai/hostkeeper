# =============================================================================
# test_store_approve_2.mojo -- what the enrollment store holds and answers for a host:
# `held`, the enrolled host with its claims and approval time, the records the store
# refuses, and a host record of the release before.
# =============================================================================
#
# The second half of the port of the approval tests (the first is test_store_approve.
# mojo, whose header says how files became records): crates/hostkeeper-enrollment/
# tests/held.rs (all three), tests/enrolled.rs (both) and, at the level of records,
# tests/files.rs (`an_inconsistent_store_file_is_refused`, `a_host_whose_request_is_
# missing_is_refused_at_deny`, `a_host_file_of_the_release_before_takes_its_first_
# heartbeat`), which the contract lists as file mechanics although their assertions are
# about what the store refuses to read and what it keeps when it writes.
#
# Not ported, by reason:
# - enrolled.rs: the `hosts/` directory that cannot be listed and the stray files in it
#   (`README`, `Not_A_Host.pb`): file mechanics.
# - held.rs / enrolled.rs / files.rs: a file holding the single byte 0xff is a file that
#   does not decode; a record is decoded before the store sees it, so each such case is
#   expressed as a record that decodes and breaks an invariant the store checks on read
#   (a 31-byte key hash, an unknown deny state, a request whose key is not its id).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_proto

from hostkeeper_enrollment.issue import Ca
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.record_key import MacNonceHash, Record, Seen
from hostkeeper_enrollment.records import LIVE_WINDOW_SECS
from hostkeeper_enrollment.rows import EnrolledHost, HostHeld, RequestView
from hostkeeper_enrollment.store_approve import (
    ApprovedHost,
    Decision,
    approve,
)
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_errors import (
    ApproveError,
    IssueError,
    REASON_APPROVED_NO_HOST,
    REASON_KEY_HASH_LEN,
    REASON_KEY_NOT_ID,
    StoreError as EnrollStoreError,
)
from hostkeeper_enrollment.store_issue import issue
from hostkeeper_enrollment.store_post import post
from hostkeeper_enrollment.store_reject import deny, retire
from hostkeeper_enrollment.store_running import note_heartbeat, report_live
from hostkeeper_enrollment.testing import (
    HostKey,
    NOW,
    SettableClock,
    approve_with,
    claims,
    decision,
    fixture_ca,
    forget_host,
    forget_request,
    host_id,
    new_request,
    renewal_request,
)
from hostkeeper_enrollment_store.store import (
    Approval,
    Claims,
    Deny,
    DenyState,
    Host,
    Request,
    RequestState,
)

comptime Store = EnrollmentStore[MemoryRecords]


def _store(records: MemoryRecords) -> Store:
    """A store over the records: a second one over a copy of the handle is the same store opened again."""
    return Store(records.copy())


def _put(records: MemoryRecords, record: Record) raises:
    """Writes `record` as it is, the way another release's writer would have left it."""
    var writes = List[Record]()
    writes.append(record.copy())
    records.commit(List[Seen](), writes)


def _snapshot(records: MemoryRecords) raises -> List[List[UInt8]]:
    """Every request and host record, encoded, in the records' order."""
    var out = List[List[UInt8]]()
    var requests = records.requests()
    for i in range(len(requests)):
        out.append(encode_proto(requests[i]))
    var hosts = records.host_ids()
    for i in range(len(hosts)):
        out.append(encode_proto(_host_of(records, hosts[i])))
    return out^


def _view_state(mut store: Store, id: KeyHash, now: UInt64) raises -> String:
    return _view_of(store, id, now).state


def _post(mut store: Store, key: HostKey, machine_id: String, now: UInt64 = NOW) raises -> KeyHash:
    return post(store, new_request(key, machine_id), now).view.request_id.copy()


def _approve_refusal(
    mut store: Store, id: KeyHash, key: KeyHash, decision: Decision, now: UInt64 = NOW
) raises -> ApproveError:
    var caught = Optional[ApproveError]()
    try:
        _ = approve(store, id, key, decision, now)
    except e:
        caught = Optional[ApproveError](e^)
    if not caught:
        raise Error("the approval was admitted")
    return caught.take()


def _recorded_refusal(
    mut store: Store,
    id: KeyHash,
    key: KeyHash,
    decision: Decision,
    who: String,
    at: UInt64 = NOW,
    reason: String = "racked",
) raises -> ApproveError:
    var caught = Optional[ApproveError]()
    try:
        _ = approve_with(
            store, id, key, decision, who, reason, at, Optional[MacNonceHash](), Optional[UInt64]()
        )
    except e:
        caught = Optional[ApproveError](e^)
    if not caught:
        raise Error("the approval was admitted")
    return caught.take()


def _issue_refusal(mut store: Store, ca: Ca[SettableClock], id: KeyHash) raises -> IssueError:
    var caught = Optional[IssueError]()
    try:
        _ = issue(store, ca, id)
    except e:
        caught = Optional[IssueError](e^)
    if not caught:
        raise Error("a certificate was issued")
    return caught.take()


def _enroll(
    mut store: Store, ca: Ca[SettableClock], key: HostKey, machine_id: String, host: String
) raises:
    """Posts, approves as `host` and issues the enrollment of `key`."""
    var id = _post(store, key, machine_id)
    _ = approve(store, id, id, decision(host, False), NOW)
    _ = issue(store, ca, id)


def _in_group(host: String, replace: Bool, group: String) -> Decision:
    var out = decision(host, replace)
    out.host_group = Optional[String](group)
    return out^


def _recorded(
    mut store: Store,
    id: KeyHash,
    key: KeyHash,
    decision: Decision,
    who: String,
    at: UInt64 = NOW,
    reason: String = "racked",
) raises ApproveError -> ApprovedHost:
    """Approves recorded by `who` at `at`, consuming no nonce."""
    return approve_with(
        store, id, key, decision, who, reason, at, Optional[MacNonceHash](), Optional[UInt64]()
    )


def _host_of(records: MemoryRecords, host: HostId) raises -> Host:
    var held = records.host(host)
    if not held:
        raise Error(String("no host record ") + host.as_str())
    return held.take()


def _request_of(records: MemoryRecords, id: KeyHash) raises -> Request:
    var held = records.request(id)
    if not held:
        raise Error(String("no request record ") + id.to_hex())
    return held.take()


def _approval_of(records: MemoryRecords, id: KeyHash) raises -> Approval:
    var request = _request_of(records, id)
    if not request.approved:
        raise Error(String("request ") + id.to_hex() + " holds no approval")
    return request.approved.value().copy()


def _deny_of(records: MemoryRecords, host: HostId) raises -> Deny:
    var held = records.deny(host)
    if not held:
        raise Error(String("no deny record ") + host.as_str())
    return held.take()


def _view_of(mut store: Store, id: KeyHash, now: UInt64) raises -> RequestView:
    var held = store.request(id, now)
    if not held:
        raise Error(String("no request ") + id.to_hex())
    return held.take()


def _role_text(mut store: Store, host: HostId, key: KeyHash) raises -> String:
    """The role the host holds for `key`, or `(none)`."""
    var role = store.host_role_for(host, key)
    if not role:
        return String("(none)")
    return role.value().as_str()


def _enrolled_of(mut store: Store, host: HostId) raises -> EnrolledHost:
    var held = store.enrolled_host(host)
    if not held:
        raise Error(String("not enrolled: ") + host.as_str())
    return held.take()


def _is_host(held: Optional[HostId], text: String) -> Bool:
    if not held:
        return False
    return held.value().as_str() == text


def _is_waiting(state: String) -> Bool:
    return state == "pending" or state == "duplicate_claim"


# Proves: a host's role is read for an approved host; a host id never approved reads
# as none; and a host record whose role is outside the role grammar is refused as
# corrupt, never read as a valid role.
# Catches: the role of an approved host not read back, a host id never approved read
# as one, and a host record whose role is outside the grammar read as valid.
def test_an_approved_host_has_its_role_and_a_broken_role_is_refused() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    var id = post(store, new_request(key, "machine-1"), 1).view.request_id.copy()
    _ = approve(store, id, key.key_hash(), decision("web-1", False), 1)
    var web = host_id("web-1")
    assert_equal(_role_text(store, web, key.key_hash()), "web")
    assert_false(store.host_role_for(host_id("web-2"), key.key_hash()))

    # A role outside the grammar.
    var broken = _host_of(records, web)
    broken.role = "Bad_Role"
    _put(records, Record.of_host(web, broken))
    var caught = Optional[EnrollStoreError]()
    var key_hash = key.key_hash()
    var reopened = _store(records)
    try:
        _ = reopened.host_role_for(web, key_hash)
    except e:
        caught = Optional[EnrollStoreError](e^)
    assert_true(Bool(caught))
    assert_equal(caught.value().kind, EnrollStoreError.CORRUPT)


def _approve_new(mut store: Store, machine: String, host: String, replace: Bool) raises:
    """Posts a new key from machine `machine` and approves it as `host`, without a heartbeat."""
    var key = HostKey.new()
    var id = _post(store, key, machine, 1)
    _ = approve(store, id, key.key_hash(), decision(host, replace), 1)


def _held_kinds(store: Store, hosts: List[String]) raises -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(hosts)):
        out.append(store.held(host_id(hosts[i])).kind)
    return out^


# Proves: an id never approved holds nothing; an approved id never heard from is
# approved; a denied id is denied until its retirement is final, then retired, also
# for an id denied before it was ever approved; an id denied and then approved again
# with `replace` is approved; and every answer is the same from the store opened
# again over the same records.
# Catches: `held` read from what the store saw since it opened (a heartbeat, a
# cache), so that a reopened store says "nothing" for a retired or a silent approved
# host; a cleared deny row taken as still denied; and a retiring row taken as retired
# or as nothing.
def test_held_says_none_approved_denied_or_retired_and_survives_reopening() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _approve_new(store, "m-1", "db-1", False)
    _approve_new(store, "m-2", "db-2", False)
    _approve_new(store, "m-3", "db-3", False)
    _approve_new(store, "m-4", "db-4", False)
    _ = deny(store, host_id("db-2"))
    _ = deny(store, host_id("db-3"))
    _ = retire(store, host_id("db-3"))
    _ = deny(store, host_id("db-4"))
    _approve_new(store, "m-5", "db-4", True)
    _ = deny(store, host_id("ahead-1"))  # denied ahead of time
    _ = retire(store, host_id("ahead-2"))  # retired ahead of time

    var hosts = List[String]()
    hosts.append("db-0")
    hosts.append("db-1")
    hosts.append("db-2")
    hosts.append("db-3")
    hosts.append("db-4")
    hosts.append("ahead-1")
    hosts.append("ahead-2")
    var want = List[UInt8]()
    want.append(HostHeld.NONE)
    want.append(HostHeld.APPROVED)
    want.append(HostHeld.DENIED)
    want.append(HostHeld.RETIRED)
    want.append(HostHeld.APPROVED)
    want.append(HostHeld.DENIED)
    want.append(HostHeld.RETIRED)
    assert_equal(_held_kinds(store, hosts), want)
    assert_equal(_held_kinds(_store(records), hosts), want)  # reopened


# Proves: a deny row cleared by an approval whose host record is then missing (an
# approval cut short between its writes) holds nothing.
# Catches: a cleared row read as an approved host with no host record, or as denied.
def test_a_cleared_deny_row_without_a_host_file_holds_nothing() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _approve_new(store, "m-1", "db-1", False)
    _ = deny(store, host_id("db-1"))
    _approve_new(store, "m-2", "db-1", True)
    forget_host(records, host_id("db-1"))
    var hosts = List[String]()
    hosts.append("db-1")
    var want = List[UInt8]()
    want.append(HostHeld.NONE)
    assert_equal(_held_kinds(store, hosts), want)


# Proves: a deny record in a state this release does not know, or a host record whose
# key hash is not 32 bytes, is refused (`holds state 99, which this release does not
# know`; `the key hash is not 32 bytes`) and never answered as "nothing held".
# Catches: an unreadable record answered as "nothing held", which would let a retired
# host's record look free.
def test_an_unreadable_deny_or_host_file_is_refused() raises:
    # A deny row in a state of a later release.
    var records = MemoryRecords()
    var store = _store(records)
    _approve_new(store, "m-1", "db-1", False)
    _ = deny(store, host_id("db-1"))
    var db = host_id("db-1")
    var row = _deny_of(records, db)
    row.state = DenyState(99)
    _put(records, Record.of_deny(db, row))
    var unknown = Optional[EnrollStoreError]()
    try:
        _ = store.held(db)
    except e:
        unknown = Optional[EnrollStoreError](e^)
    assert_true(Bool(unknown))
    assert_equal(unknown.value().kind, EnrollStoreError.UNKNOWN_STATE)
    assert_equal(unknown.value().number, UInt64(99))
    assert_equal(
        String(unknown.value()),
        "memory/deny/db-1 holds state 99, which this release does not know",
    )

    # A host record whose key hash is cut short.
    var records_2 = MemoryRecords()
    var store_2 = _store(records_2)
    _approve_new(store_2, "m-1", "db-1", False)
    _ = deny(store_2, db)
    _approve_new(store_2, "m-2", "db-1", True)
    var host = _host_of(records_2, db)
    host.key_hash = List[UInt8](length=31, fill=UInt8(0))
    _put(records_2, Record.of_host(db, host))
    var short = Optional[EnrollStoreError]()
    try:
        _ = store_2.held(db)
    except e:
        short = Optional[EnrollStoreError](e^)
    assert_true(Bool(short))
    assert_equal(short.value().kind, EnrollStoreError.CORRUPT)
    assert_equal(short.value().detail, REASON_KEY_HASH_LEN)
    assert_equal(
        String(short.value()),
        "memory/hosts/db-1 is not a store file this release reads: the key hash is not 32 bytes",
    )


def _claims_of(n: Int) -> Claims:
    """What the host of machine `m-<n>` claims: two data MACs and a BMC MAC, each its own."""
    var out = claims(String("m-") + String(n))
    out.addresses.append(String("0c:c4:7a:00:0") + String(n) + ":02")
    out.addresses.append(String("0c:c4:7a:00:0") + String(n) + ":03")
    out.bmc_mac = String("0c:c4:7a:00:0") + String(n) + ":01"
    return out^


def _enroll_claimed(
    mut store: Store, key: HostKey, n: Int, host: String, at: UInt64
) raises -> KeyHash:
    """Posts `key`'s request from machine `m-<n>`, claiming `_claims_of(n)`, and approves it as `host`, recorded by `alice` at `at`."""
    var request = new_request(key, String("m-") + String(n))
    request.claims = _claims_of(n)
    var id = post(store, request, 1).view.request_id.copy()
    _ = _recorded(
        store, id, key.key_hash(), decision(host, False), "alice", at, "new rack"
    )
    return id^


def _assert_enrolled(held: Optional[EnrolledHost], host: String, n: Int, at: UInt64) raises:
    assert_true(Bool(held), host)
    var got = held.value().copy()
    assert_equal(got.host_id.as_str(), host)
    assert_equal(encode_proto(got.claims), encode_proto(_claims_of(n)))
    assert_equal(got.approved_unix, at)
    assert_false(got.first_heartbeat_unix)
    assert_false(got.first_serving_unix)
    assert_equal(got.role.as_str(), "web")
    assert_equal(got.host_group, "")
    assert_false(got.moving_from)
    assert_false(got.running)
    assert_false(got.running_unix)
    assert_false(got.bmc)


# Proves: an approved host is enrolled with the claims of the request its key was
# approved from and that approval's time; a pending request and a host id never
# approved are not enrolled; a denied host is no longer answered; an approval
# recorded without an approver answers time 0; and the list of every host is in
# host-id order.
# Catches: an approved host answered without its claims or with another time than its
# approval's, a pending request or an unknown id answered as enrolled, a denied host
# still answered, and an approval recorded without an approver answered with a time.
def test_an_approved_host_is_enrolled_with_its_claims_and_approval_time() raises:
    var store = _store(MemoryRecords())
    _ = _enroll_claimed(store, HostKey.new(), 2, "db-2", 1_800_000_200)
    _ = _enroll_claimed(store, HostKey.new(), 1, "db-1", 1_800_000_100)
    var pending = new_request(HostKey.new(), "m-3")
    pending.claims = _claims_of(3)
    _ = post(store, pending, 1)
    var plain = HostKey.new()
    var plain_request = new_request(plain, "m-4")
    plain_request.claims = _claims_of(4)
    var id = post(store, plain_request, 1).view.request_id.copy()
    _ = approve(store, id, plain.key_hash(), decision("db-4", False), 1)  # without a record
    _ = _enroll_claimed(store, HostKey.new(), 5, "db-5", 1_800_000_500)
    _ = deny(store, host_id("db-5"))

    _assert_enrolled(store.enrolled_host(host_id("db-1")), "db-1", 1, 1_800_000_100)
    _assert_enrolled(store.enrolled_host(host_id("db-4")), "db-4", 4, 0)
    assert_false(store.enrolled_host(host_id("db-3")))
    assert_false(store.enrolled_host(host_id("db-5")))
    var all = store.enrolled_hosts()
    assert_equal(len(all), 3)
    assert_equal(all[0].host_id.as_str(), "db-1")
    assert_equal(all[0].approved_unix, UInt64(1_800_000_100))
    assert_equal(all[1].host_id.as_str(), "db-2")
    assert_equal(all[1].approved_unix, UInt64(1_800_000_200))
    assert_equal(all[2].host_id.as_str(), "db-4")
    assert_equal(all[2].approved_unix, UInt64(0))
    assert_equal(
        store.enrolled_host_ids().__len__(), 3
    )


def _one_host(records: MemoryRecords) raises -> KeyHash:
    """`db-1` enrolled, recorded; the request id of its key."""
    var store = _store(records)
    return _enroll_claimed(store, HostKey.new(), 1, "db-1", 1_800_000_100)


def _enrolled_refusal(store: Store) raises -> EnrollStoreError:
    var caught = Optional[EnrollStoreError]()
    try:
        _ = store.enrolled_host(host_id("db-1"))
    except e:
        caught = Optional[EnrollStoreError](e^)
    if not caught:
        raise Error("db-1 was answered")
    return caught.take()


# Proves: a host whose request record is gone, whose request, host or deny record
# breaks what the store checks (a request whose key is not the one its id names, a
# host record with a 31-byte key hash, a deny row in an unknown state) is refused,
# for one host and, where the request is gone, for the list of every host; it is
# never answered as not enrolled.
# Catches: a host whose records cannot be read answered as not enrolled (or the list
# answered without it) instead of refused.
def test_a_host_whose_files_cannot_be_read_is_refused() raises:
    var db = host_id("db-1")
    # The request is gone.
    var records = MemoryRecords()
    var id = _one_host(records)
    forget_request(records, id)
    var store = _store(records)
    assert_equal(_enrolled_refusal(store).kind, EnrollStoreError.CORRUPT)
    var listed = Optional[EnrollStoreError]()
    try:
        _ = store.enrolled_hosts()
    except e:
        listed = Optional[EnrollStoreError](e^)
    assert_true(Bool(listed))
    assert_equal(listed.value().kind, EnrollStoreError.CORRUPT)

    # The request names another key than its id does.
    var records_2 = MemoryRecords()
    var id_2 = _one_host(records_2)
    var wrong = _request_of(records_2, id_2)
    wrong.spki_der = List[UInt8](String("another key").as_bytes())
    _put(records_2, Record.of_request(wrong))
    assert_equal(_enrolled_refusal(_store(records_2)).kind, EnrollStoreError.CORRUPT)

    # The host record's key hash is cut short.
    var records_3 = MemoryRecords()
    _ = _one_host(records_3)
    var short = _host_of(records_3, db)
    short.key_hash = List[UInt8](length=31, fill=UInt8(0))
    _put(records_3, Record.of_host(db, short))
    assert_equal(_enrolled_refusal(_store(records_3)).kind, EnrollStoreError.CORRUPT)

    # A deny row in a state this release does not know.
    var records_4 = MemoryRecords()
    _ = _one_host(records_4)
    var row = Deny(UInt32(1), String("db-1"), DenyState(99), List[UInt8]())
    _put(records_4, Record.of_deny(db, row))
    assert_equal(_enrolled_refusal(_store(records_4)).kind, EnrollStoreError.UNKNOWN_STATE)


# Proves: a request record kept under another request's id is refused as corrupt
# (`the request's key is not the one its id names`) by a read of it and by the pending
# list, which reads every request; a host record whose key hash is 31 bytes is refused
# (`the key hash is not 32 bytes`); a request with a `renewal_of` outside the host id
# grammar is corrupt; a request in a state this release does not know (9) is refused
# (`holds state 9, which this release does not know`); and an approved request that
# names no host id cannot be issued (`an approved request names no host id`).
# Catches: a request kept under another id, a host record with a short key hash, a
# renewal or host id outside the grammar, an unknown state and an approval without a
# host id being read as valid.
def test_an_inconsistent_store_record_is_refused() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    var id = _post(store, key, "m-1")
    _ = approve(store, id, id, decision("web-1", False), NOW)
    var request = _request_of(records, id)

    var elsewhere = KeyHash.of_spki(String("another key").as_bytes())
    var misplaced = request.copy()
    misplaced.request_id = elsewhere.as_bytes()
    _put(records, Record.of_request(misplaced))
    var caught = Optional[EnrollStoreError]()
    try:
        _ = _store(records).request(elsewhere, NOW)
    except e:
        caught = Optional[EnrollStoreError](e^)
    assert_true(Bool(caught))
    assert_equal(caught.value().detail, REASON_KEY_NOT_ID)
    assert_equal(
        String(caught.value()),
        String("memory/requests/")
        + elsewhere.to_hex()
        + " is not a store file this release reads: the request's key is not the one its id names",
    )
    # The pending list reads every request, so it is refused too.
    var listed = Optional[EnrollStoreError]()
    try:
        _ = _store(records).pending(NOW)
    except e:
        listed = Optional[EnrollStoreError](e^)
    assert_true(Bool(listed))

    # A `renewal_of` that is not a host id.
    var bad_renewal = request.copy()
    bad_renewal.renewal_of = "Bad_Id"
    _put(records, Record.of_request(bad_renewal))
    var renewal_refused = Optional[EnrollStoreError]()
    try:
        _ = _store(records).request(id, NOW)
    except e:
        renewal_refused = Optional[EnrollStoreError](e^)
    assert_true(Bool(renewal_refused))
    assert_equal(renewal_refused.value().kind, EnrollStoreError.CORRUPT)

    # A request state this release does not know.
    var unknown_state = request.copy()
    unknown_state.state = RequestState(9)
    _put(records, Record.of_request(unknown_state))
    var state_refused = Optional[EnrollStoreError]()
    try:
        _ = _store(records).request(id, NOW)
    except e:
        state_refused = Optional[EnrollStoreError](e^)
    assert_true(Bool(state_refused))
    assert_equal(state_refused.value().kind, EnrollStoreError.UNKNOWN_STATE)
    assert_equal(state_refused.value().number, UInt64(9))
    assert_equal(
        String(state_refused.value()),
        String("memory/requests/")
        + id.to_hex()
        + " holds state 9, which this release does not know",
    )

    # An approved request whose approval names no host id.
    var no_host = request.copy()
    var approval = no_host.approved.value().copy()
    approval.host_id = ""
    no_host.approved = Optional[Approval](approval^)
    _put(records, Record.of_request(no_host))
    var issue_refused = Optional[IssueError]()
    var issuing = _store(records)
    try:
        _ = issue(issuing, ca, id)
    except e:
        issue_refused = Optional[IssueError](e^)
    assert_true(Bool(issue_refused))
    assert_equal(issue_refused.value().kind, IssueError.STORE)
    assert_equal(issue_refused.value().store.value().detail, REASON_APPROVED_NO_HOST)


# Proves: denying a host whose request record is gone is refused as a store failure
# naming the host record (`the host's request is missing`), never reported as done.
# Catches: a deny that does not mark its host's request when the request is missing,
# being reported as done.
def test_a_host_whose_request_is_missing_is_refused_at_deny() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    var id = _post(store, key, "m-1")
    _ = approve(store, id, id, decision("web-1", False), NOW)
    forget_request(records, id)
    var caught = Optional[EnrollStoreError]()
    try:
        _ = deny(store, host_id("web-1"))
    except e:
        caught = Optional[EnrollStoreError](e^)
    assert_true(Bool(caught))
    assert_equal(
        String(caught.value()),
        "memory/hosts/web-1 is not a store file this release reads: the host's request is missing",
    )


# Proves: a host record written by the release before (no `first_heartbeat_unix`)
# reads as a host not yet heard, takes its first heartbeat without losing what the
# record held (its key hash, its duplicate mark), and reads the heartbeat back from a
# store opened again.
# Catches: a host record of the release before read as a host already heard, or
# refused; and a first heartbeat written into it that loses what the record held or
# does not read back.
def test_a_host_record_of_the_release_before_takes_its_first_heartbeat() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    var id = _post(store, key, "m-1")
    _ = approve(store, id, key.key_hash(), decision("web-1", False), NOW)
    var web = host_id("web-1")
    var older = _host_of(records, web)
    older.duplicate = True
    assert_false(older.first_heartbeat_unix)
    _put(records, Record.of_host(web, older))
    var held = _enrolled_of(store, web)
    assert_false(held.first_heartbeat_unix)
    note_heartbeat(store, web, 1_800_000_500)
    var after = _host_of(records, web)
    assert_equal(after.first_heartbeat_unix.value(), UInt64(1_800_000_500))
    assert_equal(after.key_hash, key.key_hash().as_bytes())
    assert_true(after.duplicate)
    var reopened = _store(records)
    assert_equal(_enrolled_of(reopened, web).first_heartbeat_unix.value(), UInt64(1_800_000_500))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
