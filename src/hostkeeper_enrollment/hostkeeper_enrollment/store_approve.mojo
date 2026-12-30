# =============================================================================
# store_approve.mojo -- the operator's approval of a pending request.
# =============================================================================
#
# The port of `approve`, `approve_recorded`, `approve_held` and `mac_rejoined` of
# crates/hostkeeper-enrollment/src/enroll/store.rs, and of `Decision`, `ApprovalRecord` and `Approval` of enroll/mod.rs.
#
# An approval checks, in this order and each read noted for the write: the request exists, the key the operator saw is the
# request's (compared in constant time), the request is waiting for an operator, a recorded approval of a duplicate claim names
# `replace`, the Mac nonce of a recorded approval is good, a renewal names the host it renews, the host id is not denied and is
# not held by another key (unless `replace`, which a renewal never has, or a Mac rejoining), and a host group named is the one the
# host keeps. It then writes the host row, the request marked approved, the deny row it clears and the nonce it consumes, in
# one commit that lands only when every record read is as read.
#
# Differences from the Rust code:
# - `approve` takes `now` (the callers of the Mojo store have it at hand) and does not read it: an approval without a record
#   is written with no approver and time 0, as in Rust.
# - `ApprovedHost` is Rust's `Approval` (request id, host id, role, host group, services, renewal, cleared deny, replace).
# - A refusal is kept by the decision and raised once it ends; it is never retried, as in Rust. The Mac nonce's refusal is
#   `ApproveError.of_nonce`.
# - The caches the store keeps of the host are forgotten before the commit with `EnrollmentStore.forget`.
# =============================================================================

from hostkeeper_enrollment.names import HostId, KeyHash, Role, ServiceName
from hostkeeper_enrollment.record_key import MacNonceHash, Record, RecordKey, Seen
from hostkeeper_enrollment.records import Records, SCHEMA
from hostkeeper_enrollment.rows import (
    DENY_CLEARED,
    HostRow,
    RequestRow,
    STATE_APPROVED,
    STATE_DUPLICATE_CLAIM,
    is_waiting_state,
    state_debug,
)
from hostkeeper_enrollment.store_core import Decide, EnrollmentStore, decided, deny_record
from hostkeeper_enrollment.store_errors import ApproveError, StoreError
from hostkeeper_enrollment.store_nonce import mac_nonce_verdict
from hostkeeper_enrollment_store.store import Approval, Host, MacNonce, Running


@fieldwise_init
struct Decision(Copyable, Movable):
    """What the operator decides for a pending request."""

    var host_id: HostId
    var role: Role
    var services: List[ServiceName]
    var replace: Bool
    """Take the host id over from the key that holds it (not for a renewal)."""
    var host_group: Optional[String]
    """The host group the host goes in; none leaves a host that keeps its group in it, and any other in none."""


@fieldwise_init
struct ApprovalRecord(Copyable, Movable):
    """Who approved, when and why, and the Mac nonce the approval consumes."""

    var approver: String
    var approved_unix: UInt64
    var reason: String
    var mac_nonce: Optional[MacNonceHash]
    """The Mac nonce the approval consumes, checked at `approved_unix`."""
    var mac_enrolled_since_unix: Optional[UInt64]
    """When the Mac's current enrollment began: with a nonce, an approval takes over a host id another key of the same Mac
    holds when that key was approved before it."""


@fieldwise_init
struct ApprovedHost(Copyable, Movable):
    """What an approval did."""

    var request_id: KeyHash
    var host_id: HostId
    var role: Role
    var host_group: String
    """The host group the host is in; empty for none."""
    var services: List[ServiceName]
    var renewal: Bool
    """The request renews the host."""
    var cleared_deny: Bool
    """The approval cleared the deny row of the host id."""
    var replace: Bool
    """The approval is recorded as replacing: it asked to, or a Mac rejoined."""


def _mac_rejoined[
    R: Records
](
    store: EnrollmentStore[R], holder: HostRow, serial: String, since: UInt64, mut seen: List[Seen]
) raises StoreError -> Bool:
    """Whether the host id `holder` holds may go to a new key of the Mac of `serial`, whose current enrollment began at
    `since`: the holder's own request claimed `serial` (not empty), and its approval was recorded (with a time) before `since`.
    A holder whose request is missing may not."""
    var own = store.saw_request(holder.key, seen)
    if not own:
        return False
    var approved_unix = UInt64(0)
    if own.value().pb.approved:
        approved_unix = own.value().pb.approved.value().approved_unix
    return (
        serial.byte_length() != 0
        and own.value().mac_serial() == serial
        and approved_unix >= 1
        and approved_unix < since
    )


struct _Approve(Copyable, Decide, Movable):
    var request_id: KeyHash
    var key: KeyHash
    var decision: Decision
    var record: Optional[ApprovalRecord]
    var refusal: Optional[ApproveError]
    var approved: Optional[ApprovedHost]

    def __init__(
        out self, request_id: KeyHash, key: KeyHash, decision: Decision, record: Optional[ApprovalRecord]
    ):
        self.request_id = request_id.copy()
        self.key = key.copy()
        self.decision = decision.copy()
        self.record = record.copy()
        self.refusal = Optional[ApproveError]()
        self.approved = Optional[ApprovedHost]()

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        self.refusal = Optional[ApproveError]()
        self.approved = Optional[ApprovedHost]()
        var seen = List[Seen]()
        var found = store.saw_request(self.request_id, seen)
        if not found:
            self.refusal = Optional[ApproveError](ApproveError.unknown_request())
            return
        var row = found.take()
        if not self.key.equals_in_constant_time(self.request_id):
            self.refusal = Optional[ApproveError](ApproveError.key_mismatch())
            return
        if not is_waiting_state(row.state):
            self.refusal = Optional[ApproveError](ApproveError.not_pending(state_debug(row.state)))
            return
        if self.record and row.state == STATE_DUPLICATE_CLAIM and not self.decision.replace:
            self.refusal = Optional[ApproveError](ApproveError.duplicate_claim())
            return
        var nonce_hash = Optional[MacNonceHash]()
        var nonce = Optional[MacNonce]()
        if self.record and self.record.value().mac_nonce:
            var hash = self.record.value().mac_nonce.value().copy()
            var verdict = mac_nonce_verdict(
                store, hash, self.request_id, row.mac_serial(), self.record.value().approved_unix, seen
            )
            if verdict.refusal:
                self.refusal = Optional[ApproveError](ApproveError.of_nonce(verdict.refusal.value()))
                return
            nonce_hash = Optional[MacNonceHash](hash^)
            nonce = verdict.nonce.copy()
        var renewal = row.renewal_of()
        var host = self.decision.host_id
        if renewal and renewal.value() != host:
            self.refusal = Optional[ApproveError](ApproveError.renewal_of_other_host())
            return
        var replace = self.decision.replace and not Bool(renewal)
        var denied = store.saw_denied(host, seen)
        var current = store.saw_host(host, seen)
        if denied and not replace:
            self.refusal = Optional[ApproveError](ApproveError.denied())
            return
        var holder = Bool(current) and not (current.value().key == self.request_id)
        var rejoined = False
        if holder and Bool(nonce) and self.record and self.record.value().mac_enrolled_since_unix:
            rejoined = _mac_rejoined(
                store,
                current.value(),
                row.mac_serial(),
                self.record.value().mac_enrolled_since_unix.value(),
                seen,
            )
        if holder and not replace and not rejoined:
            self.refusal = Optional[ApproveError](ApproveError.host_id_taken())
            return
        # The host a renewal renews, or a replace (or a Mac rejoining) takes the id of, keeps its group: a denied host's ended
        # with its retirement.
        var kept = Optional[String]()
        if Bool(current) and (Bool(renewal) or replace or rejoined) and not denied:
            if current.value().pb.host_group.byte_length() != 0:
                kept = Optional[String](current.value().pb.host_group.copy())
        if kept and self.decision.host_group and kept.value() != self.decision.host_group.value():
            self.refusal = Optional[ApproveError](
                ApproveError.host_group_differs(kept.value(), self.decision.host_group.value())
            )
            return
        var replaced = self.decision.replace or rejoined
        var writes = List[Record]()
        if denied:
            writes.append(deny_record(host, DENY_CLEARED, self.request_id.as_bytes()))
        var services = List[String]()
        for i in range(len(self.decision.services)):
            services.append(self.decision.services[i].as_str())
        # What a renewal keeps of the host it renews; a new key starts the host anew.
        var renewed = Optional[Host]()
        if Bool(current) and Bool(renewal):
            renewed = Optional[Host](current.value().pb.copy())
        # A group named is the host's; none named leaves a host that keeps its group (a renewal or a replace of a host in one) in
        # it, and any other host in none.
        var host_group = String()
        if self.decision.host_group:
            host_group = self.decision.host_group.value().copy()
        elif kept:
            host_group = kept.value().copy()
        elif renewed:
            host_group = renewed.value().host_group.copy()
        var duplicate = False
        var moving_from = Optional[String]()
        var facts_generation = Optional[UInt64]()
        if renewed:
            # Only a new key clears a duplicate mark; a renewal keeps the host's, its move under way and its facts' generation.
            duplicate = renewed.value().duplicate
            moving_from = renewed.value().moving_from.copy()
            facts_generation = renewed.value().facts_generation.copy()
        writes.append(
            Record.of_host(
                host,
                Host(
                    SCHEMA,
                    host.as_str(),
                    self.request_id.as_bytes(),
                    row.machine_id(),
                    self.decision.role.as_str(),
                    services.copy(),
                    duplicate,
                    # Every approval, a renewal's too, waits for its own first heartbeat, for its own first heartbeat that
                    # reports a managed service serving, and for what its daemon says it runs.
                    Optional[UInt64](),
                    Optional[UInt64](),
                    Optional[Running](),
                    host_group.copy(),
                    moving_from^,
                    facts_generation^,
                ),
            )
        )
        row.set_state(STATE_APPROVED)
        var approver = String()
        var approved_unix = UInt64(0)
        var reason = String()
        if self.record:
            approver = self.record.value().approver.copy()
            approved_unix = self.record.value().approved_unix
            reason = self.record.value().reason.copy()
        var nonce_bytes = List[UInt8]()
        if nonce_hash:
            nonce_bytes = nonce_hash.value().as_bytes()
        row.pb.approved = Optional[Approval](
            Approval(
                host.as_str(),
                self.decision.role.as_str(),
                services^,
                replaced,
                approver^,
                approved_unix,
                reason^,
                nonce_bytes^,
                host_group.copy(),
            )
        )
        writes.append(Record.of_request(row.pb))
        if nonce:
            # The approval above commits the consumption; the nonce's own record says so too.
            var consumed = nonce.take()
            consumed.consumed_by = self.request_id.as_bytes()
            writes.append(Record.of_mac_nonce(nonce_hash.value(), consumed^))
        # Forgotten before the commit: a host written again with no first heartbeat must not be answered from memory, whether
        # or not the rest of the commit lands.
        store.forget(host)
        store.commit(seen, writes)
        self.approved = Optional[ApprovedHost](
            ApprovedHost(
                self.request_id.copy(),
                host,
                self.decision.role,
                host_group^,
                self.decision.services.copy(),
                Bool(renewal),
                denied,
                replaced,
            )
        )


def _approved[
    R: Records
](
    mut store: EnrollmentStore[R],
    request_id: KeyHash,
    key: KeyHash,
    decision: Decision,
    record: Optional[ApprovalRecord],
) raises ApproveError -> ApprovedHost:
    var body = _Approve(request_id, key, decision, record)
    var failure = decided(store, body)
    if failure:
        raise ApproveError.of_store(failure.take())
    if body.refusal:
        raise body.refusal.take()
    return body.approved.take()


def approve[
    R: Records
](
    mut store: EnrollmentStore[R], id: KeyHash, key: KeyHash, decision: Decision, now: UInt64
) raises ApproveError -> ApprovedHost:
    """Approves the pending request `id` as `decision` says. `key` is the SHA-256 of the key the operator saw; it must be the
    request's. Writes the approval without an approver (time 0). Does not issue. `now` is not read."""
    return _approved(store, id, key, decision, Optional[ApprovalRecord]())


def approve_recorded[
    R: Records
](
    mut store: EnrollmentStore[R], id: KeyHash, key: KeyHash, decision: Decision, record: ApprovalRecord
) raises ApproveError -> ApprovedHost:
    """`approve` with `record` written into the approval: who approved, when and why. In the same decision it also refuses a
    request flagged `duplicate_claim` unless `decision.replace`, and checks the Mac nonce of `record`, if any, at
    `record.approved_unix`. The commit that marks the request approved consumes the nonce. With a nonce and
    `record.mac_enrolled_since_unix` an approval takes over a host id another key holds, as `replace` would, when the Mac
    enrolled anew since that key was approved; it never takes a denied host id and never lifts a duplicate claim."""
    return _approved(store, id, key, decision, Optional[ApprovalRecord](record.copy()))
