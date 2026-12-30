# =============================================================================
# test_store_post.mojo -- posting a request to the enrollment store: the same key
# posted again, duplicate claims, renewals, the pending cap, the Mac nonce flag,
# and the MAC addresses an enrolled host binds.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/tests/store.rs (`a_reposted_request_is_
# the_same_request`, `a_second_request_with_the_same_machine_id_or_key_is_
# duplicate_claim`, `a_renewal_from_another_machine_is_a_duplicate_claim`, `a_host_
# offline_past_expiry_returns_as_a_renewal_request`), tests/recorded.rs (`a_full_
# pending_queue_keeps_existing_requests`, `a_renewal_round_counts_against_the_cap`,
# `a_request_says_whether_it_presented_a_mac_nonce`) and tests/macs.rs (`a_new_key_
# claiming_a_bound_mac_is_a_duplicate_claim`, `only_an_enrolled_hosts_own_maker_
# macs_bind`, `a_host_whose_request_is_missing_fails_the_post`), over `MemoryRecords`
# (the Mojo coordinator serves Postgres only, so there is no directory of files:
# "a file" is a record, "files in a directory" is a count of records, and a store
# "opened again over the same files" is a second store over a copy of the records
# handle). The clock is `SettableClock`; nothing here reads the wall clock.
#
# Not ported, by reason:
# - The tracing events the Rust tests capture (`duplicate enrollment claim` with its
#   reason, in store.rs, `a_new_key_claiming_a_bound_mac...` and the renewal test
#   of store.rs): the Mojo `log` has no capture sink at the pinned komira commit,
#   so each of these tests asserts the outcome that the log line accompanies (the
#   request's state) and no log text.
# - The host-id re-use half of store.rs `a_second_request...` is the same assertion
#   as test_store_approve.mojo's duplicate-claim approval; it is not repeated here.
# - store.rs `two_approvals_for_one_host_id_admit_one`, `a_denied_host_is_refused_
#   by_is_denied...`, `two_live_daemons_on_one_id_are_duplicate`, `approval_for_a_
#   different_key_is_refused` are in test_store_approve.mojo; the poll and issue
#   tests of store.rs are in test_store_issue.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_proto

from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import HostId, KeyHash, MacAddress
from hostkeeper_enrollment.records import DEFAULT_MAX_PENDING
from hostkeeper_enrollment.rows import RequestView
from hostkeeper_enrollment.store_approve import approve
from hostkeeper_enrollment.store_core import EnrollmentStore, NewRequest
from hostkeeper_enrollment.store_errors import (
    ApproveError,
    IssueError,
    PostError,
    REASON_HOST_REQUEST_MISSING,
)
from hostkeeper_enrollment.store_issue import issue
from hostkeeper_enrollment.store_post import post
from hostkeeper_enrollment.store_reject import deny
from hostkeeper_enrollment.testing import (
    HostKey,
    NOW,
    SettableClock,
    claims,
    decision,
    fixture_ca,
    forget_request,
    host_id,
    new_request,
    renewal_request,
)
from hostkeeper_enrollment.issue import Ca, HOST_VALIDITY_SECS

comptime Store = EnrollmentStore[MemoryRecords]
comptime MAC_SERIAL = "C02XK1ABJG5J"


def _store(records: MemoryRecords) -> Store:
    """A store over the records: a second one over a copy of the handle is the same store opened again."""
    return Store(records.copy())


def _view(mut store: Store, id: KeyHash, now: UInt64) raises -> RequestView:
    var held = store.request(id, now)
    if not held:
        raise Error(String("no request ") + id.to_hex())
    return held.take()


def _pending_digest(mut store: Store, now: UInt64) raises -> List[String]:
    """What the pending list shows, as text: each request's id, state and post time, in the list's order."""
    var out = List[String]()
    var views = store.pending(now)
    for i in range(len(views)):
        out.append(
            views[i].request_id.to_hex()
            + " "
            + views[i].state
            + " "
            + String(views[i].posted_unix)
        )
    return out^


def _post_refusal(
    mut store: Store, request: NewRequest, now: UInt64
) raises -> PostError:
    var caught = Optional[PostError]()
    try:
        _ = post(store, request.copy(), now)
    except e:
        caught = Optional[PostError](e^)
    if not caught:
        raise Error("the request was posted")
    return caught.take()


def _issue_refusal(
    mut store: Store, ca: Ca[SettableClock], id: KeyHash
) raises -> IssueError:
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
) raises -> List[UInt8]:
    """Posts, approves as `host` and issues the enrollment of `key`; the certificate."""
    var posted = post(store, new_request(key, machine_id), NOW)
    var id = posted.view.request_id.copy()
    _ = approve(store, id, id, decision(host, False), NOW)
    return issue(store, ca, id).certificate_der.copy()


def _claiming(
    key: HostKey, machine_id: String, addresses: List[String], bmc: String
) raises -> NewRequest:
    """A first enrollment of `key` from `machine_id`, claiming `addresses` and the BMC MAC `bmc`."""
    var out = new_request(key, machine_id)
    out.claims.addresses = addresses.copy()
    out.claims.bmc_mac = bmc
    return out^


def _mac_request(key: HostKey, machine_id: String, serial: String) raises -> NewRequest:
    """A Mac's request: its claims carry `serial`, and it presented a nonce."""
    var out = new_request(key, machine_id)
    out.claims.mac_serial = serial
    out.mac_nonce_presented = True
    return out^


def _enrolled(mut store: Store, request: NewRequest, host: String) raises:
    """Posts `request` and approves it as `host`."""
    var id = post(store, request.copy(), NOW).view.request_id.copy()
    _ = approve(store, id, id, decision(host, False), NOW)


def _one(text: String) -> List[String]:
    var out = List[String]()
    out.append(text)
    return out^


def _two(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _is_host(held: Optional[HostId], text: String) -> Bool:
    if not held:
        return False
    return held.value().as_str() == text


def _macs_text(macs: List[MacAddress]) -> List[String]:
    var out = List[String]()
    for i in range(len(macs)):
        out.append(String(macs[i]))
    return out^


# Proves: posting the same key twice is one request in one place of the queue (the
# first post's time kept, the second flagged `reposted`); the request id is the
# SHA-256 of the CSR's key; a CSR outside the profile is refused `bad_csr` before
# anything is written; requests with no machine id are never duplicates of one
# another; and an id nothing was posted under reads as absent.
# Catches: a re-post that makes a second row or a second place in the queue, a
# request id that is not the SHA-256 of the CSR's key, a refused request that
# leaves a record behind, and two requests without a machine id flagged as one
# machine's.
def test_a_reposted_request_is_the_same_request() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    var first = post(store, new_request(key, "m-1"), NOW)
    var again = post(store, new_request(key, "m-1"), NOW + 30)
    assert_true(first.view.request_id == key.key_hash())
    assert_true(first.view.request_id == again.view.request_id)
    assert_equal(first.view.state, "pending")
    assert_equal(again.view.state, "pending")
    assert_false(first.reposted)
    assert_true(again.reposted)
    assert_equal(len(records.requests()), 1)
    assert_equal(len(store.pending(NOW)), 1)
    var view = _view(store, first.view.request_id, NOW)
    assert_equal(view.posted_unix, NOW)  # the first post is kept
    assert_equal(encode_proto(view.claims), encode_proto(claims("m-1")))
    assert_equal(view.image, "hostkeeper-image-1")
    assert_equal(view.round, UInt32(0))
    assert_false(view.renewal_of)
    assert_false(view.host_id)
    # A CSR that is not in profile is refused before anything is written.
    var bad = new_request(key, "m-1")
    bad.csr_der = List[UInt8](String("no").as_bytes())
    var refused = _post_refusal(store, bad, NOW)
    assert_equal(refused.kind, PostError.PROFILE)
    assert_equal(refused.token(), "bad_csr")
    assert_equal(len(records.requests()), 1)
    # Requests without a machine id are never duplicates of one another.
    var a = post(store, new_request(HostKey.new(), ""), NOW)
    var b = post(store, new_request(HostKey.new(), ""), NOW)
    assert_equal(a.view.state, "pending")
    assert_equal(b.view.state, "pending")
    assert_equal(len(store.pending(NOW)), 3)
    assert_false(store.request(KeyHash.of_spki(String("no such key").as_bytes()), NOW))


# Proves: a second key with another request's machine id is a `duplicate_claim`
# that cannot be issued before an operator approves it; the same key coming back
# from another machine id is a `duplicate_claim` too (reposted); an operator's
# explicit approval is the way out; and an issued key coming back from another
# machine stays issued.
# Catches: a second claim of a machine id, or a key back from another machine,
# left unflagged, a flagged request issued before an operator approved it, and a
# flag that takes an issued request back out of `issued`.
def test_a_second_request_with_the_same_machine_id_or_key_is_duplicate_claim() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var records = MemoryRecords()
    var store = _store(records)
    var first = HostKey.new()
    var second = HostKey.new()
    _ = post(store, new_request(first, "m-1"), NOW)
    var posted = post(store, new_request(second, "m-1"), NOW)
    assert_equal(posted.view.state, "duplicate_claim")
    assert_false(posted.reposted)
    var not_approved = _issue_refusal(store, ca, posted.view.request_id)
    assert_equal(not_approved.kind, IssueError.NOT_APPROVED)
    assert_equal(not_approved.token(), "not_approved")
    assert_equal(String(not_approved), "the request is DuplicateClaim, not approved")

    # The same key, posted again from another machine.
    var third = HostKey.new()
    _ = post(store, new_request(third, "m-3"), NOW)
    var reposted = post(store, new_request(third, "m-4"), NOW)
    assert_equal(reposted.view.state, "duplicate_claim")
    assert_true(reposted.reposted)
    assert_equal(len(records.requests()), 3)
    assert_equal(len(store.pending(NOW)), 3)
    # An explicit approval is the one way out.
    var id = reposted.view.request_id.copy()
    _ = approve(store, id, id, decision("web-3", False), NOW)
    # An issued key coming back from another machine stays issued.
    _ = issue(store, ca, id)
    var late = post(store, new_request(third, "m-5"), NOW)
    assert_equal(late.view.state, "issued")


# Proves: a renewal from a machine id other than the host's is a `duplicate_claim`;
# and when another key took the host id over before the renewal is approved, the
# renewal's approval is refused `host_id_taken`.
# Catches: a renewal from another machine going unflagged, and a renewal approved
# after another key replaced its host.
def test_a_renewal_from_another_machine_is_a_duplicate_claim() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    _ = _enroll(store, ca, key, "m-1", "web-1")
    var posted = post(store, renewal_request(key, "m-2", "web-1"), NOW)
    assert_equal(posted.view.state, "duplicate_claim")
    # Another key takes the host id over before the renewal is approved.
    var newcomer = HostKey.new()
    var taken = post(store, new_request(newcomer, "m-9"), NOW)
    var taken_id = taken.view.request_id.copy()
    _ = approve(store, taken_id, taken_id, decision("web-1", True), NOW)
    var renewing = posted.view.request_id.copy()
    var caught = Optional[ApproveError]()
    try:
        _ = approve(store, renewing, renewing, decision("web-1", True), NOW)
    except e:
        caught = Optional[ApproveError](e^)
    assert_true(Bool(caught))
    assert_equal(caught.value().kind, ApproveError.HOST_ID_TAKEN)


# Proves: a host whose certificate expired returns as a renewal request (same key,
# round 1, `renewal_of` the host), and posting it again is the same request; it is
# approved only under its own host id; its certificate keeps the host id and takes
# the next round, the next serial and a validity from the later time; a renewal for
# another key, an unknown host or a denied host is refused `renewal_not_allowed`
# and writes nothing.
# Catches: a host whose certificate expired being given a new host id, a renewal
# approved under another id, and a `renewal_of` accepted for another key, a denied
# host or an unknown host.
def test_a_host_offline_past_expiry_returns_as_a_renewal_request() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    var first = _enroll(store, ca, key, "m-1", "web-1")
    var later = NOW + HOST_VALIDITY_SECS + 3600
    clock.set(later)
    var posted = post(store, renewal_request(key, "m-1", "web-1"), later)
    assert_true(posted.view.request_id == key.key_hash())
    assert_equal(posted.view.state, "pending")
    assert_equal(posted.view.round, UInt32(1))
    assert_false(posted.reposted)
    assert_true(_is_host(posted.view.renewal_of, "web-1"))
    # Posting the renewal again is the same request.
    var again = post(store, renewal_request(key, "m-1", "web-1"), later)
    assert_equal(again.view.round, UInt32(1))
    assert_true(again.reposted)
    assert_true(_is_host(again.view.renewal_of, "web-1"))
    var id = posted.view.request_id.copy()
    var elsewhere = Optional[ApproveError]()
    try:
        _ = approve(store, id, id, decision("web-2", False), later)
    except e:
        elsewhere = Optional[ApproveError](e^)
    assert_true(Bool(elsewhere))
    assert_equal(elsewhere.value().kind, ApproveError.RENEWAL_OF_OTHER_HOST)
    assert_equal(elsewhere.value().token(), "renewal_of_other_host")
    var approval = approve(store, id, id, decision("web-1", True), later)
    assert_true(approval.renewal)
    var renewed = issue(store, ca, id)
    assert_equal(renewed.host_id.as_str(), "web-1")
    assert_equal(renewed.round, UInt32(1))
    assert_equal(renewed.serial, UInt64(3))
    assert_equal(renewed.not_after, later + HOST_VALIDITY_SECS)
    assert_true(renewed.certificate_der != first)
    assert_equal(len(records.host_ids()), 1)  # no new host id
    assert_equal(len(records.requests()), 1)

    # Refused: another key, an unknown host, a denied host.
    var stranger = HostKey.new()
    var refusals = List[NewRequest]()
    refusals.append(renewal_request(stranger, "m-1", "web-1"))
    refusals.append(renewal_request(key, "m-1", "nobody"))
    for i in range(len(refusals)):
        var err = _post_refusal(store, refusals[i], later)
        assert_equal(err.kind, PostError.RENEWAL_NOT_ALLOWED)
        assert_equal(err.token(), "renewal_not_allowed")
    _ = deny(store, host_id("web-1"))
    var denied = _post_refusal(store, renewal_request(key, "m-1", "web-1"), later)
    assert_equal(denied.kind, PostError.RENEWAL_NOT_ALLOWED)
    assert_equal(len(records.requests()), 1)  # a refused renewal writes nothing


# Proves: with a cap of three, the fourth new request is refused `pending_full`
# with nothing evicted or written (the cap defaults to 256); a repost of a waiting
# request is the same request, full or not; an approved request no longer counts
# against the cap.
# Catches: the newest request evicting an older one, the cap counting approved
# requests, a repost of a waiting request refused as new, and a refusal that writes.
def test_a_full_pending_queue_keeps_existing_requests() raises:
    var records = MemoryRecords()
    var store = _store(records).with_max_pending(3)
    assert_equal(store.max_pending, 3)
    assert_equal(_store(records).max_pending, DEFAULT_MAX_PENDING)
    assert_equal(DEFAULT_MAX_PENDING, 256)
    var keys = List[HostKey]()
    for _ in range(5):
        keys.append(HostKey.new())
    for n in range(3):
        _ = post(store, new_request(keys[n], String("m-") + String(n)), NOW + UInt64(n))
    var before = _pending_digest(store, NOW + 10)
    assert_equal(len(before), 3)
    var refused = _post_refusal(store, new_request(keys[3], "m-3"), NOW + 10)
    assert_equal(refused.kind, PostError.PENDING_FULL)
    assert_equal(refused.token(), "pending_full")
    assert_equal(String(refused), "pending_full: the pending queue is full")
    assert_equal(_pending_digest(store, NOW + 10), before)  # nothing evicted
    assert_false(store.request(keys[3].key_hash(), NOW + 10))

    # A repost of a waiting request is the same request, full or not.
    var again = post(store, new_request(keys[0], "m-0"), NOW + 20)
    assert_true(again.reposted)
    assert_equal(_pending_digest(store, NOW + 20), before)

    # An approved request no longer counts.
    var first = keys[0].key_hash()
    _ = approve(store, first, first, decision("web-1", False), NOW + 25)
    _ = post(store, new_request(keys[3], "m-3"), NOW + 30)  # room after an approval
    var full_again = _post_refusal(store, new_request(keys[4], "m-4"), NOW + 40)
    assert_equal(full_again.kind, PostError.PENDING_FULL)


# Proves: a renewal round that would wait in a full queue is refused `pending_full`
# like any new request.
# Catches: a renewal round that starts while the queue is full and waits beside it.
def test_a_renewal_round_counts_against_the_cap() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var store = _store(MemoryRecords()).with_max_pending(1)
    var key = HostKey.new()
    var id = post(store, new_request(key, "m-1"), NOW).view.request_id.copy()
    _ = approve(store, id, id, decision("web-1", False), NOW)
    _ = issue(store, ca, id)
    _ = post(store, new_request(HostKey.new(), "m-2"), NOW)  # one waits
    var refused = _post_refusal(store, renewal_request(key, "m-1", "web-1"), NOW)
    assert_equal(refused.kind, PostError.PENDING_FULL)


# Proves: a request records whether its poster presented a Mac nonce: a repost with
# one marks it, a second one leaves it marked, a repost without one does not unmark
# it, and an approved request is not marked by a later repost.
# Catches: a request's Mac nonce flag lost, or set on a request no longer waiting.
def test_a_request_says_whether_it_presented_a_mac_nonce() raises:
    var store = _store(MemoryRecords())
    var key = HostKey.new()
    var id = post(store, new_request(key, "m-1"), NOW).view.request_id.copy()
    assert_false(_view(store, id, NOW).mac_nonce_presented)
    _ = post(store, _mac_request(key, "m-1", MAC_SERIAL), NOW)
    assert_true(_view(store, id, NOW).mac_nonce_presented)  # a repost with a nonce marks it
    _ = post(store, _mac_request(key, "m-1", MAC_SERIAL), NOW)
    assert_true(_view(store, id, NOW).mac_nonce_presented)  # a second one leaves it marked
    _ = post(store, new_request(key, "m-1"), NOW)
    assert_true(_view(store, id, NOW).mac_nonce_presented)  # one without does not unmark it

    var other = HostKey.new()
    var late = post(store, new_request(other, "m-2"), NOW).view.request_id.copy()
    _ = approve(store, late, late, decision("web-2", False), NOW)
    _ = post(store, _mac_request(other, "m-2", MAC_SERIAL), NOW)
    assert_false(_view(store, late, NOW).mac_nonce_presented)  # an approved request is not marked


# Proves: a new key claiming a data MAC or the BMC MAC of an enrolled host, in any
# spelling, is a `duplicate_claim` (also read so by a store opened again over the
# same records), and the enrolled host's own MACs are the bound ones, each in its
# one spelling and sorted.
# Catches: a second machine (or the same machine with a wiped disk and a new key)
# claiming a bound MAC taken as an ordinary pending request, and the flag lost on
# the request across a reopen.
def test_a_new_key_claiming_a_bound_mac_is_a_duplicate_claim() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enrolled(
        store,
        _claiming(HostKey.new(), "m-1", _one("0c:c4:7a:00:00:02"), "0c:c4:7a:00:00:01"),
        "web-1",
    )
    var addresses = List[List[String]]()
    var bmcs = List[String]()
    addresses.append(_one("0C-C4-7A-00-00-02"))
    bmcs.append("")
    addresses.append(_one("0c:c4:7a:00:00:09"))
    bmcs.append("0C:C4:7A:00:00:01")
    addresses.append(_one("0c:c4:7a:00:00:01"))
    bmcs.append("")
    for n in range(len(addresses)):
        var key = HostKey.new()
        var posted = post(
            store,
            _claiming(key, String("m-new-") + String(n), addresses[n], bmcs[n]),
            NOW,
        )
        assert_equal(posted.view.state, "duplicate_claim", String(n))
        var reopened = _store(records)
        assert_equal(_view(reopened, key.key_hash(), NOW).state, "duplicate_claim")
    var bound = _macs_text(store.bound_macs())
    assert_equal(len(bound), 2)
    assert_equal(bound[0], "0c:c4:7a:00:00:01")
    assert_equal(bound[1], "0c:c4:7a:00:00:02")


# Proves: no MAC is bound by a request no operator approved, by a host that is
# denied, by a key a replacement took the host id from, or by a made-up
# (locally administered) address two hosts share; and a renewal of the enrolled
# host is not flagged by its own MACs: only the two enrolled hosts' maker MACs bind.
# Catches: a MAC bound by a pending request, a denied host, a replaced key or a
# made-up address, and a renewal flagged by the MACs it is renewing.
def test_only_an_enrolled_hosts_own_maker_macs_bind() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var store = _store(MemoryRecords())
    var waiting = HostKey.new()
    _ = post(store, _claiming(waiting, "m-0", _one("0c:c4:7a:00:00:10"), ""), NOW)
    var posted = post(
        store, _claiming(HostKey.new(), "m-1", _one("0c:c4:7a:00:00:10"), ""), NOW
    )
    assert_equal(posted.view.state, "pending")  # a pending request binds nothing

    var renewing = HostKey.new()
    _enrolled(
        store,
        _claiming(renewing, "m-2", _two("0c:c4:7a:00:00:20", "02:42:ac:11:00:02"), ""),
        "web-2",
    )
    _ = issue(store, ca, renewing.key_hash())
    var shared = post(
        store, _claiming(HostKey.new(), "m-3", _one("02:42:ac:11:00:02"), ""), NOW
    )
    assert_equal(shared.view.state, "pending")  # a made-up address binds nothing
    var renewal = renewal_request(renewing, "m-2", "web-2")
    renewal.claims.addresses = _one("0c:c4:7a:00:00:20")
    var renewed = post(store, renewal, NOW)
    assert_equal(renewed.view.state, "pending")  # a renewal keeps its own MACs
    assert_equal(renewed.view.round, UInt32(1))
    assert_false(renewed.reposted)

    var denied = HostKey.new()
    _enrolled(store, _claiming(denied, "m-4", _one("0c:c4:7a:00:00:40"), ""), "web-4")
    _ = deny(store, host_id("web-4"))
    var after_deny = post(
        store, _claiming(HostKey.new(), "m-5", _one("0c:c4:7a:00:00:40"), ""), NOW
    )
    assert_equal(after_deny.view.state, "pending")  # a denied host binds nothing

    var old = HostKey.new()
    _enrolled(store, _claiming(old, "m-6", _one("0c:c4:7a:00:00:60"), ""), "web-6")
    var newer = HostKey.new()
    var id = post(
        store, _claiming(newer, "m-7", _one("0c:c4:7a:00:00:70"), ""), NOW
    ).view.request_id.copy()
    _ = approve(store, id, id, decision("web-6", True), NOW)
    var after_replace = post(
        store, _claiming(HostKey.new(), "m-8", _one("0c:c4:7a:00:00:60"), ""), NOW
    )
    assert_equal(after_replace.view.state, "pending")  # a replaced key binds nothing
    var bound = _macs_text(store.bound_macs())
    assert_equal(len(bound), 2)
    assert_equal(bound[0], "0c:c4:7a:00:00:20")
    assert_equal(bound[1], "0c:c4:7a:00:00:70")


# Proves: when an enrolled host's request record is gone, a new request's post is
# refused as a store failure (`the host's request is missing`, token
# `store_failed`) and writes nothing.
# Catches: a host whose request is gone read as binding nothing, which would let any
# MAC through unflagged.
def test_a_host_whose_request_is_missing_fails_the_post() raises:
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    _enrolled(store, _claiming(key, "m-1", _one("0c:c4:7a:00:00:02"), ""), "web-1")
    forget_request(records, key.key_hash())
    var err = _post_refusal(
        store, _claiming(HostKey.new(), "m-2", _one("0c:c4:7a:00:00:09"), ""), NOW
    )
    assert_equal(err.kind, PostError.STORE)
    assert_equal(err.store.value().detail, REASON_HOST_REQUEST_MISSING)
    assert_equal(err.token(), "store_failed")
    assert_equal(len(records.requests()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
