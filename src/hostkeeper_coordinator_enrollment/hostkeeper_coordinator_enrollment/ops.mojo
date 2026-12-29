# =============================================================================
# ops.mojo -- the port the enrollment writes its audit entries and its inventory marks through.
# =============================================================================
#
# The port of the audit side of crates/hostkeeper-coordinator/src/enrollment (`Enrollment::audit`, `write_entry`,
# `audit_entry`, the `ACTION_*` constants of approve.rs, by_record.rs, reject.rs, expiry.rs and rpc.rs, `UNGROUPED_ROLE`,
# `INVENTORY_APPROVER`) over the one part of crate::ops::OpsStore enrollment uses (PLAN S4: the ops store is not in Mojo
# yet): `EnrollmentOps` is the port, `MemoryOps` its in-memory implementation, which the tests use; the coordinator's ops
# store implements the trait when it is ported (step H9).
#
# Differences from the Rust:
# - The Rust `Enrollment` holds an `Option<Arc<OpsStore>>` set by `audit_to` (the coordinator takes the enrollment at its
#   start). Here the enrollment owns its port from its construction, so there is no "no ops store to audit in" case, and
#   `audit_to` is a free function that writes one entry: it is the Rust `Enrollment::audit` over a given port.
# - The Rust `OpsStore::change` writes an entry and changes the state (the inventory's used mark) as one change. The port
#   has `audit` and `mark_used` as two calls; the callers (by_record.mojo) mark a record only after its entry landed, which
#   is what one change that fails as a whole does.
# - The port's `audit` takes the time the entry is written at (`at`), which the audit file stamps in the Rust; the entries
#   the port returns are numbered (`seq`), as the ops store numbers them.
# - `MemoryOps.fail_at(n)` makes the n-th call of `audit` (counted from the ops' creation, from 1) fail once, in place of
#   the Rust tests' failing file system; `fail_records(True)` and `fail_mark_used(True)` make the reads of the inventory and the
#   marks of a record used fail until turned off.
# =============================================================================

from std.memory import ArcPointer

from log import ArgStr, Field, error

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_enrollment.names import HostId, KeyHash

from hostkeeper_coordinator_enrollment.inventory_match import mark_used as mark_used_in

comptime _MODULE = "hostkeeper_coordinator_enrollment.ops"

comptime ACTOR: StaticString = "coordinator"
"""The name the coordinator's own entries are written under (`reconcile::COORDINATOR`)."""

comptime ACTION_ENROLL_REQUESTED: StaticString = "enroll_requested"
"""The audit action of a request posted (`rpc::ACTION_REQUESTED`)."""
comptime ACTION_ENROLL_ISSUED: StaticString = "enroll_issued"
"""The audit action of a certificate issued at a poll (`rpc::ACTION_ISSUED`)."""
comptime ACTION_CERT_RENEWED: StaticString = "cert_renewed"
"""The audit action of a certificate renewed (`rpc::ACTION_RENEWED`)."""
comptime ACTION_ENROLL_APPROVE: StaticString = "enroll_approve"
"""The audit action of an approval (`approve::ACTION_APPROVE`)."""
comptime ACTION_ENROLL_REPLACE: StaticString = "enroll_replace"
"""The audit action of an approval that takes a host id over (`approve::ACTION_REPLACE`)."""
comptime ACTION_ENROLL_APPROVE_REFUSED: StaticString = "enroll_approve_refused"
"""The audit action of a refused approval (`approve::ACTION_REFUSED`)."""
comptime ACTION_AUTO_APPROVED: StaticString = "enrollment.auto_approved"
"""The audit action of an approval made by an inventory record (`by_record::ACTION_AUTO_APPROVED`)."""
comptime ACTION_ENROLL_REJECT: StaticString = "enroll_reject"
"""The audit action of a rejection (`reject::ACTION_REJECT`)."""
comptime ACTION_REQUEST_EXPIRED: StaticString = "request_expired"
"""The audit action of a request that expired (`expiry::ACTION_EXPIRED`)."""

comptime INVENTORY_APPROVER: StaticString = "inventory"
"""The approver of an approval made by an inventory record (`by_record::INVENTORY_APPROVER`)."""
comptime UNGROUPED_ROLE: StaticString = "ungrouped"
"""The role the store records for a host approved in no group (`approve::UNGROUPED_ROLE`)."""


struct OpsError(Copyable, Equatable, Movable, Writable):
    """What the ops port refuses with: its text."""

    var text: String

    def __init__(out self, var text: String):
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


trait EnrollmentOps(Copyable, Deinitable, Movable):
    """The part of the coordinator's ops store enrollment writes to and reads: the audit log, the used mark of an inventory
    record and the inventory itself."""

    def audit(mut self, entry: AuditEntry, at: UInt64) raises OpsError -> AuditEntry:
        """Writes `entry`, at the time `at`; the entry as the store numbered it."""
        ...

    def audited(self) raises OpsError -> List[AuditEntry]:
        """The entries written, in order."""
        ...

    def mark_used(mut self, host: HostId, request_id: KeyHash, at: UInt64) raises OpsError -> Bool:
        """Marks the record of `host` used by the approval of `request_id` at `at`; whether a free record was marked (one
        that is gone or already used is left as it is)."""
        ...

    def records(self) raises OpsError -> List[InventoryRecord]:
        """The host inventory as it is now."""
        ...


struct _Cell(Movable):
    var entries: List[AuditEntry]
    var times: List[UInt64]
    var records: List[InventoryRecord]
    var calls: Int
    var failing: Int
    var records_fail: Bool
    var mark_fail: Bool

    def __init__(out self):
        self.entries = List[AuditEntry]()
        self.times = List[UInt64]()
        self.records = List[InventoryRecord]()
        self.calls = 0
        self.failing = 0
        self.records_fail = False
        self.mark_fail = False


struct MemoryOps(EnrollmentOps, Copyable, Movable):
    """The ops port over memory. Copies share one state, as copies of the Rust `Arc<OpsStore>` do."""

    var _cell: ArcPointer[_Cell]

    def __init__(out self):
        self._cell = ArcPointer[_Cell](_Cell())

    def fail_at(self, n: Int):
        """Makes the `n`-th call of `audit` from now on counting from the ops' creation (1 is the first) fail once; 0 turns
        it off."""
        self._cell[].failing = n

    def fail_records(self, on: Bool):
        """Makes every read of the inventory (`records`) fail while `on`."""
        self._cell[].records_fail = on

    def fail_mark_used(self, on: Bool):
        """Makes every call of `mark_used` fail while `on`."""
        self._cell[].mark_fail = on

    def entries(self) -> List[AuditEntry]:
        """The entries written, in order."""
        return self._cell[].entries.copy()

    def times(self) -> List[UInt64]:
        """The time each entry of `entries` was written at, in the same order."""
        return self._cell[].times.copy()

    def add_record(self, var record: InventoryRecord):
        """Adds `record` to the inventory (the operator's `AddRecord`, which checks the record, is the operator service's)."""
        self._cell[].records.append(record^)

    def audit(mut self, entry: AuditEntry, at: UInt64) raises OpsError -> AuditEntry:
        self._cell[].calls += 1
        if self._cell[].failing != 0 and self._cell[].calls == self._cell[].failing:
            raise OpsError(String("injected failure at audit call ") + String(self._cell[].calls))
        var numbered = entry.copy()
        numbered.seq = UInt64(len(self._cell[].entries) + 1)
        self._cell[].entries.append(numbered.copy())
        self._cell[].times.append(at)
        return numbered^

    def audited(self) raises OpsError -> List[AuditEntry]:
        return self._cell[].entries.copy()

    def mark_used(mut self, host: HostId, request_id: KeyHash, at: UInt64) raises OpsError -> Bool:
        if self._cell[].mark_fail:
            raise OpsError(String("injected failure of mark_used"))
        return mark_used_in(self._cell[].records, host.as_str(), request_id.to_hex(), at)

    def records(self) raises OpsError -> List[InventoryRecord]:
        if self._cell[].records_fail:
            raise OpsError(String("injected failure of records"))
        return self._cell[].records.copy()


def audit_entry_to[O: EnrollmentOps](mut ops: O, entry: AuditEntry, now: UInt64) -> Optional[AuditEntry]:
    """Writes `entry` through `ops`, at `now`: the entry as numbered, or none when the write failed (logged; the call that
    made the change is not failed by it: the Rust `Enrollment::audit`)."""
    try:
        return Optional[AuditEntry](ops.audit(entry, now))
    except why:
        error["an enrollment audit entry could not be written", _MODULE](Field("why", ArgStr(String(why))))
        return Optional[AuditEntry]()


def audit_to[
    O: EnrollmentOps
](mut ops: O, by: String, action: String, node: Optional[String], reason: String, now: UInt64):
    """Writes an entry by `by` for `action`, about `node` when there is one, with `reason`, at `now`. A failure is logged and
    never raised."""
    var entry = AuditEntry.new(by, action)
    entry.node_id = node.copy()
    entry.reason = Optional[String](reason)
    _ = audit_entry_to(ops, entry, now)
