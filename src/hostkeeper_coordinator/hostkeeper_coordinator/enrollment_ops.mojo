# =============================================================================
# enrollment_ops.mojo -- the enrollment's port to the coordinator's operations store: its audit entries, the used mark of an inventory record, the inventory.
# =============================================================================
#
# The port of the impl of the enrollment's ops port over `OpsStore` in crates/hostkeeper-coordinator/src/enrollment (`write_entry` of approve.rs,
# `record_auto_approval` of by_record.rs, the inventory read of the same): `CoreOps` is `EnrollmentOps` (src/hostkeeper_coordinator_enrollment/.../ops.mojo) over an
# `OpsStore`, which the coordinator's `Core` also holds.
#
#   audit        one change of nothing but its audit entry, storage first (`Write.BEFORE_MEMORY`): the entry as the store numbered it.
#   audited      every entry of the audit the backend holds, oldest first.
#   mark_used    the used mark of the inventory record of a host, as a change of the inventory alone, storage first; whether a free record was marked.
#   records      the inventory as the store holds it in memory.
#
# Differences from the Rust, stated:
#   * The Rust `record_auto_approval` writes the audit entry and the used mark as ONE change of the ops store. The port has `audit` and `mark_used` as two calls
#     (ops.mojo of the enrollment package says so), so they are two changes here, the entry first and the mark after it; `mark_used` makes no audit line.
#   * `OpsStore` is not `Copyable`, so it is held behind an `ArcPointer`: copies of a `CoreOps` share one store. It is NOT the store the `Core` of the api holds
#     (that one is owned by the `Core`): `core_ops` opens a second `OpsStore` over a copy of the backend handle. Over Postgres every storage-first change reads the
#     operations state afresh in its transaction (`OpsStore._install`), so each store sees the other's commit at its next change, and the `Core`'s memory takes the
#     enrollment's entries and marks at its next refresh. Over the `Fake` a begin reads no rows afresh (unless `hold_edits` is set), so two stores over one fake do not
#     see each other's commits in memory; the tests of this file therefore use one `CoreOps` and its copies.
#   * The store stamps an entry with its own clock (the Rust audit file does too); `audit` sets that clock to the time it is given, so the line is stamped `at`.
#     `CoreOps.__init__` takes the clock the store was made with (`OpsStore.with_unix`) for that.
#   * The store's `OpsError` is the enrollment port's by its text (`OpsError(String(why))`).
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_enrollment.inventory_match import mark_used as mark_used_in
from hostkeeper_coordinator_enrollment.ops import EnrollmentOps, OpsError
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_coordinator_store.ops_store import OpenChange, OpsStore, Write
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_enrollment.names import HostId, KeyHash


struct CoreOps[B: Backend](EnrollmentOps, Copyable, Movable):
    """The enrollment's ops port over an `OpsStore`. Copies share the store."""

    var _ops: ArcPointer[OpsStore[Self.B]]
    var _stamp: UnixClock

    def __init__(out self, var ops: OpsStore[Self.B], stamp: UnixClock):
        """The port over `ops`, whose audit lines are stamped by `stamp`: the store must have been made `with_unix` a copy of it, and `audit` sets it to the time
        it is given."""
        self._ops = ArcPointer[OpsStore[Self.B]](ops^)
        self._stamp = stamp.copy()

    def audit(mut self, entry: AuditEntry, at: UInt64) raises OpsError -> AuditEntry:
        self._stamp.set(at)
        try:
            var open = self._ops[].open_change(Write.BEFORE_MEMORY)
            return self._ops[].land(open^, entry.copy())
        except why:
            raise OpsError(String(why))

    def audited(self) raises OpsError -> List[AuditEntry]:
        try:
            return self._ops[].audit_log()
        except why:
            raise OpsError(String(why))

    def mark_used(mut self, host: HostId, request_id: KeyHash, at: UInt64) raises OpsError -> Bool:
        var open: OpenChange[Self.B]
        try:
            open = self._ops[].open_change(Write.BEFORE_MEMORY)
        except why:
            raise OpsError(String(why))
        if not mark_used_in(open.state.inventory, host.as_str(), request_id.to_hex(), at):
            self._ops[].abandon(open^)
            return False
        try:
            _ = self._ops[].land_many(open^, List[AuditEntry]())
        except why:
            raise OpsError(String(why))
        return True

    def records(self) raises OpsError -> List[InventoryRecord]:
        return self._ops[].state().inventory.copy()


def core_ops[B: Backend & Copyable](backend: B) raises OpsError -> CoreOps[B]:
    """The port over an `OpsStore` of its own, opened on a copy of `backend` (the state it holds is loaded): the way the start makes the enrollment's port, the
    `Core` of the api holding the store it was made with.

    Raises `OpsError`: the backend cannot read the operations state."""
    var stamp = UnixClock.system()
    var store: OpsStore[B]
    try:
        store = OpsStore[B].open(backend.copy()).with_unix(stamp.copy())
    except why:
        raise OpsError(String(why))
    return CoreOps[B](store^, stamp)
