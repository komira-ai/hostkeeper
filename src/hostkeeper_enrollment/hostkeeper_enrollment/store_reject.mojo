# =============================================================================
# store_reject.mojo -- rejecting a pending request, expiring waiting ones, and denying or retiring a host.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/src/enroll/reject.rs (`reject`, `Rejection`), of `expire` of enroll/store.rs and of
# `deny`, `retire`, `commit_denied` and `request_denied` of enroll/hosts.rs.
#
# A rejection marks the request denied and keeps its record: a repost of the key is the same request, still denied, a poll of it
# is answered denied, an approval of it is `not_pending`. A sweep marks every request that waited longer than the TTL expired in
# one commit that lands only on each request as read. A deny writes a retiring deny row and marks the host's request denied;
# a retire makes the row final.
#
# Differences from the Rust code:
# - `reject` takes `now` (the callers have it at hand) and does not read it.
# - `retire` answers whether the host was not retired already (Rust answers nothing); it writes the final row either way, as in
#   Rust.
# - A refusal of `reject` is kept by the decision and raised once it ends; it is never retried, as in Rust.
# =============================================================================

from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.record_key import Record, RecordKey, Seen
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.rows import (
    DENY_RETIRED,
    DENY_RETIRING,
    RequestView,
    STATE_DENIED,
    STATE_DUPLICATE_CLAIM,
    STATE_EXPIRED,
    STATE_PENDING,
    is_waiting_state,
    state_debug,
    view_of_request,
)
from hostkeeper_enrollment.store_core import Decide, EnrollmentStore, corrupt, decided, deny_record
from hostkeeper_enrollment.store_errors import REASON_HOST_REQUEST_MISSING, RejectError, StoreError


@fieldwise_init
struct Rejection(Copyable, Movable):
    """A request `reject` answered as rejected."""

    var request: RequestView
    """The request, as it stands after the call: denied."""
    var first: Bool
    """This call rejected it; False when it was rejected already and nothing was written."""


struct _Reject(Copyable, Decide, Movable):
    var id: KeyHash
    var now: UInt64
    var refusal: Optional[RejectError]
    var rejection: Optional[Rejection]

    def __init__(out self, id: KeyHash, now: UInt64):
        self.id = id.copy()
        self.now = now
        self.refusal = Optional[RejectError]()
        self.rejection = Optional[Rejection]()

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        self.refusal = Optional[RejectError]()
        self.rejection = Optional[Rejection]()
        var seen = List[Seen]()
        var found = store.saw_request(self.id, seen)
        if not found:
            self.refusal = Optional[RejectError](RejectError.unknown_request())
            return
        var row = found.take()
        var first = False
        if is_waiting_state(row.state) or row.state == STATE_EXPIRED:
            first = True
        elif row.state == STATE_DENIED and not row.pb.approved:
            first = False
        else:
            self.refusal = Optional[RejectError](RejectError.not_pending(state_debug(row.state)))
            return
        if first:
            row.set_state(STATE_DENIED)
            var writes = List[Record]()
            writes.append(Record.of_request(row.pb))
            store.commit(seen, writes)
        self.rejection = Optional[Rejection](Rejection(view_of_request(row.pb, self.now), first))


def reject[
    R: Records
](mut store: EnrollmentStore[R], id: KeyHash, now: UInt64) raises RejectError -> Rejection:
    """Rejects the request `id`, in a write that lands only on the request as read: a pending one (a duplicate claim included),
    or one that expired undecided, is marked denied; one denied without having been approved (rejected before) is answered as it
    is, with nothing written, so a repeat is told apart from the first call. Raises `UNKNOWN_REQUEST`, `NOT_PENDING` (approved,
    issued, or denied after an approval), `STORE`."""
    var body = _Reject(id, now)
    var failure = decided(store, body)
    if failure:
        raise RejectError.of_store(failure.take())
    if body.refusal:
        raise body.refusal.take()
    return body.rejection.take()


struct _Expire(Copyable, Decide, Movable):
    var now: UInt64
    var ttl: UInt64
    var expired: List[RequestView]

    def __init__(out self, now: UInt64, ttl: UInt64):
        self.now = now
        self.ttl = ttl
        self.expired = List[RequestView]()

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        self.expired = List[RequestView]()
        var records = List[Record]()
        var seen = List[Seen]()
        var rows = store.all_requests()
        for i in range(len(rows)):
            var waited = UInt64(0)
            if self.now > rows[i].pb.posted_unix:
                waited = self.now - rows[i].pb.posted_unix
            if is_waiting_state(rows[i].state) and waited > self.ttl:
                seen.append(Seen.of(RecordKey.request(rows[i].id), Record.of_request(rows[i].pb.copy())))
                rows[i].expire(self.now, self.ttl)
                self.expired.append(view_of_request(rows[i].pb, self.now))
                records.append(Record.of_request(rows[i].pb.copy()))
        store.commit(seen, records)


def expire[
    R: Records
](mut store: EnrollmentStore[R], now: UInt64, ttl_secs: UInt64) raises StoreError -> List[RequestView]:
    """Expires every request that has waited for an operator (pending or a duplicate claim) more than `ttl_secs` at `now`
    (unix seconds): one posted at `now - ttl_secs` or later still waits. Each is marked expired at `now`, in a write that lands
    only on each request it expires as read, so an approval and the sweep never both take one request, and a request is expired
    once, by one sweep: a later or racing sweep finds it no longer waiting. Returns the requests it expired, in the order of
    their ids, as the store now holds them."""
    var body = _Expire(now, ttl_secs)
    var failure = decided(store, body)
    if failure:
        raise failure.take()
    return body.expired.copy()


def _request_denied[
    R: Records
](store: EnrollmentStore[R], host: HostId, mut seen: List[Seen]) raises StoreError -> Optional[Record]:
    """The request of `host`'s key marked denied; none for a host id never approved. The host's record and request are noted in
    `seen` as read."""
    var row = store.saw_host(host, seen)
    if not row:
        return Optional[Record]()
    var request = store.saw_request(row.value().key, seen)
    if not request:
        raise corrupt(store.host_path(host), String(REASON_HOST_REQUEST_MISSING))
    var found = request.take()
    found.set_state(STATE_DENIED)
    return Optional[Record](Record.of_request(found.pb))


def _commit_denied[
    R: Records
](
    store: EnrollmentStore[R], host: HostId, var rows: List[Record], mut seen: List[Seen]
) raises StoreError:
    """Commits `rows` (the deny row, if any) with `host`'s request marked denied, when the records of `seen` and the host's
    record and request are as read. When the request cannot be read, the deny row is committed alone and the error raised:
    the host is refused whatever else fails."""
    var request = Optional[Record]()
    var failure = Optional[StoreError]()
    try:
        request = _request_denied(store, host, seen)
    except e:
        failure = Optional[StoreError](e^)
    if failure:
        store.commit(seen, rows)
        raise failure.take()
    if request:
        rows.append(request.take())
    store.commit(seen, rows)


struct _Deny(Copyable, Decide, Movable):
    var host: HostId
    var new: Bool

    def __init__(out self, host: HostId):
        self.host = host
        self.new = False

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        var seen = List[Seen]()
        self.new = not store.saw_denied(self.host, seen)
        var rows = List[Record]()
        if self.new:
            rows.append(deny_record(self.host, DENY_RETIRING, List[UInt8]()))
        _commit_denied(store, self.host, rows^, seen)


def deny[R: Records](mut store: EnrollmentStore[R], host: HostId) raises StoreError -> Bool:
    """Denies `host`: a retiring deny row (a row already retiring or retired is kept), and the host's request marked denied, so
    a repost or poll of its key is refused. Returns whether the row is new: False when the host was denied already, decided by a
    write that lands only on the deny row as read, so of two calls at once exactly one sees True."""
    var body = _Deny(host)
    var failure = decided(store, body)
    if failure:
        raise failure.take()
    return body.new


struct _Retire(Copyable, Decide, Movable):
    var host: HostId
    var fresh: Bool

    def __init__(out self, host: HostId):
        self.host = host
        self.fresh = False

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        var seen = List[Seen]()
        var held = store.saw_deny(self.host, seen)
        self.fresh = not (Bool(held) and held.value() == DENY_RETIRED)
        var rows = List[Record]()
        rows.append(deny_record(self.host, DENY_RETIRED, List[UInt8]()))
        _commit_denied(store, self.host, rows^, seen)


def retire[R: Records](mut store: EnrollmentStore[R], host: HostId) raises StoreError -> Bool:
    """Records that `host` retired: its deny row becomes final (written denied when it was not yet), so `is_retiring` is false
    and `is_denied` stays true. Returns whether the row was not final already."""
    var body = _Retire(host)
    var failure = decided(store, body)
    if failure:
        raise failure.take()
    return body.fresh
