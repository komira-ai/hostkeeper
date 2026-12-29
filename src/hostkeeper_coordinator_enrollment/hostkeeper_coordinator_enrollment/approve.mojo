# =============================================================================
# approve.mojo -- `Enrollment.Approve` as a plain function over the store, and the audit of every approval and refused
# approval.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/approve.rs (design 5.7 step 3). `approve` checks the request's
# fields, each against its own refusal, then the key hash against the pending request's (in constant time), then the host
# id against the host inventory: a request (not a renewal) that matches exactly one record is approved as that record's
# host id, which an empty host id defaults to, and a host id other than the record's is `record_mismatch` unless the
# approval replaces. Before that, a request that matches a record another pending request matches is `record_contested`,
# whatever the approval names and even when it replaces: the operator rejects all but one first. A request that matches no
# record, or several, is approved as the host id named, which it must name. Then it calls the store's `approve_recorded`,
# which checks again in the write that records it: the request is pending, not a `duplicate_claim` unless the approval
# replaces, the host id is not held by another key nor denied unless it replaces. That one write records the approval with
# the host id, role, services, host group, approver, time and reason; issuance stays with `Poll`.
#
# From a coordinator that holds host groups (`held`) an approval places its host in a group (`docs/design/hostgroups.md`
# section 1.2): the one its `host_group` names, or else its `role`, read as a group's name (`group_in`), which must be held
# (`unknown_host_group`); the role the store writes is the group's name. With neither named the host is enrolled in no group,
# under the placeholder role `ungrouped`; the reason is optional. It names no services (`services_retired`). A renewal, or a
# `replace` of a host in a group, keeps that group: naming another is `host_group_differs`, checked by the store in the same
# write. A coordinator that holds none approves by role and services, as before groups, and refuses a `host_group`
# (`unknown_host_group`).
#
# The audit entry is made from the approval record right after that write (`enroll_approve` or `enroll_replace`); a refused
# approval is audited `enroll_approve_refused` with its token, and changes nothing else. An approval an operator makes does
# not mark an inventory record used.
#
# Differences from the Rust:
# - The function takes the fields of the operator's `ApproveRequest` it needs as an `ApproveInput`, the groups the
#   coordinator holds as `held` (PLAN S5: none for a coordinator that holds none) and the operator's name as `by`; it reads
#   the inventory from the ops port. There is no `known` filter on services: which services the coordinator manages is the
#   operator service's (step H11).
# - Not ported: `Enrollment::audit_to` (the start-up repair of the audit of approvals and expiries made before a stop, and
#   the audit pruning it follows) is the Coordinator's (step H9); `Approved.entry` is not kept.
# - The refusal is raised as `Refused`, which carries the proto `EnrollmentRefusal` (a proto enum cannot be an untyped error); its token is `token_of`.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_enrollment.names import HostId, KeyHash, Role, ServiceName
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.rows import RequestView
from hostkeeper_enrollment.store_approve import ApprovalRecord, Decision, approve_recorded
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.validity import UnixClock
from hostkeeper_proto.enrollment import EnrollmentRefusal

from hostkeeper_coordinator_enrollment.approve_parts import (
    Approved,
    Checked,
    Refused,
    approval_entry,
    approve_refusal_of,
    no_nonce,
    optional_reason,
    recorded_of,
    role_of,
    services_of,
    token_of,
)
from hostkeeper_coordinator_enrollment.enrollment import Enrollment
from hostkeeper_coordinator_enrollment.groups import group_in
from hostkeeper_coordinator_enrollment.inventory_match import (
    Contested,
    InventoryMatch,
    contests_in,
    is_contested,
    match_claims,
)
from hostkeeper_coordinator_enrollment.ops import (
    ACTION_ENROLL_APPROVE_REFUSED,
    EnrollmentOps,
    UNGROUPED_ROLE,
    audit_entry_to,
)
from hostkeeper_coordinator_enrollment.random import RandomSource

comptime _MODULE = "hostkeeper_coordinator_enrollment.approve"


@fieldwise_init
struct ApproveInput(Copyable, Movable):
    """The fields of the operator's `ApproveRequest` the plain function needs."""

    var request_id: String
    """The request, 64 hex digits."""
    var key_sha256: String
    """The SHA-256 of the key the operator approves, 64 hex digits: it must be the request's."""
    var host_id: String
    """The host id the certificate will name; empty for a request that matches one record, which is then its host id."""
    var role: String
    """The role (a group's name, from a coordinator that holds groups)."""
    var services: List[String]
    """The services the host runs; none from a coordinator that holds groups."""
    var replace: Bool
    """Take the host id over from the key that holds it, or out of its deny row."""
    var reason: String
    """The operator's reason; empty for none."""
    var host_group: String
    """The host group, from a coordinator that holds groups; empty for none."""
    var approver: String
    """Who approves (the name of the operator's token): the caller passes it as `by`."""


struct _Asked(Movable):
    """The fields of an approval as the operator named them, checked: the host id is none when none was named, for the
    inventory to fill in."""

    var request_id: KeyHash
    var key_sha256: KeyHash
    var host_id: Optional[HostId]
    var role: Role
    var services: List[ServiceName]
    var host_group: Optional[String]
    var replace: Bool
    var reason: String

    def __init__(
        out self,
        var request_id: KeyHash,
        var key_sha256: KeyHash,
        var host_id: Optional[HostId],
        var role: Role,
        var services: List[ServiceName],
        var host_group: Optional[String],
        replace: Bool,
        var reason: String,
    ):
        self.request_id = request_id^
        self.key_sha256 = key_sha256^
        self.host_id = host_id^
        self.role = role^
        self.services = services^
        self.host_group = host_group^
        self.replace = replace
        self.reason = reason^


def _refusal(number: Int) -> EnrollmentRefusal:
    return EnrollmentRefusal(number)


def _check(input: ApproveInput, held: Optional[HostGroups]) raises EnrollmentRefusal -> _Asked:
    """`input`'s fields checked, each against its own refusal; an empty host id is none named. With `held`, the host groups
    the coordinator holds, the host is placed by group, as the module says; without, by its role and services."""
    # A coordinator that holds no group refuses a group first, as it did before groups.
    if not held and input.host_group != "":
        raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_HOST_GROUP)
    var request_id = KeyHash.from_hex(input.request_id)
    if not request_id:
        raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    var key_sha256 = KeyHash.from_hex(input.key_sha256)
    if not key_sha256:
        raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    var host_id = Optional[HostId]()
    if input.host_id != "":
        try:
            host_id = Optional[HostId](HostId.parse(input.host_id))
        except:
            raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_HOST_ID)
    var role: Role
    var services = List[ServiceName]()
    var host_group = Optional[String]()
    if not held:
        var checked_role = role_of(input.role)
        if not checked_role:
            raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_ROLE)
        role = checked_role.take()
        var named = services_of(input.services)
        if not named:
            raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_SERVICE)
        services = named.take()
    elif len(input.services) > 0:
        raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_SERVICES_RETIRED)
    else:
        # Neither a group nor a role named: the host is enrolled in no group, as the placeholder role says.
        var named = group_in(input.host_group, input.role, held.value())
        if named:
            # A group's name follows the operator API's rule of a role, which is the stricter.
            var checked_role = role_of(named.value().as_str())
            if not checked_role:
                raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_ROLE)
            role = checked_role.take()
            host_group = Optional[String](named.value().as_str())
        else:
            var checked_role = role_of(String(UNGROUPED_ROLE))
            if not checked_role:
                raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_ROLE)
            role = checked_role.take()
    var reason_text = String()
    var reason = optional_reason(input.reason)
    if reason:
        reason_text = reason.take()
    return _Asked(
        request_id.take(),
        key_sha256.take(),
        host_id^,
        role^,
        services^,
        host_group^,
        input.replace,
        reason_text^,
    )


def _host_id_for(
    asked: _Asked, pending: RequestView, records: List[InventoryRecord]
) raises EnrollmentRefusal -> HostId:
    """The host id an approval `asked` of `pending` is made as, by the host inventory `records`. A request that is not a
    renewal and matches exactly one record is approved as that record's host id: an empty host id is it, and another is
    `record_mismatch` unless the approval replaces. Any other request (a renewal, which the store holds to the host id it
    renews, or one that matches no record or several) is approved as the host id named, and naming none is
    `invalid_host_id`."""
    var matched = match_claims(records, pending.claims)
    var record = Optional[InventoryRecord]()
    if matched.kind == InventoryMatch.MATCHED and not pending.renewal_of:
        record = Optional[InventoryRecord](matched.records[0].copy())
    if not asked.host_id:
        if not record:
            raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_HOST_ID)
        # The ops file holds a record's host id by the same grammar; one edited by hand to break it names no host.
        try:
            return HostId.parse(record.value().host_id)
        except:
            raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_HOST_ID)
    var named = asked.host_id.value()
    if record and named.as_str() != record.value().host_id and not asked.replace:
        raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_MISMATCH)
    return named^


def _audit_refused[
    O: EnrollmentOps
](
    mut ops: O,
    by: String,
    refusal: EnrollmentRefusal,
    request_id: Optional[KeyHash],
    host_id: Optional[HostId],
    now: UInt64,
):
    """Audits that `by` was refused `refusal` approving `request_id` (when it was one)."""
    var entry = AuditEntry.new(by, String(ACTION_ENROLL_APPROVE_REFUSED))
    if host_id:
        entry.node_id = Optional[String](host_id.value().as_str())
    if request_id:
        entry.reason = Optional[String](token_of(refusal) + "; request " + request_id.value().to_hex())
    else:
        entry.reason = Optional[String](token_of(refusal))
    _ = audit_entry_to(ops, entry, now)


def _pending_for[
    R: Records
](mut store: EnrollmentStore[R], request_id: KeyHash, key_sha256: KeyHash, now: UInt64) raises EnrollmentRefusal -> RequestView:
    """The request `request_id` names, when it exists and `key_sha256` is its key's hash (compared in constant time). The store
    checks both again in the write that approves."""
    var found: Optional[RequestView]
    try:
        found = store.request(request_id, now)
    except why:
        error["cannot read a pending request", _MODULE](Field("why", ArgStr(String(why))))
        raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_STORE_FAILED)
    if not found:
        raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_REQUEST)
    if not key_sha256.equals_in_constant_time(request_id):
        raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_KEY_MISMATCH)
    return found.take()


def _uncontested[
    R: Records
](mut store: EnrollmentStore[R], pending: RequestView, records: List[InventoryRecord], now: UInt64) raises EnrollmentRefusal:
    """Raises `record_contested` when another pending request matches an inventory record `pending` matches. A request that
    matches no record is never contested, and the pending requests are read only for one that matches."""
    if match_claims(records, pending.claims).kind == InventoryMatch.NONE:
        return
    var contested: List[Contested]
    try:
        contested = contests_in(store, records, now)
    except why:
        error["cannot read the enrollment requests", _MODULE](Field("why", ArgStr(String(why))))
        raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_STORE_FAILED)
    if is_contested(contested, pending.request_id.to_hex()):
        raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_CONTESTED)


def _approve_typed[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](
    mut enrollment: Enrollment[R, C, O, G], input: ApproveInput, held: Optional[HostGroups], by: String
) raises EnrollmentRefusal -> Approved:
    """`Enrollment.Approve` by `by` (the name of the operator's token, already checked): the pending request it names is
    approved as the role and services it names or, with `held` (the host groups the coordinator holds), in the group it names
    (the module says how), and as the host id `_host_id_for` gives by the host inventory the ops port holds: the one matching
    record's when the request matches one, which an empty host id defaults to. The certificate is made at the host's next
    `Poll`.

    Raises `invalid_request` (the request id, the key hash or the reason), `invalid_host_id`, `invalid_role` (a role beside
    another group name, or, with no group held, none), `invalid_service`, `services_retired`, `unknown_host_group`,
    `unknown_request`, `key_mismatch`, `record_contested`, `record_mismatch`, `not_pending`, `duplicate_claim`,
    `host_id_taken`, `denied`, `host_group_differs`, `store_failed`. Each is audited `enroll_approve_refused`, and nothing
    else changes."""
    var now = enrollment.clock.now_unix()
    var id = KeyHash.from_hex(input.request_id)
    var asked: _Asked
    try:
        asked = _check(input, held)
    except refusal:
        _audit_refused(enrollment.ops, by, refusal, id, Optional[HostId](), now)
        raise refusal
    var request_id = asked.request_id.copy()
    var records = List[InventoryRecord]()
    var pending: RequestView
    var host_id: HostId
    try:
        try:
            records = enrollment.ops.records()
        except why:
            error["cannot read the inventory", _MODULE](Field("why", ArgStr(String(why))))
            raise _refusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_STORE_FAILED)
        pending = _pending_for(enrollment.store, asked.request_id, asked.key_sha256, now)
        _uncontested(enrollment.store, pending, records, now)
        host_id = _host_id_for(asked, pending, records)
    except refusal:
        _audit_refused(enrollment.ops, by, refusal, Optional[KeyHash](request_id.copy()), asked.host_id.copy(), now)
        raise refusal
    var checked = Checked(
        asked.request_id.copy(),
        asked.key_sha256.copy(),
        Decision(host_id^, asked.role.copy(), asked.services.copy(), asked.replace, asked.host_group.copy()),
        asked.reason.copy(),
    )
    var record = ApprovalRecord(by.copy(), now, checked.reason.copy(), no_nonce(), Optional[UInt64]())
    var approved_group: String
    try:
        var approved = approve_recorded(
            enrollment.store, checked.request_id, checked.key_sha256, checked.decision, record
        )
        approved_group = approved.host_group.copy()
    except why:
        var refusal = approve_refusal_of(why)
        _audit_refused(
            enrollment.ops,
            by,
            refusal,
            Optional[KeyHash](request_id.copy()),
            Optional[HostId](checked.decision.host_id.copy()),
            now,
        )
        raise refusal
    var line = recorded_of(checked, record, pending.claims, approved_group)
    _ = audit_entry_to(enrollment.ops, approval_entry(line), now)
    return Approved(
        pending^, checked.decision.host_id.copy(), checked.decision.role.copy(), approved_group^, checked.decision.replace
    )



def approve[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](
    mut enrollment: Enrollment[R, C, O, G], input: ApproveInput, held: Optional[HostGroups], by: String
) raises Refused -> Approved:
    """`Enrollment.Approve` by `by` (the name of the operator's token, already checked): the pending request it names is
    approved as the role and services it names or, with `held` (the host groups the coordinator holds), in the group it names
    (the module says how), and as the host id `_host_id_for` gives by the host inventory the ops port holds: the one matching
    record's when the request matches one, which an empty host id defaults to. The certificate is made at the host's next
    `Poll`.

    Raises `invalid_request` (the request id, the key hash or the reason), `invalid_host_id`, `invalid_role` (a role beside
    another group name, or, with no group held, none), `invalid_service`, `services_retired`, `unknown_host_group`,
    `unknown_request`, `key_mismatch`, `record_contested`, `record_mismatch`, `not_pending`, `duplicate_claim`,
    `host_id_taken`, `denied`, `host_group_differs`, `store_failed`. Each is audited `enroll_approve_refused`, and nothing
    else changes."""
    try:
        return _approve_typed(enrollment, input, held, by)
    except refusal:
        raise Refused(refusal)