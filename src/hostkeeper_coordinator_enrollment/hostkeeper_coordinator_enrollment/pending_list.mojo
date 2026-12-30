# =============================================================================
# pending_list.mojo -- `Enrollment.List` as a plain function over the store.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/list.rs, and of the part of the operator service's
# `enrollment_list` (operator_enrollment.rs) that fills in each request's match and contest: the requests waiting for an
# operator, oldest first, a page at a time; or, asked with `unenrolled`, the requests that expired, in the same order, each
# with why its host is unenrolled.
#
# The order is stable: the time the coordinator first received a request, then its id. A page token names the last request
# of the page before (`<first seen>-<request id>`), so a page goes on after it whatever was approved or posted in between,
# and no request is listed twice or skipped. An answer carries what the host claimed, never its CSR and never a nonce.
# `contested_requests` reads every pending request, not a page of them, and gives the contested ones by the host inventory
# (`contests`), for the list to mark and for `approve` to refuse.
#
# Differences from the Rust:
# - The list is one function that does what the Rust does in two layers: `Enrollment::list` (the page) and the operator
#   service's `enrollment_list` (the match against the inventory, `show_match`, and the contest). The inventory (`records`),
#   the time (`now`) and, for a coordinator that holds host groups, `by_group` are arguments.
# - The Rust sort is by the pair (first seen, request id); here the id is compared as its 64 hex digits, which orders as the
#   32 bytes do.
# - The TTL an expired request shows is the one the store keeps with it (`_ttl_of`).
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.rows import RequestView
from hostkeeper_enrollment.validity import UnixClock
from hostkeeper_enrollment_store.store import Claims
from hostkeeper_proto.agent import Claims as AgentClaims
from hostkeeper_proto.enrollment import (
    EnrollmentRefusal,
    EnrollmentRequestState,
    InventoryMatch as ProtoMatch,
    ListPendingRequest,
    ListPendingResponse,
    PendingEnrollment,
    RecordState,
)

from hostkeeper_coordinator_enrollment.approve_parts import Refused
from hostkeeper_coordinator_enrollment.enrollment import Enrollment
from hostkeeper_coordinator_enrollment.expiry import REASON_EXPIRED
from hostkeeper_coordinator_enrollment.inventory_match import Contested, contests_in, show_match
from hostkeeper_coordinator_enrollment.ops import EnrollmentOps
from hostkeeper_coordinator_enrollment.random import RandomSource

comptime _MODULE = "hostkeeper_coordinator_enrollment.list"

comptime _U64_MAX: UInt64 = 18446744073709551615

comptime MAX_PENDING_PAGE = 256
"""The most requests one page lists: a `limit` of 0, or above it, is this."""


struct _Place(Copyable, Movable):
    """Where a request stands in the order of the list: the time it was first seen, then its id as 64 hex digits."""

    var first_seen: UInt64
    var id: String

    def __init__(out self, first_seen: UInt64, var id: String):
        self.first_seen = first_seen
        self.id = id^

    def before(self, other: Self) -> Bool:
        if self.first_seen != other.first_seen:
            return self.first_seen < other.first_seen
        return self.id < other.id


def _place_of(view: RequestView) -> _Place:
    return _Place(view.posted_unix, view.request_id.to_hex())


def _token_of(place: _Place) -> String:
    """The page token after `place`."""
    return String(place.first_seen) + "-" + place.id


def _place_in(token: String) -> Optional[_Place]:
    """The place a page token names; none for text this coordinator did not give."""
    var bytes = token.as_bytes()
    var dash = -1
    for i in range(len(bytes)):
        if bytes[i] == 45:
            dash = i
            break
    if dash <= 0:
        return Optional[_Place]()
    var first_seen = UInt64(0)
    for i in range(dash):
        var digit = Int(bytes[i]) - 48
        if digit < 0 or digit > 9:
            return Optional[_Place]()
        if first_seen > (_U64_MAX - UInt64(digit)) // 10:
            return Optional[_Place]()
        first_seen = first_seen * 10 + UInt64(digit)
    var id = KeyHash.from_hex(String(token[byte = dash + 1 :]))
    if not id:
        return Optional[_Place]()
    return Optional[_Place](_Place(first_seen, id.value().to_hex()))


def _claims_proto(claims: Claims) -> AgentClaims:
    """What the host claimed, as the agent's protocol spells it."""
    return AgentClaims(
        claims.machine_id.copy(),
        claims.dmi_serial.copy(),
        claims.dmi_product_uuid.copy(),
        claims.addresses.copy(),
        claims.mac_serial.copy(),
        claims.mac_platform_uuid.copy(),
        claims.bmc_mac.copy(),
    )


def _ttl_of(view: RequestView) -> UInt64:
    """The request TTL `view` expired under."""
    return view.expired_after_secs


def pending_enrollment_of(view: RequestView) -> PendingEnrollment:
    """`view` as the list shows it: its key hash is its id, the one an approval names. An expired request is unenrolled, with
    its reason, when and under which TTL. Its match against the inventory is not filled in (`show_match`)."""
    var state = EnrollmentRequestState(EnrollmentRequestState.ENROLLMENT_REQUEST_STATE_PENDING)
    var reason = String()
    var unenrolled_unix = UInt64(0)
    var ttl_secs = UInt64(0)
    if view.state == "expired":
        state = EnrollmentRequestState(EnrollmentRequestState.ENROLLMENT_REQUEST_STATE_UNENROLLED)
        reason = String(REASON_EXPIRED)
        unenrolled_unix = view.expired_unix
        ttl_secs = _ttl_of(view)
    var renewal_of = String()
    if view.renewal_of:
        renewal_of = view.renewal_of.value().as_str()
    return PendingEnrollment(
        view.request_id.to_hex(),
        view.request_id.to_hex(),
        Optional[AgentClaims](_claims_proto(view.claims)),
        view.image.copy(),
        view.posted_unix,
        renewal_of^,
        view.state == "duplicate_claim",
        view.mac_nonce_presented,
        ProtoMatch(ProtoMatch.INVENTORY_MATCH_UNSPECIFIED),
        String(),
        String(),
        List[String](),
        state,
        reason^,
        unenrolled_unix,
        ttl_secs,
        List[String](),
        String(),
        String(),
        RecordState(RecordState.RECORD_STATE_UNSPECIFIED),
        UInt64(0),
        String(),
    )


def _unreadable(why: String) -> EnrollmentRefusal:
    """What to answer, and log, when the requests cannot be read."""
    error["cannot read the enrollment requests", _MODULE](Field("why", ArgStr(why)))
    return EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_STORE_FAILED)


def _sorted_by_place(views: List[RequestView]) -> List[RequestView]:
    """`views` in the order of the list: bottom-up merge sort by place, stable."""
    var places = List[_Place]()
    for i in range(len(views)):
        places.append(_place_of(views[i]))
    var order = List[Int]()
    for i in range(len(views)):
        order.append(i)
    var width = 1
    while width < len(order):
        var merged = List[Int]()
        var start = 0
        while start < len(order):
            var middle = min(start + width, len(order))
            var end = min(start + 2 * width, len(order))
            var left = start
            var right = middle
            while left < middle and right < end:
                if places[order[right]].before(places[order[left]]):
                    merged.append(order[right])
                    right += 1
                else:
                    merged.append(order[left])
                    left += 1
            while left < middle:
                merged.append(order[left])
                left += 1
            while right < end:
                merged.append(order[right])
                right += 1
            start += 2 * width
        order = merged^
        width *= 2
    var out = List[RequestView]()
    for i in range(len(order)):
        out.append(views[order[i]].copy())
    return out^


def contested_requests[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](
    mut enrollment: Enrollment[R, C, O, G], records: List[InventoryRecord], now: UInt64
) raises EnrollmentRefusal -> List[Contested]:
    """The contested pending requests by the host inventory `records`: for each pending request that matches a record another
    pending request matches, the ids of those others. Every pending request is read, whatever page a list shows; with no
    record, none is read and none is contested. Changes nothing.

    Raises `store_failed` (a request could not be read)."""
    try:
        return contests_in(enrollment.store, records, now)
    except why:
        raise _unreadable(String(why))


def _list_pending_typed[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](
    mut enrollment: Enrollment[R, C, O, G],
    request: ListPendingRequest,
    records: List[InventoryRecord],
    now: UInt64,
    by_group: Bool = False,
) raises EnrollmentRefusal -> ListPendingResponse:
    """`Enrollment.List`: the pending requests (or with `unenrolled`, the expired ones) after the page token, oldest first, at
    most `limit` (`MAX_PENDING_PAGE` for 0 or more), each with how it matches the inventory `records` at `now` and the
    requests that contest it, and the token of the next page (empty on the last). `by_group` from a coordinator that holds
    host groups. Changes nothing.

    Raises `invalid_request` (a page token this coordinator did not give), `store_failed` (a request could not be read)."""
    var after = Optional[_Place]()
    if request.page_token != "":
        after = _place_in(request.page_token)
        if not after:
            raise EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    var limit = MAX_PENDING_PAGE
    if request.limit != 0:
        limit = min(Int(request.limit), MAX_PENDING_PAGE)
    var listed: List[RequestView]
    try:
        if request.unenrolled:
            listed = enrollment.store.expired(now)
        else:
            listed = enrollment.store.pending(now)
    except why:
        raise _unreadable(String(why))
    var sorted_views = _sorted_by_place(listed)
    var kept = List[RequestView]()
    for i in range(len(sorted_views)):
        if after:
            if not after.value().before(_place_of(sorted_views[i])):
                continue
        kept.append(sorted_views[i].copy())
    var more = len(kept) > limit
    var page = List[RequestView]()
    for i in range(min(len(kept), limit)):
        page.append(kept[i].copy())
    var next_page_token = String()
    if more:
        next_page_token = _token_of(_place_of(page[len(page) - 1]))
    # An expired request is not pending, so no contest names it.
    var contested = contested_requests(enrollment, records, now)
    var requests = List[PendingEnrollment]()
    for i in range(len(page)):
        var shown = pending_enrollment_of(page[i])
        show_match(shown, records, now, by_group)
        for c in range(len(contested)):
            if contested[c].request_id == shown.request_id:
                shown.contested_by = contested[c].others.copy()
        requests.append(shown^)
    return ListPendingResponse(requests^, next_page_token^)



def list_pending[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](
    mut enrollment: Enrollment[R, C, O, G],
    request: ListPendingRequest,
    records: List[InventoryRecord],
    now: UInt64,
    by_group: Bool = False,
) raises Refused -> ListPendingResponse:
    """`Enrollment.List`: the pending requests (or with `unenrolled`, the expired ones) after the page token, oldest first, at
    most `limit` (`MAX_PENDING_PAGE` for 0 or more), each with how it matches the inventory `records` at `now` and the
    requests that contest it, and the token of the next page (empty on the last). `by_group` from a coordinator that holds
    host groups. Changes nothing.

    Raises `invalid_request` (a page token this coordinator did not give), `store_failed` (a request could not be read)."""
    try:
        return _list_pending_typed(enrollment, request, records, now, by_group)
    except refusal:
        raise Refused(refusal)