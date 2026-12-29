# =============================================================================
# expiry.mojo -- expiry of the requests no operator approved in time.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/expiry.rs (design 6.1: `pending` -> `unenrolled`, the request
# expired). `expire_requests_in` is one sweep, at `now`: every request that has waited for an operator longer than the
# request TTL (`--enrollment-request-ttl`, `DEFAULT_REQUEST_TTL_SECS` when not given) is expired by the store (`expire`)
# and audited `request_expired`, once, under `coordinator`. The store decides which requests a sweep expired by a write that
# lands only on the requests as read, so two sweeps, on one coordinator or two, never audit one expiry.
#
# Differences from the Rust:
# - The function takes the store and the ops port (reject.mojo has `expire_requests` over the `Enrollment`, the name the
#   Rust method has), so the core of the enrollment can name the TTL's default without a cycle of imports.
# - Not ported: `Enrollment::audit_missing_expiries` and `ExpiriesAudited` (the start-up repair of the audit of expiries
#   whose entry did not land before a stop) belong to the Coordinator (step H9), with `audit_to`; `with_request_ttl` and
#   `request_ttl_secs` are the `Enrollment`'s own.
# - The entry names the TTL the sweep expired under, which is the one the store keeps with the request.
# =============================================================================

from log import ArgStr, Field, ArgU64, error, info

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.rows import RequestView
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_reject import expire

from hostkeeper_coordinator_enrollment.ops import ACTION_REQUEST_EXPIRED, ACTOR, EnrollmentOps, audit_entry_to

comptime _MODULE = "hostkeeper_coordinator_enrollment.expiry"

comptime DEFAULT_REQUEST_TTL_SECS: UInt64 = 72 * 3600
"""How long a request waits for an operator before it expires, unless `--enrollment-request-ttl` says otherwise: 72 hours."""

comptime REASON_EXPIRED: StaticString = "request_expired"
"""The reason token of a host whose request expired, as `Enrollment.List` shows it."""


def expired_entry(view: RequestView, ttl_secs: UInt64) -> AuditEntry:
    """The audit entry of the expiry of `view`, which expired under `ttl_secs`."""
    var entry = AuditEntry.new(String(ACTOR), String(ACTION_REQUEST_EXPIRED))
    if view.renewal_of:
        entry.node_id = Optional[String](view.renewal_of.value().as_str())
    entry.reason = Optional[String](
        String("request ")
        + view.request_id.to_hex()
        + "; round "
        + String(view.round)
        + "; no operator approved it within "
        + String(ttl_secs)
        + "s"
    )
    return entry^


def expire_requests_in[
    R: Records, O: EnrollmentOps
](mut store: EnrollmentStore[R], mut ops: O, now: UInt64, ttl_secs: UInt64) -> List[KeyHash]:
    """One sweep at `now`: every request that has waited longer than `ttl_secs` expires, and each is audited
    `request_expired`. Returns the ids of the requests it expired. A sweep that cannot read or write the store is logged and
    returns none; the next sweep goes on with the requests still waiting."""
    var out = List[KeyHash]()
    var expired: List[RequestView]
    try:
        expired = expire(store, now, ttl_secs)
    except why:
        error["cannot expire the enrollment requests", _MODULE](Field("why", ArgStr(String(why))))
        return out^
    for i in range(len(expired)):
        info["an enrollment request expired: no operator approved it in time", _MODULE](
            Field("request_id", ArgStr(expired[i].request_id.to_hex())), Field("ttl_secs", ArgU64(ttl_secs))
        )
        _ = audit_entry_to(ops, expired_entry(expired[i], ttl_secs), now)
        out.append(expired[i].request_id.copy())
    return out^
