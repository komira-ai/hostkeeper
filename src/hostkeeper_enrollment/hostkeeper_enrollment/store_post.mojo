# =============================================================================
# store_post.mojo -- posting an enrollment request, and the serial numbers the store hands out.
# =============================================================================
#
# The port of `post`, `post_once`, `renewal_host`, `mac_bound`, `repost`, `machine_id_taken` and `alert` of
# crates/hostkeeper-enrollment/src/enroll/store.rs, and of `allocate_serial` and `renewal_serial` of the same file.
#
# The id of a request is the SHA-256 of the CSR's key, computed here. The same key posted again is the same request. A new
# request whose machine id is another request's, or that claims a MAC bound to an enrolled host, is a duplicate claim; a
# `renewal_of` must name an approved host that is not denied and holds this key. A request that would wait while
# `max_pending` requests wait is refused and nothing is written. The write lands only when the key's request, and the host and
# deny row a renewal names, are as read.
#
# Differences from the Rust code:
# - `post` answers `Posted` (the request as the store holds it, as a `RequestView`, and whether it was a repost) where Rust
#   answers a `PostOutcome` of its fields; the view is built from the record written.
# - A refusal (`RENEWAL_NOT_ALLOWED`, `PENDING_FULL`) is kept by the decision and raised once the decision ends; it is never
#   retried, as in Rust.
# - The duplicate-claim alert is a komira `log` warn event with the Rust fields.
# - `allocate_serial` and `renewal_serial` answer `StoreError`.
# =============================================================================

from hostkeeper_enrollment.names import HostId, KeyHash, MacAddress
from hostkeeper_enrollment.profile import P256Key, check_request
from hostkeeper_enrollment.record_key import Record, RecordKey, Seen
from hostkeeper_enrollment.records import Records, SCHEMA
from hostkeeper_enrollment.rows import (
    RequestRow,
    RequestView,
    STATE_APPROVED,
    STATE_DUPLICATE_CLAIM,
    STATE_EXPIRED,
    STATE_ISSUED,
    STATE_PENDING,
    all_macs,
    is_waiting_state,
    view_of_request,
)
from hostkeeper_enrollment.store_core import Decide, EnrollmentStore, NewRequest, decided
from hostkeeper_enrollment.store_errors import PostError, StoreError
from hostkeeper_enrollment_store.store import Approval, Claims, Request, RequestState
from log import ArgStr, Field, warn


@fieldwise_init
struct Posted(Copyable, Movable):
    """What posting a request answers."""

    var view: RequestView
    """The request as the store holds it after the post."""
    var reposted: Bool
    """The key had a request already (the same request, not a new one)."""


def alert(id: KeyHash, machine_id: String, reason: String):
    """The warn event of a duplicate claim. The machine id is not a secret; no key or claim but the machine id is logged."""
    warn["duplicate enrollment claim", "hostkeeper_enrollment.store_post"](
        Field("request_id", ArgStr(id.to_hex())),
        Field("machine_id", ArgStr(machine_id)),
        Field("reason", ArgStr(reason)),
    )


def machine_id_taken(all: List[RequestRow], machine_id: String) -> Optional[String]:
    """Why a new request with `machine_id` is a duplicate claim, if another of `all` that has not expired has it (a key whose
    request expired, posted again, is not another)."""
    if machine_id.byte_length() == 0:
        return Optional[String]()
    for i in range(len(all)):
        if all[i].state != STATE_EXPIRED and all[i].machine_id() == machine_id:
            return Optional[String](String("another request has this machine id"))
    return Optional[String]()


def mac_bound[R: Records](store: EnrollmentStore[R], request: NewRequest) raises StoreError -> Optional[String]:
    """Why a new request is a duplicate claim for the MACs it claims: one of them is bound to an enrolled host. Only
    universally administered unicast MACs count."""
    var claimed = List[MacAddress]()
    var macs = all_macs(request.claims)
    for i in range(len(macs)):
        if macs[i].is_universal_unicast():
            claimed.append(macs[i].copy())
    if len(claimed) == 0:
        return Optional[String]()
    var bound = store.bound_macs()
    for i in range(len(claimed)):
        for j in range(len(bound)):
            if bound[j] == claimed[i]:
                return Optional[String](String("a MAC is bound to an enrolled host"))
    return Optional[String]()


struct _Post(Copyable, Decide, Movable):
    var request: NewRequest
    var key: P256Key
    var now: UInt64
    var refusal: Optional[PostError]
    var posted: Optional[Posted]

    def __init__(out self, request: NewRequest, key: P256Key, now: UInt64):
        self.request = request.copy()
        self.key = key.copy()
        self.now = now
        self.refusal = Optional[PostError]()
        self.posted = Optional[Posted]()

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        self.refusal = Optional[PostError]()
        self.posted = Optional[Posted]()
        var id = self.key.key_hash()
        var seen = List[Seen]()
        var host = Optional[HostId]()
        var host_machine = String()
        if self.request.renewal_of:
            var named = self.request.renewal_of.value()
            var denied = store.saw_denied(named, seen)
            var row = store.saw_host(named, seen)
            if not row or not (row.value().key == id) or denied:
                self.refusal = Optional[PostError](PostError.renewal_not_allowed())
                return
            host = Optional[HostId](named)
            host_machine = row.value().pb.machine_id.copy()
        var existing = store.saw_request(id, seen)
        var next_round = Bool(host) and Bool(existing) and existing.value().state == STATE_ISSUED
        var round: UInt32 = 0
        if existing:
            var row = existing.take()
            if row.state == STATE_EXPIRED:
                round = row.pb.round
            elif not next_round:
                self.repost(store, row^, seen)
                return
            else:
                round = row.pb.round + 1
        var all = store.all_requests()
        var waiting = 0
        for i in range(len(all)):
            if is_waiting_state(all[i].state):
                waiting += 1
        if waiting >= store.max_pending:
            self.refusal = Optional[PostError](PostError.pending_full())
            return
        var reason = Optional[String]()
        if host:
            if host_machine != self.request.claims.machine_id:
                reason = Optional[String](String("the renewal's machine id is not the host's"))
        else:
            reason = machine_id_taken(all, self.request.claims.machine_id)
            if not reason:
                reason = mac_bound(store, self.request)
        var state = STATE_DUPLICATE_CLAIM if Bool(reason) else STATE_PENDING
        var renewal_of = String()
        if self.request.renewal_of:
            renewal_of = self.request.renewal_of.value().as_str()
        var pb = Request(
            SCHEMA,
            id.as_bytes(),
            self.request.csr_der.copy(),
            Optional[Claims](self.request.claims.copy()),
            self.request.image.copy(),
            self.now,
            renewal_of^,
            RequestState(state),
            Optional[Approval](),
            self.key.spki_der(),
            round,
            UInt64(0),
            self.request.mac_nonce_presented,
            UInt64(0),
            UInt64(0),
        )
        var writes = List[Record]()
        writes.append(Record.of_request(pb))
        store.commit(seen, writes)
        if reason:
            alert(id, self.request.claims.machine_id, reason.value())
        self.posted = Optional[Posted](Posted(view_of_request(pb, self.now), False))

    def repost[
        R: Records
    ](mut self, store: EnrollmentStore[R], var row: RequestRow, seen: List[Seen]) raises StoreError:
        """The same key posted again: the same request, flagged when its machine id changed, and marked as having presented a
        Mac nonce when it waits and does now; written when the records of `seen` are as read."""
        var changed = row.machine_id() != self.request.claims.machine_id
        var flag = changed and row.state == STATE_PENDING
        var presented = (
            self.request.mac_nonce_presented
            and not row.pb.mac_nonce_presented
            and is_waiting_state(row.state)
        )
        if flag:
            row.set_state(STATE_DUPLICATE_CLAIM)
        if presented:
            row.pb.mac_nonce_presented = True
        if flag or presented:
            var writes = List[Record]()
            writes.append(Record.of_request(row.pb))
            store.commit(seen, writes)
        if changed:
            alert(row.id, self.request.claims.machine_id, String("the same key came back with another machine id"))
        self.posted = Optional[Posted](Posted(view_of_request(row.pb, self.now), True))


def post[
    R: Records
](mut store: EnrollmentStore[R], request: NewRequest, now: UInt64) raises PostError -> Posted:
    """Records `request`, posted at `now` (unix seconds). Raises `PostError` for a CSR outside the profile
    (`PROFILE`), `RENEWAL_NOT_ALLOWED`, `PENDING_FULL` and `STORE`."""
    var key: P256Key
    try:
        key = check_request(Span(request.csr_der)).key()
    except e:
        raise PostError.of_profile(e)
    var body = _Post(request, key, now)
    var failure = decided(store, body)
    if failure:
        raise PostError.of_store(failure.take())
    if body.refusal:
        raise body.refusal.take()
    return body.posted.take()


struct _RenewalSerial(Copyable, Decide, Movable):
    var host: HostId
    var key_hash: KeyHash
    var serial: Optional[UInt64]

    def __init__(out self, host: HostId, key_hash: KeyHash):
        self.host = host
        self.key_hash = key_hash.copy()
        self.serial = Optional[UInt64]()

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        self.serial = Optional[UInt64]()
        var seen = List[Seen]()
        var denied = store.saw_denied(self.host, seen)
        var row = store.saw_host(self.host, seen)
        var holds = Bool(row) and row.value().key == self.key_hash and not row.value().pb.duplicate
        if denied or not holds:
            return
        self.serial = Optional[UInt64](store.records.take_serial(seen, Optional[Request]()))


def renewal_serial[
    R: Records
](mut store: EnrollmentStore[R], host: HostId, key: KeyHash) raises StoreError -> Optional[UInt64]:
    """A serial number for a renewed certificate of `host` for the key `key`, taken in the same write that finds the host
    holding that key, not denied and not marked duplicate; none, and nothing taken, when it is not so. A deny or a new key
    another writer records before the serial is taken makes this decide again on it."""
    var body = _RenewalSerial(host, key)
    var failure = decided(store, body)
    if failure:
        raise failure.take()
    return body.serial


def allocate_serial[R: Records](mut store: EnrollmentStore[R]) raises StoreError -> UInt64:
    """A serial number no certificate of this store carries yet, for a certificate the coordinator has signed outside the
    store. The counter is durable before the number is returned."""
    _ = store.records.lock()
    return store.records.take_serial(List[Seen](), Optional[Request]())
