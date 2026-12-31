# =============================================================================
# test_store_approve.mojo -- the operator's approval in the enrollment store: its
# refusals and what a refusal leaves unwritten, host ids taken and replaced, the
# recorded approval, the host group, deny rows and the duplicate mark.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/tests/store.rs (`approval_for_a_different_
# key_is_refused`, `two_approvals_for_one_host_id_admit_one`, `a_denied_host_is_
# refused_by_is_denied_and_cannot_renew_in_the_store`, `two_live_daemons_on_one_id_are_
# duplicate`), tests/recorded.rs (`a_recorded_approval_needs_replace_for_a_duplicate_
# claim_and_keeps_its_record`, `a_host_role_is_read_only_for_the_key_the_host_holds`),
# tests/host_group.rs (all four) and tests/reads.rs (`an_approved_host_has_its_role_and_
# a_broken_role_is_refused`), over `MemoryRecords` (the Mojo coordinator serves Postgres
# only: "a file" is a record, a store "opened again over the same files" is a second
# store over a copy of the records handle). The clock is `SettableClock`. What the store
# holds and answers for a host (held.rs, enrolled.rs, files.rs) is test_store_approve_2.
# mojo.
#
# Not ported, by reason:
# - The tracing events of `two_live_daemons_on_one_id_are_duplicate` (`two live daemons
#   report one host id`, once per mark): the Mojo `log` has no capture sink at the pinned
#   komira commit; the outcome (the mark, one `true` per report) is asserted instead.
# - The threads and barrier of `two_approvals_for_one_host_id_admit_one`: there are no
#   threads in this step; the two approvals run one after the other and the second is
#   refused `host_id_taken`. Two stores deciding over one shared record at the same
#   moment are test_records_raced.mojo's.
# - The `Signer` trait object at the end of the denied-host test: Mojo has no trait object.
# - reads.rs: the host file with a role that is not UTF-8 grammar is a record with a role
#   outside the role grammar (the Rust test appends bytes to a file).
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


# Proves: an approval whose key is not the request's key is refused `key_mismatch`
# (text `key_mismatch: the key hash is not the request's`), one for an id nothing was
# posted under is `unknown_request`, neither writes anything, the request's own key
# is admitted (answering the host id, role and services), and approving the approved
# request again is `not_pending`.
# Catches: an approval that a key other than the request's can ride, a refused
# approval that writes anything, and an approval that can be given twice.
def test_approval_for_a_different_key_is_refused() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    var id = _post(store, key, "m-1")
    var before = _snapshot(records)
    var other = HostKey.new().key_hash()
    var refused = _approve_refusal(store, id, other, decision("web-1", False))
    assert_equal(refused.kind, ApproveError.KEY_MISMATCH)
    assert_equal(refused.token(), "key_mismatch")
    assert_equal(String(refused), "key_mismatch: the key hash is not the request's")
    assert_equal(_snapshot(records), before)
    var unknown = _approve_refusal(store, other, other, decision("web-1", False))
    assert_equal(unknown.kind, ApproveError.UNKNOWN_REQUEST)
    assert_equal(unknown.token(), "unknown_request")
    assert_equal(_snapshot(records), before)
    var approval = approve(store, id, key.key_hash(), decision("web-1", False), NOW)
    assert_equal(approval.host_id.as_str(), "web-1")
    assert_equal(approval.role.as_str(), "web")
    assert_equal(len(approval.services), 1)
    assert_equal(approval.services[0].as_str(), "api")
    assert_false(approval.renewal)
    assert_false(approval.cleared_deny)
    var twice = _approve_refusal(store, id, key.key_hash(), decision("web-1", False))
    assert_equal(twice.kind, ApproveError.NOT_PENDING)
    assert_equal(twice.token(), "not_pending")
    assert_equal(String(twice), "not_pending: the request is Approved")
    var view = _view_of(store, id, NOW)
    assert_true(_is_host(view.host_id, "web-1"))


# Proves: of two requests approved for one host id the second is refused
# `host_id_taken` (the first key can renew), and a `replace` of the second takes the
# id over: the first key can no longer renew, the second can, an id nobody holds
# cannot be renewed by either, and a replace of a host that is not denied does not
# clear a deny row.
# Catches: two approvals for one host id both succeeding, and a `replace` that leaves
# the first key able to renew.
def test_two_approvals_for_one_host_id_admit_one() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var first = HostKey.new()
    var second = HostKey.new()
    var first_id = _post(store, first, "m-0")
    var second_id = _post(store, second, "m-1")
    _ = approve(store, first_id, first_id, decision("web-1", False), NOW)
    var refused = _approve_refusal(store, second_id, second_id, decision("web-1", False))
    assert_equal(refused.kind, ApproveError.HOST_ID_TAKEN)
    assert_equal(refused.token(), "host_id_taken")
    var web = host_id("web-1")
    assert_true(store.renewal_allowed(web, first_id))

    var replaced = approve(store, second_id, second_id, decision("web-1", True), NOW)
    assert_false(replaced.cleared_deny)
    assert_false(store.renewal_allowed(web, first_id))
    assert_true(store.renewal_allowed(web, second_id))
    assert_false(store.renewal_allowed(host_id("web-9"), second_id))


# Proves: a duplicate claim cannot be approved with a recorded approval unless it
# asks to replace (refused `duplicate_claim`, nothing written, the request still a
# duplicate claim, no host role, no recorded approval); an approval that replaces is
# recorded with who, when, why, the role, the services, the claims and `replace`;
# an approval without a record is not one to audit; and the key hash of an approval
# is compared whole (a hash one bit off in its last byte is `key_mismatch`).
# Catches: a recorded approval admitting a duplicate claim without `replace`, writing
# anything when it refuses, leaving out who approved, when and why, and comparing the
# key hash by a prefix.
def test_a_recorded_approval_needs_replace_for_a_duplicate_claim_and_keeps_its_record() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var first = HostKey.new()
    var second = HostKey.new()
    var one = post(store, new_request(first, "m-1"), NOW)
    var two = post(store, new_request(second, "m-1"), NOW)
    assert_equal(two.view.state, "duplicate_claim")
    var id = two.view.request_id.copy()
    var refused = _recorded_refusal(
        store, id, id, decision("web-2", False), "alice", NOW, "new rack"
    )
    assert_equal(refused.kind, ApproveError.DUPLICATE_CLAIM)
    assert_equal(refused.token(), "duplicate_claim")
    assert_equal(_view_state(store, id, NOW), "duplicate_claim")
    assert_false(store.host_role_for(host_id("web-2"), id))
    assert_equal(len(store.recorded_approvals()), 0)

    _ = _recorded(store, id, id, decision("web-2", True), "alice", NOW + 5, "new rack")
    # An approval without a record is not one to audit.
    var first_id = one.view.request_id.copy()
    _ = approve(store, first_id, first_id, decision("web-1", False), NOW)
    var recorded = store.recorded_approvals()
    assert_equal(len(recorded), 1)
    assert_true(recorded[0].request_id == id)
    assert_equal(recorded[0].host_id, "web-2")
    assert_equal(recorded[0].role, "web")
    assert_equal(recorded[0].host_group, "")
    assert_equal(len(recorded[0].services), 1)
    assert_equal(recorded[0].services[0], "api")
    assert_true(recorded[0].replace)
    assert_equal(recorded[0].approver, "alice")
    assert_equal(recorded[0].approved_unix, NOW + 5)
    assert_equal(recorded[0].reason, "new rack")
    assert_equal(encode_proto(recorded[0].claims), encode_proto(claims("m-1")))
    assert_false(recorded[0].mac_nonce)
    # Its key hash is compared whole.
    var near = first_id.as_bytes()
    near[31] = near[31] ^ 1
    var near_maybe = KeyHash.from_bytes(near)
    var near_hash = near_maybe.take()
    var third = _post(store, HostKey.new(), "m-3")
    var mismatch = _recorded_refusal(
        store, third, near_hash, decision("web-3", False), "alice"
    )
    assert_equal(mismatch.kind, ApproveError.KEY_MISMATCH)


# Proves: a host's role is read for the key the host holds and for no other: the
# first key reads it, the second does not; after a replace the second reads it and
# the first does not; an id nobody holds reads as none for any key.
# Catches: a certificate of the key a host id was taken from still naming the host.
def test_a_host_role_is_read_only_for_the_key_the_host_holds() raises:
    var store = _store(MemoryRecords())
    var old = HostKey.new()
    var new_key = HostKey.new()
    _ = _post(store, old, "m-1")
    _ = _post(store, new_key, "m-2")
    var web = host_id("web-1")
    var old_id = old.key_hash()
    var new_id = new_key.key_hash()
    _ = approve(store, old_id, old_id, decision("web-1", False), NOW)
    assert_equal(_role_text(store, web, old_id), "web")
    assert_false(store.host_role_for(web, new_id))
    _ = approve(store, new_id, new_id, decision("web-1", True), NOW)
    assert_false(store.host_role_for(web, old_id))
    assert_equal(_role_text(store, web, new_id), "web")
    assert_false(store.host_role_for(host_id("web-9"), new_id))


# Proves: a denied host is `is_denied` and retiring, cannot renew, has its request
# read as denied and cannot have it issued (`denied`), a repost reads denied; denying
# again keeps it retiring and `retire` makes it final (a deny after a retire does not
# make it retiring again); a new key for the id is refused `denied` without `replace`
# and admitted with it, which clears the row, records the clearing request in it, and
# lets only the new key renew; a host id never enrolled can be retired ahead of
# time; and an approval of a host denied after the approval is refused at issue.
# Catches: a deny row that `is_denied` misses, that leaves the host's key able to
# renew or its request able to be issued, that a plain approval overrides, that
# `replace` clears without recording it, and a retiring state not ending at `retire`.
def test_a_denied_host_is_refused_by_is_denied_and_cannot_renew_in_the_store() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    _enroll(store, ca, key, "m-1", "web-1")
    var web = host_id("web-1")
    assert_false(store.is_denied(web))
    assert_true(store.renewal_allowed(web, key.key_hash()))
    _ = deny(store, web)
    assert_true(store.is_denied(web))
    assert_true(store.is_retiring(web))
    assert_false(store.renewal_allowed(web, key.key_hash()))
    var id = key.key_hash()
    assert_equal(_view_state(store, id, NOW), "denied")
    var reposted = post(store, new_request(key, "m-1"), NOW)
    assert_equal(reposted.view.state, "denied")
    var refused = _issue_refusal(store, ca, id)
    assert_equal(refused.kind, IssueError.DENIED)
    assert_equal(refused.token(), "denied")
    # Denying again keeps the row retiring; retiring makes it final.
    _ = deny(store, web)
    assert_true(store.is_retiring(web))
    _ = retire(store, web)
    assert_true(store.is_denied(web))
    assert_false(store.is_retiring(web))
    _ = deny(store, web)  # a retired host
    assert_false(store.is_retiring(web))  # retired stays retired

    # A new key for the id: refused without replace, admitted with it, and recorded.
    var newcomer = HostKey.new()
    var nid = _post(store, newcomer, "m-2")
    var taken = _approve_refusal(store, nid, nid, decision("web-1", False))
    assert_equal(taken.kind, ApproveError.DENIED)
    assert_equal(taken.token(), "denied")
    assert_equal(String(taken), "denied: the host id is denied")
    assert_true(store.is_denied(web))
    var approval = approve(store, nid, nid, decision("web-1", True), NOW)
    assert_true(approval.cleared_deny)
    assert_false(store.is_denied(web))
    assert_false(store.is_retiring(web))
    assert_true(store.renewal_allowed(web, nid))
    assert_false(store.renewal_allowed(web, id))
    var row = records.deny(web)
    assert_true(Bool(row))  # the row is kept
    assert_equal(row.value().cleared_by, nid.as_bytes())  # the clearing request is recorded
    # A host id never enrolled can be denied (and retired) ahead of time.
    var ahead = host_id("not-yet")
    _ = retire(store, ahead)
    assert_true(store.is_denied(ahead))
    # An approval issued after its host was denied is refused at issue.
    var late = HostKey.new()
    var late_id = _post(store, late, "m-3")
    _ = approve(store, late_id, late_id, decision("web-3", False), NOW)
    _ = deny(store, host_id("web-3"))
    var late_refused = _issue_refusal(store, ca, late_id)
    assert_equal(late_refused.kind, IssueError.DENIED)


# Proves: a second live machine id on one host id inside the live window marks the
# host duplicate (`report_live` answers true, and the mark is kept by the store
# opened again); a report outside the window does not count; a renewal keeps the
# mark and a new key's approval (`replace`) clears it; a host never approved is
# refused `no host nobody was approved`, and is not duplicate.
# Catches: a second live machine id going unmarked, the mark lost on a reopen, an
# old report outside the window counting, and the mark cleared by anything but a
# new key's approval.
def test_two_live_daemons_on_one_id_are_duplicate() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    _enroll(store, ca, key, "m-1", "web-1")
    var web = host_id("web-1")
    assert_false(report_live(store, web, "m-1", NOW))
    assert_false(report_live(store, web, "m-1", NOW + 30))
    # A second machine after the window: the first one's report has expired.
    var after = NOW + 30 + LIVE_WINDOW_SECS + 1
    assert_false(report_live(store, web, "m-2", after))
    assert_true(report_live(store, web, "m-1", after + LIVE_WINDOW_SECS))  # two machines within the window
    assert_true(report_live(store, web, "m-1", after + LIVE_WINDOW_SECS))
    assert_true(store.is_duplicate(web, after + LIVE_WINDOW_SECS))
    var reopened = _store(records)
    assert_true(reopened.is_duplicate(web, after + LIVE_WINDOW_SECS))
    assert_true(report_live(reopened, web, "m-1", after + 2 * LIVE_WINDOW_SECS))
    # A renewal keeps the mark; a new key's approval clears it.
    var renewing = post(reopened, renewal_request(key, "m-1", "web-1"), NOW)
    var rid = renewing.view.request_id.copy()
    _ = approve(reopened, rid, rid, decision("web-1", False), NOW)
    assert_true(reopened.is_duplicate(web, NOW))
    var newcomer = HostKey.new()
    var nid = _post(reopened, newcomer, "m-7")
    _ = approve(reopened, nid, nid, decision("web-1", True), NOW)
    assert_false(reopened.is_duplicate(web, NOW))
    var unknown = Optional[EnrollStoreError]()
    try:
        _ = report_live(reopened, host_id("nobody"), "m-1", NOW)
    except e:
        unknown = Optional[EnrollStoreError](e^)
    assert_true(Bool(unknown))
    assert_equal(String(unknown.value()), "no host nobody was approved")
    assert_false(reopened.is_duplicate(host_id("nobody"), NOW))


# Proves: a renewal keeps the host's group, the move it is under and the generation
# of its facts through its approval, and the approval records the group; an approval
# of a new key for the host id (`replace`) that names no group keeps the group and
# writes the host without its move and facts; a host record of a host approved
# before groups reads with none.
# Catches: a renewal, which is no move, taking a host out of its group or ending its
# move (its next heartbeat would then place it by nothing), and a new key inheriting
# a move under way.
def test_a_renewal_keeps_the_hosts_group_and_a_replace_naming_none_keeps_it_without_the_move() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    var id = _post(store, key, "m-1")
    _ = approve(store, id, key.key_hash(), decision("web-1", False), NOW)
    var web = host_id("web-1")
    var fresh = _host_of(records, web)
    assert_equal(fresh.host_group, "")
    assert_false(fresh.moving_from)
    assert_false(fresh.facts_generation)
    assert_equal(_approval_of(records, id).host_group, "")
    _ = issue(store, ca, key.key_hash())

    var moved = fresh.copy()
    moved.host_group = "web"
    moved.moving_from = Optional[String]("db")
    moved.facts_generation = Optional[UInt64](3)
    _put(records, Record.of_host(web, moved))
    var reopened = _store(records)
    var renewing = post(reopened, renewal_request(key, "m-1", "web-1"), NOW + 100)
    var rid = renewing.view.request_id.copy()
    _ = approve(reopened, rid, key.key_hash(), decision("web-1", False), NOW + 100)
    var renewed = _host_of(records, web)
    assert_equal(renewed.host_group, "web")
    assert_equal(renewed.moving_from.value(), "db")
    assert_equal(renewed.facts_generation.value(), UInt64(3))
    assert_equal(_approval_of(records, rid).host_group, "web")

    var other = HostKey.new()
    var taken = _post(reopened, other, "m-9", NOW + 200)
    _ = approve(reopened, taken, other.key_hash(), decision("web-1", True), NOW + 200)
    var anew = _host_of(records, web)
    assert_equal(anew.host_group, "web")
    assert_false(anew.moving_from)
    assert_false(anew.facts_generation)
    assert_equal(_approval_of(records, taken).host_group, "web")
    assert_true(Bool(_store(records).enrolled_host(web)))


# Proves: an approval that names the host group `web` writes it to the host record
# and to the approval, answers it, and lists it with the recorded approval (what the
# coordinator audits).
# Catches: a group named at approval dropped on the way to the store, which would
# leave the host in no group and ordered nothing.
def test_an_approval_naming_a_group_puts_the_host_in_it() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    var id = _post(store, key, "m-1")
    var approval = _recorded(
        store, id, key.key_hash(), _in_group("web-1", False, "web"), "alice"
    )
    assert_equal(approval.host_group, "web")
    assert_equal(_host_of(records, host_id("web-1")).host_group, "web")
    assert_equal(_approval_of(records, id).host_group, "web")
    var recorded = store.recorded_approvals()
    assert_equal(len(recorded), 1)
    assert_equal(recorded[0].host_id, "web-1")
    assert_equal(recorded[0].host_group, "web")


# Proves: a host in the group `web` is renewed, and its id replaced by a new key, when
# the approval names `web`; naming `db` instead is refused `host_group_differs` (the
# error names both groups), and the host record and the request are as they were.
# Catches: a renewal or a re-approval moving a host to another group, past the
# group move and its order of uninstalls and installs.
def test_a_renewal_or_a_replace_naming_another_group_is_refused() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    var id = _post(store, key, "m-1")
    _ = approve(store, id, key.key_hash(), _in_group("web-1", False, "web"), NOW)
    _ = issue(store, ca, key.key_hash())
    var web = host_id("web-1")
    var before = encode_proto(_host_of(records, web))

    var renewing = post(store, renewal_request(key, "m-1", "web-1"), NOW + 100).view.request_id.copy()
    var refused = _approve_refusal(
        store, renewing, key.key_hash(), _in_group("web-1", False, "db"), NOW + 100
    )
    assert_equal(refused.kind, ApproveError.HOST_GROUP_DIFFERS)
    assert_equal(refused.token(), "host_group_differs")
    assert_equal(
        String(refused), "host_group_differs: the host is in host group web, not db"
    )
    assert_equal(encode_proto(_host_of(records, web)), before)
    assert_true(_is_waiting(_view_state(store, renewing, NOW + 100)))

    var other = HostKey.new()
    var taking = _post(store, other, "m-9", NOW + 200)
    var replaced = _approve_refusal(
        store, taking, other.key_hash(), _in_group("web-1", True, "db"), NOW + 200
    )
    assert_equal(replaced.kind, ApproveError.HOST_GROUP_DIFFERS)
    assert_equal(replaced.token(), "host_group_differs")
    assert_equal(encode_proto(_host_of(records, web)), before)

    _ = approve(store, renewing, key.key_hash(), _in_group("web-1", False, "web"), NOW + 300)
    assert_equal(_host_of(records, web).host_group, "web")
    _ = approve(store, taking, other.key_hash(), _in_group("web-1", True, "web"), NOW + 300)
    var held = _host_of(records, web)
    assert_equal(held.host_group, "web")
    assert_equal(held.key_hash, other.key_hash().as_bytes())


# Proves: an approval that replaces a host in no group (approved before the
# coordinator held one) puts the new key's host in the group it names, and so does
# one that replaces a denied host, whose group ended when it was retired.
# Catches: a host approved before groups, or a retired host's id, held to a group it
# is not in.
def test_a_replace_of_a_host_in_no_group_or_of_a_denied_one_takes_the_named_group() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var first = HostKey.new()
    var id = _post(store, first, "m-1")
    _ = approve(store, id, first.key_hash(), decision("web-1", False), NOW)  # approved in no group

    var second = HostKey.new()
    var second_id = _post(store, second, "m-2", NOW + 100)
    _ = approve(store, second_id, second.key_hash(), _in_group("web-1", True, "web"), NOW + 100)
    var web = host_id("web-1")
    assert_equal(_host_of(records, web).host_group, "web")  # replaced into web

    assert_true(deny(store, web))
    var third = HostKey.new()
    var third_id = _post(store, third, "m-3", NOW + 200)
    _ = approve(store, third_id, third.key_hash(), _in_group("web-1", True, "db"), NOW + 200)
    assert_equal(_host_of(records, web).host_group, "db")  # the denied id replaced into db


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
