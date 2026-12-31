# =============================================================================
# test_list_reject_expire.mojo -- `Enrollment.List` (what each pending request shows, the order and the pages, the cap on
# `limit`, page tokens, the pending cap seen through `Enroll`), `Enrollment.Reject`, and the expiry of the requests no operator
# approved within the request TTL with the unenrolled list.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/enrollment/tests/list.rs (`list_reports_claims_key_hash_and_flags_without_secrets`,
# `a_limit_over_the_cap_is_clamped`, `a_page_token_this_coordinator_did_not_give_is_invalid_request`, `a_full_pending_queue_
# keeps_existing_requests`, `a_list_the_store_cannot_read_is_store_failed`), reject.rs (`a_rejected_request_leaves_the_queue_
# its_key_is_refused_and_it_is_audited_once`, `a_rejected_renewal_is_audited_about_the_host_it_renews`, `reject_refuses_what_
# it_cannot_reject_and_changes_nothing`, `a_rejection_makes_room_in_a_full_pending_queue`) and expiry.rs (`a_request_over_the_
# ttl_is_unenrolled_with_one_audit_entry`, `an_approval_after_expiry_is_refused`, `the_sweep_uses_the_configured_ttl`, `a_key_
# posted_again_after_expiry_is_a_new_request`, `the_unenrolled_list_pages_in_order_and_holds_only_expired_requests`). The tick
# of the Rust expiry tests is one call of `expire_requests` with the clock set; no test waits.
#
# Not ported:
# - reject.rs `reject_refuses_what_it_cannot_reject_and_changes_nothing`: the callers with no token and with the CI's token
#   (`unauthorized`, `forbidden`) and the coordinator without enrollment are the operator service's (step H11); the rest is.
# - expiry.rs `an_expiry_whose_entry_did_not_land_is_audited_at_the_next_start`, the restart tests that follow it and the
#   log-line test: the start-up repair of the audit belongs to the Coordinator (step H9); the tick (`reload_all`) is the
#   Coordinator's, `expire_requests` is what it calls.
# - The Rust `FaultFs` operation numbers of `a_list_the_store_cannot_read...`, `reject_refuses...`: the in-memory records'
#   `fail_at` is used instead.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_proto

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.records import DEFAULT_MAX_PENDING
from hostkeeper_enrollment.testing import NOW, HostKey
from hostkeeper_proto.agent import Claims, CoordinatorRefusal, EnrollRequest, EnrollState, PollRequest, PollResponse, PollState
from hostkeeper_proto.enrollment import (
    EnrollmentRequestState,
    InventoryMatch,
    ListPendingRequest,
    ListPendingResponse,
    PendingEnrollment,
    RejectRequest,
)

from hostkeeper_coordinator_enrollment.approve import approve, token_of
from hostkeeper_coordinator_enrollment.errors import CoordinatorCode, RpcError
from hostkeeper_coordinator_enrollment.pending_list import MAX_PENDING_PAGE, list_pending
from hostkeeper_coordinator_enrollment.reject import DEFAULT_REQUEST_TTL_SECS, expire_requests, reject
from hostkeeper_coordinator_enrollment.testing import (
    Rig,
    SERIAL,
    approval,
    enroll_request,
    enrolled,
    mac_request,
    signed_poll,
)

comptime TTL = DEFAULT_REQUEST_TTL_SECS


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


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


def _after(rig: Rig[MemoryRecords], skip: Int) raises -> List[AuditEntry]:
    var all = rig.ops.entries()
    var out = List[AuditEntry]()
    for i in range(skip, len(all)):
        out.append(all[i].copy())
    return out^


def _check(entry: AuditEntry, by: String, action: String, node: Optional[String], reason: String) raises:
    assert_equal(entry.by, by)
    assert_equal(entry.action, action)
    assert_equal(_text(entry.node_id), _text(node))
    assert_equal(_text(entry.reason), String("some:") + reason)


def _post(mut rig: Rig[MemoryRecords], key: HostKey, machine: String) raises -> EnrollState:
    return rig.enrollment.enroll(enroll_request(key, machine)).state


def _page(
    mut rig: Rig[MemoryRecords], limit: UInt32, page_token: String, unenrolled: Bool
) raises -> ListPendingResponse:
    return list_pending(
        rig.enrollment, ListPendingRequest(limit, page_token, unenrolled), rig.ops.records(), rig.clock.now_unix()
    )


def _listed(mut rig: Rig[MemoryRecords], unenrolled: Bool) raises -> List[PendingEnrollment]:
    return _page(rig, 0, "", unenrolled).requests.copy()


def _ids_of(listed: List[PendingEnrollment]) -> List[String]:
    var out = List[String]()
    for i in range(len(listed)):
        out.append(listed[i].request_id)
    return out^


def _paged_ids(mut rig: Rig[MemoryRecords], limit: UInt32, unenrolled: Bool) raises -> List[String]:
    """The request ids of every page of the list, `limit` at a time."""
    var out = List[String]()
    var token = String()
    while True:
        var page = _page(rig, limit, token, unenrolled)
        assert_true(len(page.requests) <= Int(limit) or limit == 0, "a page is no longer than its limit")
        for i in range(len(page.requests)):
            out.append(page.requests[i].request_id)
        token = page.next_page_token
        if token == "":
            return out^


def _same(got: List[String], want: List[String], why: String) raises:
    assert_equal(len(got), len(want), why)
    for i in range(len(want)):
        assert_equal(got[i], want[i], why)


def _list_refusal(mut rig: Rig[MemoryRecords], limit: UInt32, token: String) raises -> String:
    """The token the list is refused with, or `listed`."""
    var records = rig.ops.records()
    try:
        _ = list_pending(rig.enrollment, ListPendingRequest(limit, token, False), records, rig.clock.now_unix())
    except refusal:
        return token_of(refusal)
    return String("listed")


def _enroll_refusal(mut rig: Rig[MemoryRecords], request: EnrollRequest) raises -> Optional[RpcError]:
    try:
        _ = rig.enrollment.enroll(request)
    except e:
        return Optional[RpcError](e)
    return Optional[RpcError]()


def _poll(mut rig: Rig[MemoryRecords], key: HostKey) raises -> PollResponse:
    """An unsigned `Poll` for `key`'s request, then one signed over the nonce it gave."""
    var id = key.key_hash()
    var challenge = rig.enrollment.poll(PollRequest(id.to_hex(), List[UInt8](), List[UInt8]()))
    return rig.enrollment.poll(signed_poll(key, id, Span(challenge.nonce)))


def _same_claims(got: Optional[Claims], want: Claims) raises:
    assert_true(Bool(got), "claims are listed")
    var claims = got.value().copy()
    assert_equal(claims.machine_id, want.machine_id)
    assert_equal(claims.dmi_serial, want.dmi_serial)
    assert_equal(claims.product_uuid, want.product_uuid)
    _same(claims.addresses, want.addresses, "addresses")
    assert_equal(claims.mac_serial, want.mac_serial)
    assert_equal(claims.platform_uuid, want.platform_uuid)
    assert_equal(claims.bmc_mac, want.bmc_mac)


def _is_listed_as(
    listed: PendingEnrollment, key: HostKey, claims: Claims, first_seen: UInt64, renewal_of: String, duplicate: Bool
) raises:
    """The entry of a pending request as `Enroll` posted it: no match (no inventory record is held), no secret."""
    assert_equal(listed.request_id, key.key_hash().to_hex())
    assert_equal(listed.key_sha256, key.key_hash().to_hex())
    _same_claims(listed.claims, claims)
    assert_equal(listed.image, "hostkeeper-image-1")
    assert_equal(listed.first_seen_unix, first_seen)
    assert_equal(listed.renewal_of, renewal_of)
    assert_equal(listed.duplicate_claim, duplicate)
    # The nonce a Mac presented is ignored: no flag says it did.
    assert_false(listed.mac_nonce_presented)
    assert_equal(listed.inventory_match.value, InventoryMatch.INVENTORY_MATCH_UNMATCHED)
    assert_equal(listed.record_host_id, "")
    assert_equal(len(listed.candidate_host_ids), 0)
    assert_equal(len(listed.contested_by), 0)
    assert_equal(listed.state.value, EnrollmentRequestState.ENROLLMENT_REQUEST_STATE_PENDING)
    assert_equal(listed.unenrolled_reason, "")
    assert_equal(listed.unenrolled_unix, 0)
    assert_equal(listed.request_ttl_secs, 0)


def _contains(haystack: List[UInt8], needle: List[UInt8]) -> Bool:
    if len(needle) == 0 or len(needle) > len(haystack):
        return False
    for start in range(len(haystack) - len(needle) + 1):
        var same = True
        for i in range(len(needle)):
            if haystack[start + i] != needle[i]:
                same = False
                break
        if same:
            return True
    return False


# Proves: the list shows the pending requests oldest first (the time first seen, then the request id), each with what the
# host claimed, its key hash and its flags (a duplicate claim, a renewal's host), no secret (neither the CSR nor the nonce a
# Mac presented is in the answer), and the same requests in the same order, each once, whatever the page size.
# Catches: a page that repeats or skips a request, an order that is not first seen then request id, a flag or claim left out,
# and a CSR or nonce in an answer.
def test_list_reports_claims_key_hash_and_flags_without_secrets() raises:
    var rig = Rig[MemoryRecords].memory().with_max_pending(300)
    var renewing = HostKey.new()
    _ = enrolled(rig, renewing, "machine-9", "s9")
    var plain = HostKey.new()
    var clone = HostKey.new()
    var mac = HostKey.new()
    var nonce = List[UInt8]()
    for byte in range(32):
        nonce.append(UInt8(byte + 1))
    rig.clock.set(NOW + 3)
    var plain_request = enroll_request(plain, "machine-1")
    plain_request.claims = Optional[Claims](
        Claims("machine-1", "DMI-1", "uuid-1", _strings("192.0.2.10", "2001:db8::10"), "", "", "")
    )
    _ = rig.enrollment.enroll(plain_request)
    rig.clock.set(NOW + 1)
    assert_equal(_post(rig, clone, "machine-1").value, EnrollState.ENROLL_STATE_DUPLICATE_CLAIM)
    rig.clock.set(NOW + 2)
    var mac_enroll = mac_request(mac, "machine-mac", SERIAL, Span(nonce))
    _ = rig.enrollment.enroll(mac_enroll)
    rig.clock.set(NOW + 3)
    var renewal = enroll_request(renewing, "machine-9")
    renewal.renewal_of = "s9"
    _ = rig.enrollment.enroll(renewal)

    var all = _page(rig, 0, "", False)
    assert_equal(len(all.requests), 4)
    assert_equal(all.next_page_token, "")
    var third = List[String]()
    third.append(plain.key_hash().to_hex())
    third.append(renewing.key_hash().to_hex())
    if third[1] < third[0]:
        var held = third[0]
        third[0] = third[1]
        third[1] = held
    var expected = _strings(clone.key_hash().to_hex(), mac.key_hash().to_hex(), third[0], third[1])
    _same(_ids_of(all.requests), expected, "oldest first, then by request id")
    _is_listed_as(all.requests[0], clone, enroll_request(clone, "machine-1").claims.value(), NOW + 1, "", True)
    _is_listed_as(all.requests[1], mac, mac_enroll.claims.value(), NOW + 2, "", False)
    for i in range(2, 4):
        if all.requests[i].request_id == plain.key_hash().to_hex():
            _is_listed_as(all.requests[i], plain, plain_request.claims.value(), NOW + 3, "", False)
        else:
            _is_listed_as(all.requests[i], renewing, enroll_request(renewing, "machine-9").claims.value(), NOW + 3, "s9", False)

    # A page at a time, each request once, in the same order, whatever the page size.
    for limit in range(1, 4):
        _same(_paged_ids(rig, UInt32(limit), False), expected, String("limit ") + String(limit))
    # The answer holds neither a CSR nor the nonce.
    var bytes = encode_proto(all)
    assert_false(_contains(bytes, mac_enroll.csr_der))
    assert_false(_contains(bytes, nonce))


# Proves: a `limit` of 0 is the cap and a `limit` over the cap is clamped to it: 257 requests listed with limit 0, 257 or
# 100000 give a page of 256 and a token, and the pages are 256 and 1.
# Catches: a `limit` over the cap answered whole, or 0 not meaning the cap.
def test_a_limit_over_the_cap_is_clamped() raises:
    var rig = Rig[MemoryRecords].memory().with_max_pending(300)
    for n in range(MAX_PENDING_PAGE + 1):
        _ = _post(rig, HostKey.new(), String("machine-") + String(n))
    var limits = List[UInt32]()
    limits.append(0)
    limits.append(257)
    limits.append(100_000)
    for i in range(len(limits)):
        var page = _page(rig, limits[i], "", False)
        assert_equal(len(page.requests), MAX_PENDING_PAGE, String("limit ") + String(limits[i]))
        assert_true(page.next_page_token != "")
    var first = _page(rig, 0, "", False)
    var second = _page(rig, 0, first.next_page_token, False)
    assert_equal(len(first.requests), MAX_PENDING_PAGE)
    assert_equal(len(second.requests), 1)
    assert_equal(second.next_page_token, "")


# Proves: a page token the coordinator did not give (`x`, `5`, `5-zz`, a sign before the time, an upper-case id) is
# `invalid_request`; a page goes on after the last request of the page before whatever was approved in between: with the
# first request approved, the next page still starts at the second.
# Catches: a page token the coordinator did not give being read as a place in the list, and a page going on wrongly after a
# request on an earlier page was approved.
def test_a_page_token_this_coordinator_did_not_give_is_invalid_request() raises:
    var rig = Rig[MemoryRecords].memory()
    var keys = List[HostKey]()
    for n in range(3):
        keys.append(HostKey.new())
        rig.clock.set(NOW + UInt64(n))
        _ = _post(rig, keys[n], String("machine-") + String(n))
    var hex = keys[0].key_hash().to_hex()
    var tokens = _strings("x", "5", "5-zz", String("+5-") + hex, String("-") + hex, String("5-") + hex.upper())
    for i in range(len(tokens)):
        assert_equal(_list_refusal(rig, 1, tokens[i]), "invalid_request", tokens[i])

    var first = _page(rig, 1, "", False)
    assert_equal(first.requests[0].request_id, hex)
    # The first request is approved; the next page still starts at the second.
    _ = approve(rig.enrollment, approval(keys[0], "s1"), _none(), "operator")
    var next = _page(rig, 1, first.next_page_token, False)
    assert_equal(next.requests[0].request_id, keys[1].key_hash().to_hex())


# Proves: with the queue full (3 requests allowed to wait) a new request is refused `pending_full` with the code
# RESOURCE_EXHAUSTED and the message `pending_full`, and the waiting requests are as they were; a repost of a waiting request
# is still accepted as that request; once one is approved there is room for one more and then the queue is full again.
# Catches: the newest request evicting an older one, a refusal other than `pending_full` with RESOURCE_EXHAUSTED, the cap
# counting approved requests, and a repost of a waiting request refused as a new one.
def test_a_full_pending_queue_keeps_existing_requests() raises:
    var rig = Rig[MemoryRecords].memory().with_max_pending(3)
    var keys = List[HostKey]()
    for n in range(5):
        keys.append(HostKey.new())
    for n in range(3):
        _ = _post(rig, keys[n], String("machine-") + String(n))
    var before = _ids_of(_listed(rig, False))
    assert_equal(len(before), 3)

    var refused = _enroll_refusal(rig, enroll_request(keys[3], "machine-3"))
    assert_true(Bool(refused), "the queue is full")
    assert_equal(refused.value().refusal.value, CoordinatorRefusal.COORDINATOR_REFUSAL_PENDING_FULL)
    assert_equal(refused.value().code(), CoordinatorCode.RESOURCE_EXHAUSTED)
    assert_equal(refused.value().message(), "pending_full")
    _same(_ids_of(_listed(rig, False)), before, "the waiting requests are as they were")

    # The first request posted again is still the same request.
    var again = rig.enrollment.enroll(enroll_request(keys[0], "machine-0"))
    assert_equal(again.request_id, keys[0].key_hash().to_hex())
    assert_equal(again.state.value, EnrollState.ENROLL_STATE_PENDING)
    # One of them is still approved, and then there is room.
    _ = approve(rig.enrollment, approval(keys[1], "s1"), _none(), "operator")
    _ = rig.enrollment.enroll(enroll_request(keys[3], "machine-3"))
    var full = _enroll_refusal(rig, enroll_request(keys[4], "machine-4"))
    assert_true(Bool(full), "the queue is full again")
    assert_equal(full.value().refusal.value, CoordinatorRefusal.COORDINATOR_REFUSAL_PENDING_FULL)


# Proves: a list whose read of the requests fails is refused `store_failed`, not answered as an empty list.
# Catches: a store that cannot be read answered as an empty list.
def test_a_list_the_store_cannot_read_is_store_failed() raises:
    var records = MemoryRecords()
    var rig = Rig[MemoryRecords].over(records.copy(), NOW)
    _ = _post(rig, HostKey.new(), "machine-1")
    # The read of the requests is the first operation.
    records.fail_at(records.count() + 1)
    assert_equal(_list_refusal(rig, 0, ""), "store_failed")
    assert_equal(len(_listed(rig, False)), 1)


# Proves: `Reject` of a pending request answers its `enroll_reject` entry (by the operator, its reason the request id, the
# claims and the operator's reason, trimmed) about no host, and the audit gains exactly that entry; the request leaves the
# list while another stays; the host's next handshake is refused (its repost is answered not pending, its signed `Poll` is
# answered denied with no certificate, an approval of it is `not_pending`); a second `Reject` succeeds with no entry, and the
# audit holds one `enroll_reject` still.
# Catches: a rejection that leaves the request listed or approvable, a key that can still be issued a certificate, and a
# repeat that audits the rejection twice.
def test_a_rejected_request_leaves_the_queue_its_key_is_refused_and_it_is_audited_once() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    var other = HostKey.new()
    _ = _post(rig, key, "machine-1")
    _ = _post(rig, other, "machine-2")
    var skip = len(rig.ops.entries())

    var answer = reject(rig.enrollment, RejectRequest(key.key_hash().to_hex(), " not one of ours "), "operator")

    var reason = String("request ") + key.key_hash().to_hex() + "; claims machine_id=machine-1; not one of ours"
    assert_true(Bool(answer.entry), "the entry is answered")
    assert_equal(answer.entry.value().action, "enroll_reject")
    assert_equal(_text(answer.entry.value().reason), String("some:") + reason)
    assert_false(Bool(answer.entry.value().node_id), "a new request names no host")
    var lines = _after(rig, skip)
    assert_equal(len(lines), 1)
    _check(lines[0], "operator", "enroll_reject", Optional[String](), reason)
    _same(_ids_of(_listed(rig, False)), _strings(other.key_hash().to_hex()), "only the other request is listed")

    # Not pending: the repost changes nothing.
    assert_equal(_post(rig, key, "machine-1").value, EnrollState.ENROLL_STATE_UNSPECIFIED)
    var polled = _poll(rig, key)
    assert_equal(polled.state.value, PollState.POLL_STATE_DENIED)
    assert_equal(len(polled.certificate_der), 0)
    var refused = String("approved")
    var again_input = approval(key, "s1")
    try:
        _ = approve(rig.enrollment, again_input, _none(), "operator")
    except refusal:
        refused = token_of(refusal)
    assert_equal(refused, "not_pending")

    var again = reject(rig.enrollment, RejectRequest(key.key_hash().to_hex(), ""), "operator")
    assert_false(Bool(again.entry), "a repeat is not audited")
    var rejections = 0
    var all = _after(rig, skip)
    for i in range(len(all)):
        if all[i].action == "enroll_reject":
            rejections += 1
    assert_equal(rejections, 1)


# Proves: a rejected renewal is audited about the host it renews, with no operator's reason when none is given (the reason
# ends with the claims); the host's request is denied, so the key cannot renew that way again.
# Catches: a renewal's rejection audited about no host, or a reason invented for an empty one.
def test_a_rejected_renewal_is_audited_about_the_host_it_renews() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _ = enrolled(rig, key, "machine-1", "s1")
    var renewal = enroll_request(key, "machine-1")
    renewal.renewal_of = "s1"
    _ = rig.enrollment.enroll(renewal)
    var skip = len(rig.ops.entries())

    var answer = reject(rig.enrollment, RejectRequest(key.key_hash().to_hex(), ""), "operator")

    var reason = String("request ") + key.key_hash().to_hex() + "; claims machine_id=machine-1"
    var lines = _after(rig, skip)
    assert_equal(len(lines), 1)
    _check(lines[0], "operator", "enroll_reject", Optional[String]("s1"), reason)
    assert_equal(_text(answer.entry.value().node_id), "some:s1")
    assert_equal(rig.enrollment.store.request(key.key_hash(), NOW).value().state, "denied")


# Proves: `Reject` refuses, and audits and changes nothing for: a request id that is no SHA-256 and a reason that breaks its
# rule (a line break, over 256 bytes) (`invalid_request`); a well-formed id of no request (`unknown_request`); a request
# already approved (`not_pending`); and a store whose write fails (`store_failed`); the pending request is still pending.
# Catches: an unknown id answered as success, and an approved host revoked by `Reject` instead of `Hosts.Retire`.
def test_reject_refuses_what_it_cannot_reject_and_changes_nothing() raises:
    var records = MemoryRecords()
    var rig = Rig[MemoryRecords].over(records.copy(), NOW)
    var key = HostKey.new()
    var approved = HostKey.new()
    _ = _post(rig, key, "machine-1")
    _ = enrolled(rig, approved, "machine-2", "s2")
    var before = len(rig.ops.entries())

    var asked = List[RejectRequest]()
    var tokens = List[String]()
    asked.append(RejectRequest("not-a-hash", ""))
    tokens.append("invalid_request")
    asked.append(RejectRequest(key.key_hash().to_hex(), "line\nbreak"))
    tokens.append("invalid_request")
    asked.append(RejectRequest(key.key_hash().to_hex(), _repeat("x", 257)))
    tokens.append("invalid_request")
    asked.append(RejectRequest(HostKey.new().key_hash().to_hex(), ""))
    tokens.append("unknown_request")
    asked.append(RejectRequest(approved.key_hash().to_hex(), ""))
    tokens.append("not_pending")
    for i in range(len(asked)):
        var refused = String("rejected")
        try:
            _ = reject(rig.enrollment, asked[i], "operator")
        except refusal:
            refused = token_of(refusal)
        assert_equal(refused, tokens[i], String("case ") + String(i))
    assert_equal(len(rig.ops.entries()), before, "nothing is audited")
    assert_equal(rig.enrollment.store.request(key.key_hash(), NOW).value().state, "pending")

    records.fail_at(records.count() + 1)
    var failed = String("rejected")
    var failing = RejectRequest(key.key_hash().to_hex(), "")
    try:
        _ = reject(rig.enrollment, failing, "operator")
    except refusal:
        failed = token_of(refusal)
    assert_equal(failed, "store_failed")
    assert_equal(len(rig.ops.entries()), before, "nothing is audited")
    assert_equal(rig.enrollment.store.request(key.key_hash(), NOW).value().state, "pending")


# Proves: with the default cap of 256 requests waiting, a new host's `Enroll` is refused `pending_full`; once the operator
# rejects one of the waiting requests, the same host's `Enroll` is taken, pending.
# Catches: a rejected request still counted toward the cap, so that the queue only grows.
def test_a_rejection_makes_room_in_a_full_pending_queue() raises:
    var rig = Rig[MemoryRecords].memory()
    assert_equal(DEFAULT_MAX_PENDING, 256)
    var waiting = List[HostKey]()
    for n in range(DEFAULT_MAX_PENDING):
        waiting.append(HostKey.new())
        _ = _post(rig, waiting[n], String("machine-") + String(n))
    var late = HostKey.new()
    var refused = _enroll_refusal(rig, enroll_request(late, "machine-late"))
    assert_true(Bool(refused), "the queue is full")
    assert_equal(refused.value().refusal.value, CoordinatorRefusal.COORDINATOR_REFUSAL_PENDING_FULL)

    _ = reject(rig.enrollment, RejectRequest(waiting[0].key_hash().to_hex(), "lost"), "operator")

    assert_equal(_post(rig, late, "machine-late").value, EnrollState.ENROLL_STATE_PENDING)


# Proves: a request just under the TTL, and exactly at it, stays pending (the sweep expires nothing, audits nothing, lists
# nothing as unenrolled); one second over it the sweep expires it, it is listed unenrolled with its reason, the time and the TTL,
# and the audit holds exactly one `request_expired` entry for it however many sweeps follow; the host's poll is still answered
# pending.
# Catches: an off-by-one at the TTL, an expiry audited at every sweep, an expired request still listed pending, and an
# unenrolled request listed without why.
def test_a_request_over_the_ttl_is_unenrolled_with_one_audit_entry() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _ = _post(rig, key, "machine-1")
    var before = len(rig.ops.entries())

    var edges = List[UInt64]()
    edges.append(NOW + TTL - 1)
    edges.append(NOW + TTL)
    for i in range(len(edges)):
        rig.clock.set(edges[i])
        assert_equal(expire_requests(rig.enrollment), 0, String("at ") + String(edges[i]))
        assert_equal(len(_after(rig, before)), 0, String("at ") + String(edges[i]))
        var pending = _listed(rig, False)
        assert_equal(len(pending), 1, String("at ") + String(edges[i]))
        assert_equal(pending[0].state.value, EnrollmentRequestState.ENROLLMENT_REQUEST_STATE_PENDING)
        assert_equal(len(_listed(rig, True)), 0, String("at ") + String(edges[i]))

    rig.clock.set(NOW + TTL + 1)
    assert_equal(expire_requests(rig.enrollment), 1)
    rig.clock.set(NOW + TTL + 100)
    assert_equal(expire_requests(rig.enrollment), 0)
    var lines = _after(rig, before)
    assert_equal(len(lines), 1, "one entry, at the first sweep past the TTL")
    _check(
        lines[0],
        "coordinator",
        "request_expired",
        Optional[String](),
        String("request ")
        + key.key_hash().to_hex()
        + "; round 0; no operator approved it within "
        + String(TTL)
        + "s",
    )
    assert_equal(len(_listed(rig, False)), 0)
    var unenrolled = _listed(rig, True)
    assert_equal(len(unenrolled), 1)
    assert_equal(unenrolled[0].request_id, key.key_hash().to_hex())
    assert_equal(unenrolled[0].key_sha256, key.key_hash().to_hex())
    _same_claims(unenrolled[0].claims, enroll_request(key, "machine-1").claims.value())
    assert_equal(unenrolled[0].image, "hostkeeper-image-1")
    assert_equal(unenrolled[0].first_seen_unix, NOW)
    assert_equal(unenrolled[0].inventory_match.value, InventoryMatch.INVENTORY_MATCH_UNMATCHED)
    assert_equal(unenrolled[0].state.value, EnrollmentRequestState.ENROLLMENT_REQUEST_STATE_UNENROLLED)
    assert_equal(unenrolled[0].unenrolled_reason, "request_expired")
    assert_equal(unenrolled[0].unenrolled_unix, NOW + TTL + 1)
    assert_equal(unenrolled[0].request_ttl_secs, TTL)
    assert_equal(_poll(rig, key).state.value, PollState.POLL_STATE_PENDING)


# Proves: an operator's approval of an expired request is refused `not_pending`, audited as a refusal, and changes nothing:
# the request stays expired with no host, and its poll is answered pending (no certificate).
# Catches: an expired request approved, so a host whose request lapsed gets a certificate.
def test_an_approval_after_expiry_is_refused() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _ = _post(rig, key, "machine-1")
    rig.clock.set(NOW + TTL + 1)
    assert_equal(expire_requests(rig.enrollment), 1)
    var before = len(rig.ops.entries())

    var refused = String("approved")
    var again_input = approval(key, "s1")
    try:
        _ = approve(rig.enrollment, again_input, _none(), "operator")
    except refusal:
        refused = token_of(refusal)

    assert_equal(refused, "not_pending")
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    assert_equal(lines[0].action, "enroll_approve_refused")
    assert_true(lines[0].reason.value().find("not_pending").or_else(-1) >= 0)
    var view = rig.enrollment.store.request(key.key_hash(), rig.clock.now_unix()).value().copy()
    assert_equal(view.state, "expired")
    assert_false(Bool(view.host_id))
    assert_equal(_poll(rig, key).state.value, PollState.POLL_STATE_PENDING)


# Proves: the request TTL defaults to 72 hours and a configured one reaches the sweep: with 90 seconds, a request is not
# expired at 90 seconds and is at 91.
# Catches: the flag's TTL not reaching the sweep (the default used whatever is configured), and a default other than 72 hours.
def test_the_sweep_uses_the_configured_ttl() raises:
    var unconfigured = Rig[MemoryRecords].memory()
    assert_equal(unconfigured.enrollment.request_ttl_secs, 72 * 3600)
    var rig = Rig[MemoryRecords].memory().with_request_ttl(90)
    assert_equal(rig.enrollment.request_ttl_secs, 90)
    var key = HostKey.new()
    _ = _post(rig, key, "machine-1")
    rig.clock.set(NOW + 90)
    assert_equal(expire_requests(rig.enrollment), 0)
    rig.clock.set(NOW + 91)
    assert_equal(expire_requests(rig.enrollment), 1)
    assert_equal(len(rig.enrollment.store.expired(rig.clock.now_unix())), 1)


# Proves: the host's key posted again after expiry is a new request (`enroll_requested`), pending from that post and listed
# with that time, and its second expiry is audited too: one `request_expired` per expiry, not one per request.
# Catches: a key kept out for good once its request expired, a re-post answered as the expired request, and the second expiry
# of one request id taken as already audited.
def test_a_key_posted_again_after_expiry_is_a_new_request() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _ = _post(rig, key, "machine-1")
    var before = len(rig.ops.entries())
    rig.clock.set(NOW + TTL + 1)
    assert_equal(expire_requests(rig.enrollment), 1)

    rig.clock.set(NOW + TTL + 5)
    assert_equal(_post(rig, key, "machine-1").value, EnrollState.ENROLL_STATE_PENDING)
    var pending = _listed(rig, False)
    assert_equal(len(pending), 1)
    assert_equal(pending[0].first_seen_unix, NOW + TTL + 5)
    assert_equal(len(_listed(rig, True)), 0)

    rig.clock.set(NOW + 2 * TTL + 6)
    assert_equal(expire_requests(rig.enrollment), 1)
    var lines = _after(rig, before)
    assert_equal(len(lines), 3)
    var id = key.key_hash().to_hex()
    var expired = String("request ") + id + "; round 0; no operator approved it within " + String(TTL) + "s"
    _check(lines[0], "coordinator", "request_expired", Optional[String](), expired)
    _check(lines[1], "coordinator", "enroll_requested", Optional[String](), String("request ") + id + "; round 0; pending")
    _check(lines[2], "coordinator", "request_expired", Optional[String](), expired)


# Proves: the unenrolled list is ordered as the pending one (first seen, then request id), pages without repeating or skipping
# an expired request, holds only expired requests, each as unenrolled, and the request still waiting is listed pending alone.
# Catches: the unenrolled list out of the order of the pending one, a page that repeats or skips an expired request, and a
# pending request listed with the expired ones or an expired one with the pending.
def test_the_unenrolled_list_pages_in_order_and_holds_only_expired_requests() raises:
    var rig = Rig[MemoryRecords].memory()
    var ats = List[UInt64]()
    var ids = List[String]()
    var offsets = List[UInt64]()
    offsets.append(1)
    offsets.append(0)
    offsets.append(1)
    for n in range(len(offsets)):
        var key = HostKey.new()
        rig.clock.set(NOW + offsets[n])
        _ = _post(rig, key, String("machine-") + String(n))
        ats.append(NOW + offsets[n])
        ids.append(key.key_hash().to_hex())
    # Expected order: first seen, then request id.
    for i in range(1, len(ids)):
        var j = i
        while j > 0 and (ats[j] < ats[j - 1] or (ats[j] == ats[j - 1] and ids[j] < ids[j - 1])):
            var at = ats[j]
            ats[j] = ats[j - 1]
            ats[j - 1] = at
            var id = ids[j]
            ids[j] = ids[j - 1]
            ids[j - 1] = id
            j -= 1
    rig.clock.set(NOW + TTL + 2)
    var waiting = HostKey.new()
    _ = _post(rig, waiting, "machine-9")
    assert_equal(expire_requests(rig.enrollment), 3)

    var seen_ids = List[String]()
    var seen_ats = List[UInt64]()
    var token = String()
    while True:
        var page = _page(rig, 2, token, True)
        assert_true(len(page.requests) <= 2)
        for i in range(len(page.requests)):
            seen_ids.append(page.requests[i].request_id)
            seen_ats.append(page.requests[i].first_seen_unix)
            assert_equal(
                page.requests[i].state.value, EnrollmentRequestState.ENROLLMENT_REQUEST_STATE_UNENROLLED
            )
        token = page.next_page_token
        if token == "":
            break
    _same(seen_ids, ids, "the expired requests in order")
    for i in range(len(ats)):
        assert_equal(seen_ats[i], ats[i])
    _same(_ids_of(_listed(rig, False)), _strings(waiting.key_hash().to_hex()), "only the waiting request is pending")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
