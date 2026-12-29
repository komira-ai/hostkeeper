# =============================================================================
# test_store_reject_expire.mojo -- the operator's rejection of a pending request, the deny row, and the sweep that expires
# a request no operator approved in time.
# =============================================================================
#
# Ports, over `MemoryRecords`, crates/hostkeeper-enrollment/tests/reject.rs (all six tests) and tests/expiry.rs
# (`a_request_expires_once_when_it_has_waited_longer_than_the_ttl`, `a_request_posted_after_the_sweeps_clock_still_waits`,
# `only_waiting_requests_older_than_the_ttl_expire`, `an_expired_request_is_neither_approved_nor_issued`,
# `a_key_posted_again_after_expiry_waits_again_from_that_post`, `an_expired_renewal_keeps_its_host_and_round`,
# `a_sweep_that_fails_is_an_error_and_the_next_one_finishes_it`).
#
# Re-expressed: `a_rejection_that_cannot_be_written_changes_nothing` and the sweep's failure test failed one file-system
# operation at a time (FaultFs); here they fail one `Records` operation at a time (`MemoryRecords.fail_at`), every
# operation the call makes in turn. `an_expired_request_file_reads_as_waiting_to_a_release_before_expiry` reads the
# request's bytes by field number; here the stored request message is read and its state number, `expired_unix` and
# `expired_after_secs` are asserted (`test_an_expired_request_keeps_its_waiting_state_number_in_its_record`), which is the
# same promise at the message level.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_proto

from hostkeeper_enrollment.issue import Ca
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.record_key import MacNonceHash
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.rows import RequestView
from hostkeeper_enrollment.store_approve import ApprovalRecord, Decision, approve, approve_recorded
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_errors import (
    ApproveError,
    IssueError,
    PostError,
    RejectError,
    StoreError as EnrollStoreError,
)
from hostkeeper_enrollment.store_issue import issue
from hostkeeper_enrollment.store_post import post
from hostkeeper_enrollment.store_reject import deny, expire, reject, retire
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
from hostkeeper_enrollment.validity import UnixClock

# The request TTL of these tests: the coordinator's default, 72 hours.
comptime TTL = UInt64(72 * 3600)


def _store(records: MemoryRecords) -> EnrollmentStore[MemoryRecords]:
    return EnrollmentStore[MemoryRecords](records.copy())


def _post[
    R: Records
](mut store: EnrollmentStore[R], key: HostKey, machine_id: String, at: UInt64) raises -> KeyHash:
    return post(store, new_request(key, machine_id), at).view.request_id.copy()


def _ids(views: List[RequestView]) -> List[String]:
    """The ids of `views`, as hex, in the order given."""
    var out = List[String]()
    for view in views:
        out.append(String(view.request_id))
    return out^


def _sorted_pair(a: KeyHash, b: KeyHash) -> List[String]:
    """The two ids as hex, in the byte order the store lists requests in (hex of equal width sorts as the bytes do)."""
    var out = List[String]()
    if String(a) < String(b):
        out.append(String(a))
        out.append(String(b))
    else:
        out.append(String(b))
        out.append(String(a))
    return out^


def _assert_ids(views: List[RequestView], expected: List[String], label: String) raises:
    var got = _ids(views)
    assert_equal(len(got), len(expected), label)
    for i in range(len(got)):
        assert_equal(got[i], expected[i], label)


def _one(id: KeyHash) -> List[String]:
    var out = List[String]()
    out.append(String(id))
    return out^


def _none() -> List[String]:
    return List[String]()


def _state[R: Records](mut store: EnrollmentStore[R], id: KeyHash, now: UInt64) raises -> String:
    var view = store.request(id, now)
    if not view:
        raise Error("no request " + String(id))
    return view.value().state.copy()


def _reject_refused[R: Records](mut store: EnrollmentStore[R], id: KeyHash, now: UInt64) raises -> RejectError:
    try:
        _ = reject(store, id, now)
    except e:
        return e^
    raise Error("rejected, expected a refusal")


def _reject_failed[R: Records](mut store: EnrollmentStore[R], id: KeyHash, now: UInt64) raises -> Optional[RejectError]:
    try:
        _ = reject(store, id, now)
    except e:
        return Optional[RejectError](e^)
    return Optional[RejectError]()


def _approve_refused[
    R: Records
](mut store: EnrollmentStore[R], id: KeyHash, d: Decision, now: UInt64) raises -> ApproveError:
    try:
        _ = approve(store, id, id, d, now)
    except e:
        return e^
    raise Error("approved, expected a refusal")


def _post_refused[
    R: Records
](mut store: EnrollmentStore[R], key: HostKey, machine_id: String, at: UInt64) raises -> PostError:
    var request = new_request(key, machine_id)
    try:
        _ = post(store, request^, at)
    except e:
        return e^
    raise Error("posted, expected a refusal")


def _issue_refused[
    R: Records, C: UnixClock
](mut store: EnrollmentStore[R], ca: Ca[C], id: KeyHash) raises -> IssueError:
    try:
        _ = issue(store, ca, id)
    except e:
        return e^
    raise Error("issued, expected a refusal")


def _expire_failed[
    R: Records
](mut store: EnrollmentStore[R], now: UInt64, ttl: UInt64) raises -> Optional[EnrollStoreError]:
    try:
        _ = expire(store, now, ttl)
    except e:
        return Optional[EnrollStoreError](e^)
    return Optional[EnrollStoreError]()


# Proves: a rejected request is denied and no longer pending; a repost of its key is the same request, still denied; a poll
# of it is answered denied; an approval of it is `not_pending` (Denied); a second rejection answers the request as rejected
# without writing (`first` false), also through a second store over the same records.
# Catches: a rejection that leaves the request listed or approvable, a key that comes back as a new pending request, and a
# repeat that cannot be told from the first rejection (which would audit it twice).
def test_a_rejected_request_leaves_the_queue_and_its_key_stays_refused() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var key = HostKey.new()
    var other = HostKey.new()
    var id = _post(store, key, "m-1", NOW)
    _ = _post(store, other, "m-2", NOW)

    var rejected = reject(store, id, NOW)
    assert_true(rejected.first)
    assert_equal(String(rejected.request.request_id), String(id))
    assert_equal(rejected.request.state, "denied")
    _assert_ids(store.pending(NOW), _one(other.key_hash()), "the other request still waits")

    var reposted = post(store, new_request(key, "m-1"), NOW)
    assert_true(reposted.reposted)
    assert_equal(reposted.view.state, "denied")
    var refused = _issue_refused(store, ca, id)
    assert_equal(refused.kind, IssueError.DENIED)
    assert_equal(String(refused), "denied: the host is denied")
    var not_pending = _approve_refused(store, id, decision("web-1", False), NOW)
    assert_equal(String(not_pending), "not_pending: the request is Denied")

    var again = reject(store, id, NOW)
    assert_false(again.first, "a repeat writes nothing")
    assert_equal(String(again.request.request_id), String(rejected.request.request_id))
    assert_equal(again.request.state, rejected.request.state)
    assert_equal(again.request.posted_unix, rejected.request.posted_unix)
    assert_equal(again.request.round, rejected.request.round)
    var second = _store(records)
    var reopened = reject(second, id, NOW)
    assert_false(reopened.first)


# Proves: a request flagged `duplicate_claim` is rejected as a pending one is; a request id the store never held is
# `unknown_request`; an approved request, an issued one, and one denied after its approval (its host retired) are each
# `not_pending` (Approved, Issued, Denied), and none of them is changed (the host id of the approval is kept).
# Catches: a rejection that revokes an approved or enrolled host by the back door (that is a host retirement's, with its deny
# row and slot), a rejection of a retired host's request answered as a repeat, and an unknown id answered as success.
def test_only_a_waiting_request_is_rejected() raises:
    var store = _store(MemoryRecords())
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var first = HostKey.new()
    _ = _post(store, first, "m-1", NOW)
    var twin = HostKey.new()
    var posted = post(store, new_request(twin, "m-1"), NOW)
    assert_equal(posted.view.state, "duplicate_claim")
    assert_true(reject(store, posted.view.request_id, NOW).first)

    var unknown = _reject_refused(store, HostKey.new().key_hash(), NOW)
    assert_equal(unknown.kind, RejectError.UNKNOWN_REQUEST)
    assert_equal(unknown.token(), "unknown_request")
    assert_equal(String(unknown), "unknown_request: no request has this id")

    var approved = HostKey.new()
    var id = _post(store, approved, "m-3", NOW)
    _ = approve(store, id, id, decision("web-3", False), NOW)
    var refused = _reject_refused(store, id, NOW)
    assert_equal(refused.kind, RejectError.NOT_PENDING)
    assert_equal(refused.token(), "not_pending")
    assert_equal(String(refused), "not_pending: the request is Approved")

    _ = issue(store, ca, id)
    refused = _reject_refused(store, id, NOW)
    assert_equal(String(refused), "not_pending: the request is Issued")

    assert_true(deny(store, host_id("web-3")))
    refused = _reject_refused(store, id, NOW)
    assert_equal(String(refused), "not_pending: the request is Denied")
    var view = store.request(id, NOW)
    assert_true(Bool(view))
    assert_true(Bool(view.value().host_id))
    assert_equal(String(view.value().host_id.value()), "web-3", "the approval is kept")


# Proves: with the pending queue at its cap, a new request is refused `pending_full`, and once one waiting request is
# rejected the same new request is taken, pending, not a repost.
# Catches: a rejected request still counted toward the cap, so the queue only grows.
def test_a_rejection_makes_room_in_a_full_queue() raises:
    var store = EnrollmentStore[MemoryRecords](MemoryRecords()).with_max_pending(2)
    var waiting = List[KeyHash]()
    for n in range(2):
        waiting.append(_post(store, HostKey.new(), "m-" + String(n), NOW))
    var late = HostKey.new()
    var full = _post_refused(store, late, "m-late", NOW)
    assert_equal(full.kind, PostError.PENDING_FULL)

    _ = reject(store, waiting[0], NOW)
    var taken = post(store, new_request(late, "m-late"), NOW)
    assert_equal(taken.view.state, "pending")
    assert_false(taken.reposted)


# Proves: `deny` says whether it wrote a new deny row: true for the first deny of a host, false for a host denied already,
# retiring or retired, whose row it keeps; a retired row stays retired.
# Catches: a repeat retirement that cannot be told from the first (which would audit it twice and drop assignments again),
# and a retired row turned back to retiring.
def test_deny_says_whether_the_row_is_new() raises:
    var store = _store(MemoryRecords())
    var web = host_id("web-1")
    assert_true(deny(store, web))
    assert_false(deny(store, web))
    assert_true(store.is_retiring(web))
    _ = retire(store, web)
    assert_false(deny(store, web))
    assert_false(store.is_retiring(web), "retired stays retired")


# Proves: a rejection that fails at any operation the records are asked for is a store error with the injected text and
# leaves the request pending; the first run no operation of which fails rejects it; asking again after a failure rejects
# it, first.
# Catches: a failed write answered as a rejection, or a request half-rejected.
def test_a_rejection_that_cannot_be_written_changes_nothing() raises:
    var n = 1
    while True:
        var records = MemoryRecords()
        var store = _store(records)
        var id = _post(store, HostKey.new(), "m-1", NOW)
        records.fail_at(records.count() + n)
        var failed = _reject_failed(store, id, NOW)
        records.fail_at(0)
        var label = "operation " + String(n)
        if not failed:
            assert_equal(_state(store, id, NOW), "denied", label)
            break
        assert_equal(failed.value().kind, RejectError.STORE, label)
        assert_true("injected failure at operation" in String(failed.value()), label)
        assert_equal(_state(store, id, NOW), "pending", label)
        assert_true(reject(store, id, NOW).first, label)
        n += 1
    assert_true(n > 1)


# Proves: a request that expired undecided can be rejected: it is denied, it leaves the expired list, and a repost of its
# key, which would make an expired request wait again, is answered denied instead.
# Catches: an expired request answered `not_pending`, so that its host gets back in the queue at its next post however often
# the operator turns it away.
def test_an_expired_request_can_be_rejected_and_its_key_stays_out() raises:
    var store = _store(MemoryRecords())
    var key = HostKey.new()
    var id = _post(store, key, "m-1", NOW)
    var ttl = UInt64(60)
    var expired = expire(store, NOW + ttl + 1, ttl)
    assert_equal(len(expired), 1)
    assert_equal(expired[0].state, "expired")

    var rejected = reject(store, id, NOW + ttl + 1)
    assert_true(rejected.first)
    assert_equal(rejected.request.state, "denied")
    assert_equal(len(store.expired(NOW + ttl + 1)), 0, "no longer listed expired")
    var reposted = post(store, new_request(key, "m-1"), NOW + ttl + 2)
    assert_equal(reposted.view.state, "denied", "it does not wait again")
    assert_equal(len(store.pending(NOW + ttl + 2)), 0)


# Proves: a request waits for the TTL and one second more: sweeps at the post time, a second before the TTL and exactly at
# the TTL expire nothing; the sweep one second past expires it once, stamping the time of the sweep and the TTL it ran under
# and keeping the time it was posted; it then leaves the pending list for the expired list; a later sweep, even under a
# shorter TTL, expires nothing again; a second store over the same records reads it expired.
# Catches: an off-by-one at the TTL in either direction, a sweep that expires a request twice (and so would be audited
# twice), and an expired request still listed as waiting or still counted as pending.
def test_a_request_expires_once_when_it_has_waited_longer_than_the_ttl() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var id = _post(store, HostKey.new(), "m-1", NOW)

    var times = List[UInt64]()
    times.append(NOW)
    times.append(NOW + TTL - 1)
    times.append(NOW + TTL)
    for at in times:
        assert_equal(len(expire(store, at, TTL)), 0, "at " + String(at))
        _assert_ids(store.pending(at), _one(id), "at " + String(at))
    assert_equal(len(store.expired(NOW + TTL)), 0)

    var swept = expire(store, NOW + TTL + 1, TTL)
    _assert_ids(swept, _one(id), "swept")
    assert_equal(swept[0].state, "expired")
    assert_equal(swept[0].expired_unix, NOW + TTL + 1)
    assert_equal(records.request(id).value().expired_after_secs, TTL)
    assert_equal(swept[0].posted_unix, NOW, "the time it was posted is kept")
    assert_equal(len(store.pending(NOW + TTL + 1)), 0)
    var listed = store.expired(NOW + TTL + 1)
    _assert_ids(listed, _one(id), "listed")
    assert_equal(listed[0].expired_unix, NOW + TTL + 1)
    assert_equal(_state(store, id, NOW + TTL + 1), "expired")

    # A later sweep, even under a shorter TTL, finds nothing waiting: it expires nothing again.
    assert_equal(len(expire(store, NOW + 10 * TTL, 1)), 0)
    # Another store over the same records holds the same.
    var other = _store(records)
    _assert_ids(other.expired(NOW + TTL + 1), _one(id), "another store")


# Proves: the record of an expired request keeps the waiting state number it expired in (1 for pending, 2 for a duplicate
# claim) and adds only `expired_unix` and `expired_after_secs`, so a release before expiry reads it as waiting.
# Catches: an expired request written in a state of its own, which a release before expiry refuses (unknown state), making
# the whole store unreadable after a downgrade.
def test_an_expired_request_keeps_its_waiting_state_number_in_its_record() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var waiting = _post(store, HostKey.new(), "m-1", NOW)
    var duplicate = _post(store, HostKey.new(), "m-1", NOW)
    _ = expire(store, NOW + TTL + 1, TTL)
    var first = records.request(waiting).value().copy()
    assert_equal(first.state.value, 1)
    assert_equal(first.expired_unix, NOW + TTL + 1)
    assert_equal(first.expired_after_secs, TTL)
    var second = records.request(duplicate).value().copy()
    assert_equal(second.state.value, 2)
    assert_equal(second.expired_unix, NOW + TTL + 1)
    assert_equal(second.expired_after_secs, TTL)


# Proves: a request posted after the sweep's clock (a clock stepped back, a store restored from another machine) still waits,
# under any TTL, and is still pending.
# Catches: a sweep that subtracts a post time later than its own clock and so wraps or expires a young request at once.
def test_a_request_posted_after_the_sweeps_clock_still_waits() raises:
    var store = _store(MemoryRecords())
    var id = _post(store, HostKey.new(), "m-1", NOW + 1000)
    var ttls = List[UInt64]()
    ttls.append(0)
    ttls.append(1)
    ttls.append(TTL)
    for ttl in ttls:
        assert_equal(len(expire(store, NOW, ttl)), 0, "ttl " + String(ttl))
    _assert_ids(store.pending(NOW), _one(id), "pending")


# Proves: a sweep expires the waiting request and the duplicate claim older than the TTL, in id order, and nothing else: a
# request an operator approved, one issued, one whose host was denied, and one posted after the cut keep their state; the
# young one is the only pending request left.
# Catches: a sweep that skips a duplicate claim (it waits for an operator like any request), expires what an operator
# already decided, or expires a request posted after the cut.
def test_only_waiting_requests_older_than_the_ttl_expire() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var store = _store(MemoryRecords())
    var waiting = _post(store, HostKey.new(), "m-1", NOW)
    var duplicate = _post(store, HostKey.new(), "m-1", NOW)
    assert_equal(_state(store, duplicate, NOW), "duplicate_claim")
    var approved = _post(store, HostKey.new(), "m-2", NOW)
    _ = approve(store, approved, approved, decision("web-2", False), NOW)
    var issued = _post(store, HostKey.new(), "m-3", NOW)
    _ = approve(store, issued, issued, decision("web-3", False), NOW)
    _ = issue(store, ca, issued)
    var denied = _post(store, HostKey.new(), "m-4", NOW)
    _ = approve(store, denied, denied, decision("web-4", False), NOW)
    _ = deny(store, host_id("web-4"))
    var young = _post(store, HostKey.new(), "m-5", NOW + 2)

    var swept = expire(store, NOW + TTL + 1, TTL)
    _assert_ids(swept, _sorted_pair(waiting, duplicate), "swept")
    for view in swept:
        assert_equal(view.state, "expired")
    _assert_ids(store.pending(NOW + TTL + 1), _one(young), "pending")
    assert_equal(_state(store, approved, NOW + TTL + 1), "approved")
    assert_equal(_state(store, issued, NOW + TTL + 1), "issued")
    assert_equal(_state(store, denied, NOW + TTL + 1), "denied")


# Proves: an expired request is refused an approval by an operator and one with a record (`not_pending`, Expired), changing
# nothing and recording no approval, and a poll of it is not issued but answers "the request is Expired, not approved".
# Catches: an approval of an expired request, by an operator or with a record, and a poll that issues it or fails on it
# instead of answering that it is not approved.
def test_an_expired_request_is_neither_approved_nor_issued() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var id = _post(store, HostKey.new(), "m-1", NOW)
    _ = expire(store, NOW + TTL + 1, TTL)
    var before = encode_proto(records.request(id).value())

    var plain = _approve_refused(store, id, decision("web-1", False), NOW + TTL + 2)
    assert_equal(plain.kind, ApproveError.NOT_PENDING)
    assert_equal(plain.token(), "not_pending")
    assert_equal(String(plain), "not_pending: the request is Expired")
    var recorded = Optional[ApproveError]()
    try:
        var record = ApprovalRecord(
            String("operator"), NOW + TTL + 2, String("late"), Optional[MacNonceHash](), Optional[UInt64]()
        )
        _ = approve_recorded(store, id, id, decision("web-1", True), record^)
    except e:
        recorded = Optional[ApproveError](e^)
    assert_true(Bool(recorded), "refused")
    assert_equal(String(recorded.value()), "not_pending: the request is Expired")
    var after = encode_proto(records.request(id).value())
    assert_equal(len(after), len(before), "nothing written")
    for i in range(len(after)):
        assert_equal(after[i], before[i], "nothing written")
    assert_equal(len(store.recorded_approvals()), 0)

    var polled = _issue_refused(store, ca, id)
    assert_equal(polled.kind, IssueError.NOT_APPROVED)
    assert_equal(String(polled), "the request is Expired, not approved")


# Proves: an expired request frees its place in the pending queue and its machine id makes no duplicate claim; the same key
# posted again is a new request of the same round (checked as one, so a duplicate claim against the host now waiting), posted
# at that time, and waits a whole TTL from that post; a refused post changes nothing.
# Catches: an expired request that still holds its place in the pending queue, a key whose request expired kept out for good
# (or answered as the old request), and the expired request's machine id flagging the host's next request as a duplicate
# claim.
def test_a_key_posted_again_after_expiry_waits_again_from_that_post() raises:
    var records = MemoryRecords()
    var store = EnrollmentStore[MemoryRecords](records.copy()).with_max_pending(1)
    var key = HostKey.new()
    var id = _post(store, key, "m-1", NOW)
    _ = expire(store, NOW + TTL + 1, TTL)

    # Its slot is free: another host's request is taken, with the expired one's machine id.
    var other = HostKey.new()
    var posted = post(store, new_request(other, "m-1"), NOW + TTL + 2)
    assert_equal(posted.view.state, "pending", "not a duplicate claim")
    # That one now holds the one slot.
    var full = _post_refused(store, key, "m-1", NOW + TTL + 3)
    assert_equal(full.kind, PostError.PENDING_FULL)
    assert_equal(_state(store, id, NOW + TTL + 3), "expired", "a refused post changes nothing")

    var wider = EnrollmentStore[MemoryRecords](records.copy()).with_max_pending(2)
    var again = post(wider, new_request(key, "m-1"), NOW + TTL + 4)
    assert_equal(String(again.view.request_id), String(id))
    assert_equal(again.view.state, "duplicate_claim", "a new request of the same round, checked as one")
    assert_equal(again.view.round, UInt32(0))
    assert_false(again.reposted)
    var view = wider.request(id, NOW + TTL + 4).value().copy()
    assert_equal(view.posted_unix, NOW + TTL + 4)
    assert_equal(view.expired_unix, UInt64(0))
    # It waits a whole TTL from that post; the other host's request, posted earlier, goes first.
    _assert_ids(expire(wider, NOW + 2 * TTL + 3, TTL), _one(posted.view.request_id), "the other host's")
    assert_equal(len(expire(wider, NOW + 2 * TTL + 4, TTL)), 0)
    _assert_ids(expire(wider, NOW + 2 * TTL + 5, TTL), _one(id), "this key's")


# Proves: a renewal that expires keeps its round and the host it renews, the host still holds its key for a renewal, no MAC
# is bound by the expired request, and the same renewal posted again waits as a new request of the same round.
# Catches: a renewal that expires into a broken host (its host row names the request's key) or comes back as a new round.
def test_an_expired_renewal_keeps_its_host_and_round() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var store = _store(MemoryRecords())
    var key = HostKey.new()
    var id = _post(store, key, "m-1", NOW)
    _ = approve(store, id, id, decision("web-1", False), NOW)
    _ = issue(store, ca, id)
    var web = host_id("web-1")
    var renewing = post(store, renewal_request(key, "m-1", "web-1"), NOW + 10)
    assert_equal(String(renewing.view.request_id), String(id))
    assert_equal(renewing.view.round, UInt32(1))

    var swept = expire(store, NOW + 10 + TTL + 1, TTL)
    _assert_ids(swept, _one(id), "swept")
    assert_equal(swept[0].round, UInt32(1))
    assert_true(Bool(swept[0].renewal_of))
    assert_equal(String(swept[0].renewal_of.value()), "web-1")
    assert_true(store.renewal_allowed(web, id))
    assert_equal(len(store.bound_macs()), 0)

    var again = post(store, renewal_request(key, "m-1", "web-1"), NOW + 10 + TTL + 2)
    assert_equal(again.view.state, "pending")
    assert_equal(again.view.round, UInt32(1))
    assert_false(again.reposted)


# Proves: a sweep stopped at any operation the records are asked for reports the failure with the injected text, the
# request is then either waiting or expired, and expired exactly once by the sweeps after.
# Catches: a sweep that fails silently or leaves a request half expired.
def test_a_sweep_that_fails_is_an_error_and_the_next_one_finishes_it() raises:
    var probe_records = MemoryRecords()
    var probe = _store(probe_records)
    _ = _post(probe, HostKey.new(), "m-1", NOW)
    var base = probe_records.count()
    assert_equal(len(expire(probe, NOW + TTL + 1, TTL)), 1)
    var total = probe_records.count() - base
    assert_true(total > 0)
    for n in range(1, total + 1):
        var records = MemoryRecords()
        var store = _store(records)
        var id = _post(store, HostKey.new(), "m-1", NOW)
        records.fail_at(records.count() + n)
        var failed = _expire_failed(store, NOW + TTL + 1, TTL)
        records.fail_at(0)
        var label = "operation " + String(n)
        assert_true(Bool(failed), label)
        assert_true("injected failure at operation" in String(failed.value()), label)
        var reader = _store(records)
        var state = _state(reader, id, NOW + TTL + 1)
        assert_true(state == "pending" or state == "expired", label)
        var finisher = _store(records)
        var finished = expire(finisher, NOW + TTL + 2, TTL)
        var expected = 0
        if state == "pending":
            expected = 1
        assert_equal(len(finished), expected, label)
        _assert_ids(reader.expired(NOW + TTL + 2), _one(id), label)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
