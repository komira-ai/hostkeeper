# =============================================================================
# by_record_parts.mojo -- approval by the host inventory, over the store and the ops port.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/by_record.rs (`Waits`, `ByRecord`, `record_auto_approval`,
# `Enrollment::approve_by_record`, `Enrollment::approve_matching` and `Enrollment::chosen`): entering a record that names a
# host group (or a role) is the approval of the host it was entered for, so the coordinator approves a pending request by
# the record itself, with no `Enrollment.Approve`.
#
# `approve_by_record_in` approves the pending request `id` when every condition holds, and otherwise leaves it pending for
# an operator (`Waits` says which did not):
#
# - it is not a renewal, and its state is pending (not a `duplicate_claim`);
# - the records match it (`match_claims`) as exactly one record, open or not: an ambiguous match stays with the operator;
# - the match is exact (`matches_exactly`): by a data MAC among the claimed addresses and, when the record holds a BMC MAC,
#   that BMC MAC claimed; a Mac by its serial;
# - the record is open (the time is before its `approve_until_unix`), unused, and names a host group or a role;
# - from a coordinator that holds host groups, that name is a group it holds;
# - no other pending request contests the record.
#
# It then approves through the store's `approve_recorded` as an operator's approval is made, as the record's host id and
# role, bound to the SHA-256 of the request's key, with no service, by `inventory`; from a coordinator that holds host
# groups, in the record's group. The store checks again, in the write that approves, what an operator's approval is held
# to; each refusal leaves the request pending (logged, not audited, the record untouched).
#
# Differences from the Rust:
# - The functions take the store and the ops port, not the `Enrollment` (by_record.mojo has the functions of that name over
#   the `Enrollment`): the core of the enrollment approves by record when a request is posted, and this module does not name
#   `Enrollment`, so there is no cycle of imports between modules.
# - The inventory (`records`), the groups held (`held`, given by the caller) and the time (`now`) are arguments: the Rust reads them
#   from the ops store, the desired store and the clock.
# - `Waits` is a struct of a kind and, for `REFUSED`, the refusal; it is also what `_chosen` raises, in place of the Rust
#   `Result<_, Waits>`. `ByRecord` is a struct of a kind (`APPROVED`, `WAITS`), the `Waits` (the default `NOT_PENDING` when
#   approved) and the `Approved` (none when it waits); the Rust `entry` (the audit entry as numbered) is not kept.
# - `record_auto_approval` writes the entry and then marks the record used, as two calls of the port, the mark only when the
#   entry landed (the Rust makes both as one change of the ops file, which fails as a whole). A failure of either is logged;
#   the approval stands.
# - `approve_matching_in` takes the record, where the Rust takes its host id.
# =============================================================================

from log import ArgStr, Field, error, info

from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_enrollment.names import HostId, KeyHash, ServiceName
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.rows import RequestView
from hostkeeper_enrollment.store_approve import ApprovalRecord, Decision, approve_recorded
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_proto.enrollment import EnrollmentRefusal

from hostkeeper_coordinator_enrollment.approve_parts import (
    ApprovalLine,
    Approved,
    Checked,
    approval_entry,
    approve_refusal_of,
    no_nonce,
    recorded_of,
    role_of,
    token_of,
)
from hostkeeper_coordinator_enrollment.groups import group_in
from hostkeeper_coordinator_enrollment.inventory_match import (
    Contested,
    InventoryMatch,
    contests_in,
    group,
    is_contested,
    match_claims,
)
from hostkeeper_coordinator_enrollment.ops import EnrollmentOps, INVENTORY_APPROVER, audit_entry_to

comptime _MODULE = "hostkeeper_coordinator_enrollment.by_record"


struct Waits(Copyable, Movable, Writable):
    """Why a request was left pending for an operator."""

    comptime NOT_PENDING: UInt8 = 0
    """The request is unknown, or is no longer pending (approved, issued, denied or expired)."""
    comptime DUPLICATE_CLAIM: UInt8 = 1
    """The request is a `duplicate_claim`: it needs `Approve` with `replace`."""
    comptime RENEWAL: UInt8 = 2
    """The request renews a host's certificate."""
    comptime UNMATCHED: UInt8 = 3
    """No record matches the request."""
    comptime AMBIGUOUS: UInt8 = 4
    """More than one record matches the request."""
    comptime INEXACT: UInt8 = 5
    """The one record matches, but not exactly: the request claims no BMC MAC, or another one, than the record holds."""
    comptime USED: UInt8 = 6
    """The record is used."""
    comptime NO_ROLE: UInt8 = 7
    """The record names neither a host group nor a role."""
    comptime UNKNOWN_HOST_GROUP: UInt8 = 8
    """The coordinator holds host groups, and none has the name the record gives: a record added before it held groups,
    whose role names none."""
    comptime CLOSED: UInt8 = 9
    """The record's window is closed."""
    comptime CONTESTED: UInt8 = 10
    """Another pending request matches the record too."""
    comptime BAD_RECORD: UInt8 = 11
    """The record's host id or role breaks its rule (an ops file edited by hand)."""
    comptime REFUSED: UInt8 = 12
    """The store refused the approval, as it would an operator's: `refusal` says which."""
    comptime UNREADABLE: UInt8 = 13
    """The request, or the pending requests, could not be read."""

    var kind: UInt8
    var refusal: EnrollmentRefusal
    """For `REFUSED`: the refusal of the store; the unspecified one otherwise."""

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.refusal = EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNSPECIFIED)

    @staticmethod
    def refused(refusal: EnrollmentRefusal) -> Self:
        """The store refused the approval with `refusal`."""
        var out = Self(Self.REFUSED)
        out.refusal = refusal
        return out^

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.REFUSED:
            writer.write("refused ", token_of(self.refusal))
        else:
            writer.write("waits ", Int(self.kind))


struct ByRecord(Copyable, Movable):
    """What `approve_by_record_in` did."""

    comptime APPROVED: UInt8 = 0
    """The request was approved as the record's host id and role, or group: `approved` holds it."""
    comptime WAITS: UInt8 = 1
    """The request stays pending: `waits` says why."""

    var kind: UInt8
    var waits: Waits
    var approved: Optional[Approved]

    def __init__(out self, kind: UInt8, var waits: Waits, var approved: Optional[Approved]):
        self.kind = kind
        self.waits = waits^
        self.approved = approved^

    @staticmethod
    def waiting(var waits: Waits) -> Self:
        """The request stays pending for the reason `waits`."""
        return Self(Self.WAITS, waits^, Optional[Approved]())

    @staticmethod
    def done(var approved: Approved) -> Self:
        """The request was approved."""
        return Self(Self.APPROVED, Waits(Waits.NOT_PENDING), Optional[Approved](approved^))


struct _Chosen(Movable):
    var view: RequestView
    var record: InventoryRecord

    def __init__(out self, var view: RequestView, var record: InventoryRecord):
        self.view = view^
        self.record = record^


def _chosen[
    R: Records
](mut store: EnrollmentStore[R], id: KeyHash, records: List[InventoryRecord], now: UInt64) raises Waits -> _Chosen:
    """The request `id` and the record of `records` that may approve it at `now`, or what makes it wait."""
    var found: Optional[RequestView]
    try:
        found = store.request(id, now)
    except why:
        error["cannot read a request: it is not approved by a record", _MODULE](Field("why", ArgStr(String(why))))
        raise Waits(Waits.UNREADABLE)
    if not found:
        raise Waits(Waits.NOT_PENDING)
    var view = found.take()
    if view.renewal_of:
        raise Waits(Waits.RENEWAL)
    if view.state == "duplicate_claim":
        raise Waits(Waits.DUPLICATE_CLAIM)
    if view.state != "pending":
        raise Waits(Waits.NOT_PENDING)
    var matched = match_claims(records, view.claims)
    if matched.kind == InventoryMatch.NONE:
        raise Waits(Waits.UNMATCHED)
    if matched.kind == InventoryMatch.AMBIGUOUS:
        raise Waits(Waits.AMBIGUOUS)
    var record = matched.records[0].copy()
    if not matched.exact:
        raise Waits(Waits.INEXACT)
    if record.used:
        raise Waits(Waits.USED)
    if group(record) == "":
        raise Waits(Waits.NO_ROLE)
    if now >= record.approve_until_unix:
        raise Waits(Waits.CLOSED)
    var contested: List[Contested]
    try:
        contested = contests_in(store, records, now)
    except why:
        error["cannot read the enrollment requests", _MODULE](Field("why", ArgStr(String(why))))
        raise Waits(Waits.UNREADABLE)
    if is_contested(contested, id.to_hex()):
        raise Waits(Waits.CONTESTED)
    return _Chosen(view^, record^)


def record_auto_approval[O: EnrollmentOps](mut ops: O, approval: ApprovalLine, host_id: HostId, now: UInt64):
    """Writes the audit entry of `approval`, an approval made by an inventory record, at `now`, and marks the record of its
    host id used by it, at the time of the approval. A record that is gone or already used is left as it is."""
    var entry = audit_entry_to(ops, approval_entry(approval), now)
    if not entry:
        error[
            "the audit entry of an inventory approval and the mark that its record is used could not be written: the approval"
            " stands",
            _MODULE,
        ](Field("request_id", ArgStr(approval.request_id.to_hex())))
        return
    try:
        _ = ops.mark_used(host_id, approval.request_id, approval.approved_unix)
    except why:
        error["the mark that an inventory record is used could not be written: the approval stands", _MODULE](
            Field("request_id", ArgStr(approval.request_id.to_hex())), Field("why", ArgStr(String(why)))
        )


def approve_by_record_in[
    R: Records, O: EnrollmentOps
](
    mut store: EnrollmentStore[R],
    mut ops: O,
    id: KeyHash,
    held: Optional[HostGroups],
    records: List[InventoryRecord],
    now: UInt64,
) -> ByRecord:
    """Approves the pending request `id` by the record of `records` it matches, when every condition in the module's header
    holds, at `now`; otherwise the request stays as it was."""
    var chosen: _Chosen
    try:
        chosen = _chosen(store, id, records, now)
    except waits:
        return ByRecord.waiting(waits.copy())
    var record = chosen.record.copy()
    var host_id: HostId
    try:
        host_id = HostId.parse(record.host_id)
    except:
        return ByRecord.waiting(Waits(Waits.BAD_RECORD))
    var role = role_of(group(record))
    if not role:
        return ByRecord.waiting(Waits(Waits.BAD_RECORD))
    var host_group = Optional[String]()
    if held:
        try:
            var named = group_in(group(record), String(), held.value())
            if named:
                host_group = Optional[String](named.value().as_str())
        except:
            return ByRecord.waiting(Waits(Waits.UNKNOWN_HOST_GROUP))
    var reason = String("approved by its inventory record ") + record.host_id
    var checked = Checked(
        id.copy(),
        id.copy(),
        Decision(host_id.copy(), role.value(), List[ServiceName](), False, host_group^),
        reason.copy(),
    )
    var approval = ApprovalRecord(String(INVENTORY_APPROVER), now, reason^, no_nonce(), Optional[UInt64]())
    var approved_group: String
    try:
        var approved = approve_recorded(store, checked.request_id, checked.key_sha256, checked.decision, approval)
        approved_group = approved.host_group.copy()
    except why:
        var refusal = approve_refusal_of(why)
        info["an inventory record did not approve its request: it stays pending", _MODULE](
            Field("request_id", ArgStr(id.to_hex())),
            Field("host_id", ArgStr(record.host_id)),
            Field("refusal", ArgStr(token_of(refusal))),
        )
        return ByRecord.waiting(Waits.refused(refusal))
    var line = recorded_of(checked, approval, chosen.view.claims, approved_group)
    record_auto_approval(ops, line, host_id, now)
    info["a request was approved by its inventory record", _MODULE](
        Field("request_id", ArgStr(id.to_hex())), Field("host_id", ArgStr(host_id.as_str()))
    )
    return ByRecord.done(
        Approved(chosen.view.copy(), host_id^, checked.decision.role.copy(), approved_group^, False)
    )


def approve_matching_in[
    R: Records, O: EnrollmentOps
](
    mut store: EnrollmentStore[R],
    mut ops: O,
    record: InventoryRecord,
    held: Optional[HostGroups],
    records: List[InventoryRecord],
    now: UInt64,
) -> List[ByRecord]:
    """Tries `approve_by_record_in` on every pending request that matches `record` among `records` (the records as they are
    now): the requests it was tried on, in the order the store lists them, with what became of each."""
    var out = List[ByRecord]()
    var pending: List[RequestView]
    try:
        pending = store.pending(now)
    except why:
        error["cannot read the pending requests: none is approved by a record", _MODULE](
            Field("why", ArgStr(String(why)))
        )
        return out^
    for i in range(len(pending)):
        var matched = match_claims(records, pending[i].claims)
        if matched.kind == InventoryMatch.MATCHED and matched.records[0].host_id == record.host_id:
            out.append(approve_by_record_in(store, ops, pending[i].request_id, held, records, now))
    return out^
