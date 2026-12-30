# =============================================================================
# reject.mojo -- `Enrollment.Reject` as a plain function over the store, the deny row of `Hosts.Retire`, and the expiry
# sweep.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/reject.rs (design 6.1: the two ways an operator turns a host
# away) and of the methods of expiry.rs over the `Enrollment` (`expire_requests`; its sweep is in expiry.mojo).
#
# `reject` marks a pending request denied (the store's `reject`): it leaves the queue, which makes room under the pending cap,
# and its key is refused from then on (its `Poll` answers denied, and a repost of it changes nothing). The first rejection is
# audited `enroll_reject` under the name of the operator's token, about the host a renewal renews; a repeat is answered as
# rejected and audited nothing. As for an approval, the entry is written right after the store's write, and one that cannot
# be written is logged. `deny_host` writes the deny row of an enrolled host (the store's `deny`), which refuses its heartbeat
# and its `Renew` at once; the coordinator does the rest of a retirement (step H9).
#
# Differences from the Rust:
# - `reject` answers the `RejectResponse` (the entry of the first rejection, none for a repeat or an entry that could not be
#   written) and raises the proto `EnrollmentRefusal`; the Rust answers `Option<AuditEntry>`. The entry's actor is the
#   coordinator's, CI's or an operator's by the name `by`, as `entry_proto` of the operator service says, and carries `by`
#   as `by_name`.
# - `deny_host` takes the store's `HostId` and raises the proto `HostsRefusal` (`unknown_host`, `store_failed`), as the Rust
#   does; a host the store holds a record of (approved, denied or retired) is known, since the store has no read of a host's
#   role without a key.
# - `expire_requests` answers the number of the requests it expired (the ids are `expire_requests_in`'s); the TTL and the time
#   are the enrollment's.
# - `ACTION_REJECT` is `ACTION_ENROLL_REJECT` in ops.mojo; `DEFAULT_REQUEST_TTL_SECS` is expiry.mojo's, named here too.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.rows import HostHeld, RequestView
from hostkeeper_enrollment.store_errors import RejectError
from hostkeeper_enrollment.store_reject import deny, reject as store_reject
from hostkeeper_enrollment.validity import UnixClock
from hostkeeper_proto.entry import Actor, AuditEntry as ProtoEntry
from hostkeeper_proto.enrollment import EnrollmentRefusal, RejectRequest, RejectResponse
from hostkeeper_proto.operator import HostsRefusal

from hostkeeper_coordinator_enrollment.approve_parts import Refused, claims_summary, optional_reason
from hostkeeper_coordinator_enrollment.enrollment import Enrollment
from hostkeeper_coordinator_enrollment.expiry import DEFAULT_REQUEST_TTL_SECS, expire_requests_in
from hostkeeper_coordinator_enrollment.ops import (
    ACTION_ENROLL_REJECT,
    ACTOR,
    EnrollmentOps,
    audit_entry_to,
)
from hostkeeper_coordinator_enrollment.random import RandomSource

comptime _MODULE = "hostkeeper_coordinator_enrollment.reject"


def _reject_entry(by: String, request: RequestView, why: Optional[String]) -> AuditEntry:
    """The audit entry of the rejection by `by` of `request`, for `why` if the operator gave one: about the host a renewal
    renews, its reason the request id and the claims."""
    var entry = AuditEntry.new(by, String(ACTION_ENROLL_REJECT))
    if request.renewal_of:
        entry.node_id = Optional[String](request.renewal_of.value().as_str())
    var said = String("request ") + request.request_id.to_hex() + "; claims " + claims_summary(request.claims)
    if why:
        entry.reason = Optional[String](said + "; " + why.value())
    else:
        entry.reason = Optional[String](said^)
    return entry^


def _refusal_of(error_of_store: RejectError) -> EnrollmentRefusal:
    """The refusal an error of the store's rejection is; a failure of the store is logged."""
    if error_of_store.kind == RejectError.UNKNOWN_REQUEST:
        return EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_REQUEST)
    if error_of_store.kind == RejectError.NOT_PENDING:
        return EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_NOT_PENDING)
    error["a rejection could not be written: nothing changed", _MODULE](Field("why", ArgStr(String(error_of_store))))
    return EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_STORE_FAILED)


def _actor_of(by: String) -> Actor:
    """The actor of a change made by `by`: the coordinator, CI, or an operator's token."""
    if by == String(ACTOR):
        return Actor(Actor.ACTOR_COORDINATOR)
    if by == "ci":
        return Actor(Actor.ACTOR_CI)
    return Actor(Actor.ACTOR_OPERATOR)


def _entry_proto(entry: AuditEntry) -> ProtoEntry:
    """`entry` as `hostkeeper.operator.v1` says it (`entry_proto` of the operator service): the time is the audit file's, so
    none."""
    return ProtoEntry(
        entry.seq,
        _actor_of(entry.by),
        entry.action.copy(),
        entry.service.copy(),
        entry.node_id.copy(),
        entry.reason.copy(),
        Optional[UInt64](),
        Optional[String](entry.by.copy()),
        entry.host_group.copy(),
        entry.api_token.copy(),
    )


def _reject_typed[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](
    mut enrollment: Enrollment[R, C, O, G], request: RejectRequest, by: String
) raises EnrollmentRefusal -> RejectResponse:
    """`Enrollment.Reject` by `by` (the name of the operator's token, already checked): the pending request it names is
    rejected. Answers the `enroll_reject` entry of the first rejection, and none for a repeat (or an entry that could not be
    written, logged).

    Raises `invalid_request` (the request id or the reason), `unknown_request`, `not_pending` (the request was approved or
    issued, or its host was retired), `store_failed`. Nothing changes, and nothing is audited."""
    var id = KeyHash.from_hex(request.request_id)
    if not id:
        raise EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    var why = optional_reason(request.reason)
    var now = enrollment.clock.now_unix()
    var first: Bool
    var rejected: RequestView
    try:
        var rejection = store_reject(enrollment.store, id.value(), now)
        first = rejection.first
        rejected = rejection.request.copy()
    except error_of_store:
        raise _refusal_of(error_of_store)
    if not first:
        return RejectResponse(Optional[ProtoEntry]())
    var written = audit_entry_to(enrollment.ops, _reject_entry(by, rejected, why), now)
    if written:
        return RejectResponse(Optional[ProtoEntry](_entry_proto(written.value())))
    return RejectResponse(Optional[ProtoEntry]())


def reject[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](
    mut enrollment: Enrollment[R, C, O, G], request: RejectRequest, by: String
) raises Refused -> RejectResponse:
    """`Enrollment.Reject` by `by` (the name of the operator's token, already checked): the pending request it names is
    rejected. Answers the `enroll_reject` entry of the first rejection, and none for a repeat (or an entry that could not be
    written, logged).

    Raises `invalid_request` (the request id or the reason), `unknown_request`, `not_pending` (the request was approved or
    issued, or its host was retired), `store_failed`. Nothing changes, and nothing is audited."""
    try:
        return _reject_typed(enrollment, request, by)
    except refusal:
        raise Refused(refusal)


def deny_host[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](mut enrollment: Enrollment[R, C, O, G], host: HostId) raises HostsRefusal -> Bool:
    """Writes the deny row of the enrolled host `host` (the store's `deny`): its heartbeats and its `Renew` are refused
    `denied` from now on. Returns whether the row is new: false for a host denied already.

    Raises `unknown_host` (the store holds no record of a host with the id: a farm-CA host, or none) and `store_failed`
    (logged)."""
    var held: HostHeld
    try:
        held = enrollment.store.held(host)
    except why:
        error["a deny row could not be written", _MODULE](Field("host_id", ArgStr(host.as_str())), Field("why", ArgStr(String(why))))
        raise HostsRefusal(HostsRefusal.HOSTS_REFUSAL_STORE_FAILED)
    if held.kind == HostHeld.NONE:
        raise HostsRefusal(HostsRefusal.HOSTS_REFUSAL_UNKNOWN_HOST)
    try:
        return deny(enrollment.store, host)
    except why:
        error["a deny row could not be written", _MODULE](Field("host_id", ArgStr(host.as_str())), Field("why", ArgStr(String(why))))
        raise HostsRefusal(HostsRefusal.HOSTS_REFUSAL_STORE_FAILED)


def expire_requests[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](mut enrollment: Enrollment[R, C, O, G]) -> Int:
    """One sweep at the time the clock reads: every request that has waited longer than the request TTL expires, and each is
    audited `request_expired`. Returns the number of the requests it expired. A sweep that cannot read or write the store is
    logged and returns none; the next sweep goes on with the requests still waiting."""
    var ids = expire_requests_in(
        enrollment.store, enrollment.ops, enrollment.clock.now_unix(), enrollment.request_ttl_secs
    )
    return len(ids)
