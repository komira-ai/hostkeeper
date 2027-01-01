# =============================================================================
# ops_store.mojo -- the operations store: the operations state in memory over its backend, and the changes made to it.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ops.rs (`OpsStore`, `Write`, `UnixClock`'s use, `announce`'s call),
# ops_edit.rs (a change as an edit of the backend), ops_pending.rs (the methods of the changes pending in memory; their data
# and marker are ops_pending.mojo's), ops_hooks.rs (the hooks of the tests, always compiled here) and ops_audit_only.rs
# (the numbered audit line that changes no state). The operations state is kept in memory under a lock of its own and changed
# under the store's writers' lock, in one of two orders: *storage first* (`Write.BEFORE_MEMORY`: committed, then in memory; a
# refused commit changes nothing) and *memory first* (`Write.AFTER_MEMORY`, `Write.HALT`: in memory, then held pending under the
# marker and committed; a refused commit leaves the change standing, to be tried again at every heartbeat and before the next
# change). A change commits its state, its ring entries and their audit lines as one commit, through the edit its backend
# begins (over Postgres a transaction that holds the gate, the part's row and the audit counter).
#
# Differences from the Rust code.
# - Mojo keeps no closure, so `change(write, entry, |state| ...)` is a pair: `open_change(write)` answers an `OpenChange` whose
#   `state` is the state the change is made on (a copy the caller edits in place: the Rust `next`), and `land(open, entry)` (or
#   `land_many`, `land_staged`) commits it; `abandon(open)` is the refusal of `try_change`: the caller found the change not to
#   be made, and nothing changes. `open_change` is everything the Rust does before it calls the edit, in its order, under the
#   writers' lock; `land*` everything after it. The writers' lock is held by the `OpenChange` until `land*` or `abandon` consumes
#   it, and let go on every path, a raise included.
# - A change takes the writers' lock for a `who` it makes up (a number counting up from 2^32), as no thread's id can be read:
#   two changes on two threads exclude each other, and a change does not take the lock again. The decision's seams
#   (`hold_writers`) take the `who` the decision chose.
# - The store holds its backend behind an `ArcPointer`, so that the edit that commits through the backend's own commit can
#   name it (`Via`); the Rust's `Arc<dyn Backend>` is a type parameter here.
# - `commit_across` (the commit of two stores' backends in one) is not ported: both stores commit through this store's backend,
#   which is the same backend in every use. `take_landed` (laying a commit of unknown outcome that landed over memory) is not
#   ported: `Landing::ops_over` is the Postgres store's row converter. `OpsStore::open(path)`, `open_with`, `parse`, `refusing`,
#   `with_write`, `with_append` and `files` are the files backend's (Decision D5). `read`, `change`, `try_change`,
#   `decide_change(s)` and `decide_changes_with` are the open/land pair above. The marker is set by `with_marker`.
# - The `interleave` hook of the tests replaces the state in memory with the rival's, once, at the start of the next change.
# - The log lines go to komira `log`; the `alert = "halt"` field and `target` are fields of the line. No test can read a log line,
#   so `unwritten_logged_at` answers the second the last failure was logged at (a field the Rust tests read in place); a landed
#   commit resets it, as the Rust `commit_pending` resets the whole `Pending` but its marker.
# =============================================================================

from std.memory import ArcPointer

from log import ArgStr, ArgU64, Field, error, warn

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry, AuditLine, Logged, Query, AUDIT_RING, announce
from hostkeeper_coordinator_store.audit_actions import AuditOnly
from hostkeeper_coordinator_store.backend import Backend, Health, Loaded, LoggedVisitor
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.beat import HostBeat
from hostkeeper_coordinator_store.commit import Landing
from hostkeeper_coordinator_store.decision import Opened, StageClaim
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.desired_edit import Staged
from hostkeeper_coordinator_store.edit import Edit, Facts, Part, Scope
from hostkeeper_coordinator_store.errors import IoError, OpsError
from hostkeeper_coordinator_store.errors_backend import BackendError, ops_of_backend
from hostkeeper_coordinator_store.facts_generations import Generations
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.inventory_window import RecordWindow
from hostkeeper_coordinator_store.ops_pending import (
    Marker,
    OpsCell,
    halt_unwritten,
    hold,
    mark,
    pending_changes,
    renumber,
    unlanded,
    unmark,
)
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_coordinator_store.via import Via
from hostkeeper_coordinator_store.writers import Writers, Writing

comptime UNWRITTEN_LOG_EVERY: UInt64 = 60
"""How often, in seconds, a change that is still not written is logged."""


struct Write(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """When a change reaches storage, and what it is for: `AFTER_MEMORY` and `HALT` are in memory first (a raise, which must
    not be lost to a failed write), `BEFORE_MEMORY` storage first (a clear, which must not be made unless it is written)."""

    var _kind: UInt8

    comptime AFTER_MEMORY = Write(0)
    """In memory first: a raise the store must not refuse."""
    comptime HALT = Write(1)
    """In memory first: a halt."""
    comptime BEFORE_MEMORY = Write(2)
    """Storage first: the change is made only once it is committed."""

    def __init__(out self, kind: UInt8):
        self._kind = kind

    def memory_first(self) -> Bool:
        """Whether the change is in memory before its commit is tried."""
        return self._kind != 2

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind

    def __ne__(self, other: Self) -> Bool:
        return self._kind != other._kind

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == 0:
            writer.write("AfterMemory")
        elif self._kind == 1:
            writer.write("Halt")
        else:
            writer.write("BeforeMemory")


struct OpenChange[B: Backend](Movable):
    """A change begun and not yet landed: it holds the store's writers' lock, the edit its backend began, and the state the
    change is made on. Consumed by `land` of `OpsStore`, `land_many`, `land_staged` or `abandon`."""

    var state: OpsState
    """The state the change is applied to: a copy the caller edits in place (the Rust `next`)."""
    var _before: OpsState
    var _guard: Optional[Writing]
    var _edit: Optional[Edit[Self.B.Txn]]
    var _begin_error: Optional[BackendError]
    """For a memory-first change: why no edit could be begun, when that is why none was."""
    var _storage_first: Bool
    var _staged: Optional[Staged[Self.B]]

    def __init__(out self, var before: OpsState, var taken: Writing, storage_first: Bool):
        self.state = before.copy()
        self._before = before^
        self._guard = Optional[Writing](taken^)
        self._edit = Optional[Edit[Self.B.Txn]]()
        self._begin_error = Optional[BackendError]()
        self._storage_first = storage_first
        self._staged = Optional[Staged[Self.B]]()

    def _take_guard(mut self) -> Writing:
        return self._guard.take()

    def _take_edit(mut self) -> Optional[Edit[Self.B.Txn]]:
        var out = Optional[Edit[Self.B.Txn]]()
        if self._edit:
            out = Optional[Edit[Self.B.Txn]](self._edit.take())
        return out^

    def _take_staged(mut self) -> Optional[Staged[Self.B]]:
        var out = Optional[Staged[Self.B]]()
        if self._staged:
            out = Optional[Staged[Self.B]](self._staged.take())
        return out^

    def _take_failure(mut self) -> Optional[BackendError]:
        var out = Optional[BackendError]()
        if self._begin_error:
            out = Optional[BackendError](self._begin_error.take())
        return out^


struct Checkpoint(Copyable, Movable):
    """The state in memory and the facts generations, for a decision to put back (`OpsStore.rewind`)."""

    var state: OpsState
    var facts: Facts

    def __init__(out self, var state: OpsState, var facts: Facts):
        self.state = state^
        self.facts = facts^


struct _Collect(LoggedVisitor):
    """Every entry of the audit visited, past `since`."""

    var entries: List[AuditEntry]
    var since: UInt64

    def __init__(out self, since: UInt64):
        self.entries = List[AuditEntry]()
        self.since = since

    def visit(mut self, var line: Logged):
        if line.entry.seq > self.since:
            self.entries.append(line.entry.copy())


def _unavailable(var why: OpsError) -> OpsError:
    """The refusal of an audit-only line: `AUDIT_UNAVAILABLE`, as itself, and any other error as the text of the error."""
    if why.kind == OpsError.AUDIT_UNAVAILABLE:
        return why^
    return OpsError.audit_unavailable(IoError.other(String(why)))


struct OpsStore[B: Backend](Movable):
    """The operations state in memory over a backend."""

    var _backend: ArcPointer[Self.B]
    var _cell: ArcPointer[OpsCell]
    var _writing: Writers
    var _generations: Generations
    var _unix: UnixClock
    var _window: RecordWindow
    var _marker: Optional[String]

    def __init__(out self, var backend: Self.B, var state: OpsState):
        var last = backend.last_seq()
        self._backend = ArcPointer[Self.B](backend^)
        self._cell = ArcPointer[OpsCell](OpsCell(state^))
        self._writing = Writers()
        self._generations = Generations.starting_at(last)
        self._unix = UnixClock.system()
        self._window = RecordWindow()
        self._marker = Optional[String]()

    # ---- construction ----------------------------------------------------------------------------

    @staticmethod
    def over(var backend: Self.B, var state: OpsState) -> Self:
        """A store over `backend` holding `state`, as the backend loaded it: the facts' generations start at the backend's
        newest audit number."""
        return Self(backend^, state^)

    @staticmethod
    def open(var backend: Self.B) raises OpsError -> Self:
        """A store over `backend` holding the operations state it holds (and the facts generations, over a backend that keeps
        them). Raises when the backend cannot read it."""
        var loaded = _load(backend)
        var facts = loaded.facts.copy()
        return Self(backend^, loaded.ops.copy()).with_facts(facts^)

    def with_marker(var self, var path: String) -> Self:
        """The file that lists the changes pending (`ops_pending.mojo`)."""
        self._marker = Optional[String](path^)
        return self^

    def with_record_window(var self, window: RecordWindow) -> Self:
        """The default and the longest approval window of an inventory record."""
        self._window = window
        return self^

    def record_window(self) -> RecordWindow:
        """The default and the longest approval window of an inventory record."""
        return self._window

    def with_unix(var self, var clock: UnixClock) -> Self:
        """The clock the audit lines are stamped by."""
        self._unix = clock^
        return self^

    def unix_now(self) -> UInt64:
        """The unix second the store's clock reads."""
        return self._unix.now()

    def with_facts(var self, var facts: Optional[Facts]) -> Self:
        """The facts generations a backend keeps, when it keeps them (`Generations.kept`)."""
        if facts:
            self._generations = Generations.kept(facts.take())
        return self^

    # ---- reads -----------------------------------------------------------------------------------

    def _who(self) -> UInt64:
        """A number for one change to take the writers' lock with."""
        self._cell[].mutex.lock()
        var who = self._cell[].next_who
        self._cell[].next_who += 1
        self._cell[].mutex.unlock()
        return who

    def state(self) -> OpsState:
        """A copy of the operations state in memory."""
        self._cell[].mutex.lock()
        var out = self._cell[].current.copy()
        self._cell[].mutex.unlock()
        return out^

    def _set_state(self, var state: OpsState):
        self._cell[].mutex.lock()
        self._cell[].current = state^
        self._cell[].mutex.unlock()

    def marks(self, service: String) -> ServiceOps:
        """The marks of `service`: the default for a service with none."""
        self._cell[].mutex.lock()
        var found = self._cell[].current.services.get(service)
        self._cell[].mutex.unlock()
        if found:
            return found.take()
        return ServiceOps()

    def facts_generation(self, node_id: String) -> UInt64:
        """The generation of the facts of the host `node_id`."""
        return self._generations.of(node_id)

    def health(self) -> Health:
        """Whether the backend takes writes."""
        return self._backend[].health()

    def claim_stage(self, claim: StageClaim) raises BackendError -> Bool:
        """The compare-and-set of a plan's stage on the backend (`ops.backend().claim_stage(..)`): whether this coordinator
        is the first to enter the stage. True outside a decision and over a backend one process owns."""
        return self._backend[].claim_stage(claim)

    def audit_page(self, query: Query) raises OpsError -> List[Logged]:
        """The page of the audit log `query` asks for."""
        try:
            return self._backend[].audit_page(query)
        except e:
            raise ops_of_backend(e^)

    def _audit_since(self, since: UInt64) raises OpsError -> List[AuditEntry]:
        var visit = _Collect(since)
        try:
            self._backend[].audit_each(visit)
        except e:
            raise ops_of_backend(e^)
        return visit.entries.copy()

    def audit_log(self) raises OpsError -> List[AuditEntry]:
        """Every entry of the audit the backend holds, oldest first."""
        return self._audit_since(0)

    def audit_after(self, since_seq: UInt64) raises OpsError -> List[AuditEntry]:
        """The entries of the audit numbered past `since_seq`."""
        return self._audit_since(since_seq)

    def audit_pruned_before(self) raises OpsError -> Optional[UInt64]:
        """The time of the oldest audit line still held, when older ones were deleted by a retention."""
        try:
            return self._backend[].audit_pruned_before()
        except e:
            raise ops_of_backend(e^)

    def refresh(self):
        """Reads the operations state again when the backend's rows moved on since memory's copy was read. A store with a
        change pending keeps its memory (the change's commit reads it again); a store whose writers' lock is held is not
        waited for."""
        var taken = self._writing.try_hold(self._who())
        if not taken:
            return
        if not pending_changes(self._cell):
            try:
                var fresh = self._backend[].reload(Part.OPS)
                if fresh.ops:
                    var taken = fresh.ops.take()
                    self._set_state(taken.state.copy())
                    self._generations.replace(taken.facts.copy())
            except e:
                warn["the operations state could not be read again", "hostkeeper_coordinator_store.ops"](
                    Field("why", ArgStr(String(e)))
                )
        taken.value().release()

    # ---- a change --------------------------------------------------------------------------------

    def interleave(self, var rival: OpsState):
        """At the start of the next change, under the writers' lock, memory is replaced by `rival` (a rival writer's change);
        applied once."""
        self._cell[].mutex.lock()
        self._cell[].rival = Optional[OpsState](rival^)
        self._cell[].mutex.unlock()

    def _interleaved(self):
        self._cell[].mutex.lock()
        if self._cell[].rival:
            self._cell[].current = self._cell[].rival.take()
        self._cell[].mutex.unlock()

    def _begin(self, scope: Scope) raises OpsError -> Edit[Self.B.Txn]:
        try:
            return self._backend[].begin(scope)
        except e:
            raise ops_of_backend(e^)

    def _install(self, mut edit: Edit[Self.B.Txn]):
        """Takes the operations state and the facts generations `edit` read afresh into memory."""
        var fresh = edit.take_ops()
        if fresh:
            var taken = fresh.take()
            self._set_state(taken.state.copy())
            self._generations.replace(taken.facts.copy())

    def _opened(self, with_desired: Bool) raises OpsError -> Edit[Self.B.Txn]:
        """The edit a storage-first change is made in, of the operations state, and of the desired state too when
        `with_desired`: begun under the writers' lock, with what is pending committed first, in an edit of its own, when the
        edit holds a transaction."""
        var scope = Scope.DESIRED_AND_OPS if with_desired else Scope.OPS
        var edit = self._begin(scope)
        if not edit.holds() or not pending_changes(self._cell):
            return edit^
        _ = edit^
        self._flush()
        return self._begin(scope)

    def open_change(self, write: Write) raises OpsError -> OpenChange[Self.B]:
        """Begins a change in the order `write` says, under the writers' lock: a storage-first change begins its edit (with
        what is pending committed first) and takes the rows it read afresh; a memory-first change begins one when nothing is
        pending (and is made on memory, pending, when none can be begun). Raises when a storage-first change cannot begin;
        the lock is let go."""
        if write.memory_first():
            return self._open_held()
        var taken = self._writing.hold(self._who())
        self._interleaved()
        var edit = self._opened(False)
        self._install(edit)
        var change = OpenChange[Self.B](self.state(), taken^, True)
        change._edit = Optional[Edit[Self.B.Txn]](edit^)
        return change^

    def _open_held(self) -> OpenChange[Self.B]:
        """A memory-first change: with nothing pending made in an edit, on the state as the backend holds it; otherwise, and
        when no edit can be begun, on memory, to be committed with what is pending."""
        var taken = self._writing.hold(self._who())
        self._interleaved()
        var edit = Optional[Edit[Self.B.Txn]]()
        var failed = Optional[BackendError]()
        if not pending_changes(self._cell):
            try:
                var begun = self._backend[].begin(Scope.OPS)
                self._install(begun)
                edit = Optional[Edit[Self.B.Txn]](begun^)
            except e:
                failed = Optional[BackendError](e^)
        var change = OpenChange[Self.B](self.state(), taken^, False)
        change._edit = edit^
        change._begin_error = failed^
        return change^

    def open_change_staged(self, var staged: Staged[Self.B]) raises OpsError -> OpenChange[Self.B]:
        """Begins a storage-first change of the operations state and the desired state `staged`, which moves into the change.
        When the edit read the desired rows afresh (the desired state was staged on an older copy) memory takes them and the
        operations state the edit read, nothing changes, both locks are let go, and `DESIRED_CHANGED` is raised."""
        var taken = self._writing.hold(self._who())
        self._interleaved()
        var edit = self._opened(True)
        var fresh = edit.take_desired()
        if fresh:
            staged.stale(fresh.take())
            self._install(edit)
            raise OpsError.desired_changed()
        self._install(edit)
        var change = OpenChange[Self.B](self.state(), taken^, True)
        change._edit = Optional[Edit[Self.B.Txn]](edit^)
        change._staged = Optional[Staged[Self.B]](staged^)
        return change^

    def abandon(self, var open: OpenChange[Self.B]):
        """The change is not made: nothing changes, and the lock (and the staged desired state's) is let go."""
        if open._guard:
            open._guard.value().release()
        if open._staged:
            open._staged.value().release_lock()

    def land(self, var open: OpenChange[Self.B], var entry: AuditEntry) raises OpsError -> AuditEntry:
        """Commits the change `open` with the one entry `entry`: the entry as numbered."""
        var entries = List[AuditEntry]()
        entries.append(entry^)
        var landed = self.land_many(open^, entries^)
        return landed[0].copy()

    def land_many(
        self, var open: OpenChange[Self.B], var entries: List[AuditEntry]
    ) raises OpsError -> List[AuditEntry]:
        """Commits the change `open` with its entries, numbered in order, as one commit: the entries as numbered. A
        storage-first change is in memory only once it is committed; a memory-first one is in memory first and, when its
        commit fails, stays pending and the failure is raised, unless only its audit line failed (`AUDIT_UNAVAILABLE`), when
        it is answered as made."""
        if open._storage_first:
            return self._land_stored(open^, entries^)
        var committed = self._land_held(open^, entries)
        if committed and committed.value().kind != OpsError.AUDIT_UNAVAILABLE:
            raise committed.take()
        return entries^

    def land_staged(
        self, var open: OpenChange[Self.B], var entries: List[AuditEntry]
    ) raises OpsError -> List[AuditEntry]:
        """Commits the change `open` begun with `open_change_staged`: the desired state and the operations state with their
        entries as ONE commit; on success both memories take their parts and both locks are let go, on a failure neither
        does."""
        return self._land_stored(open^, entries^)

    def _land_stored(
        self, var open: OpenChange[Self.B], var entries: List[AuditEntry]
    ) raises OpsError -> List[AuditEntry]:
        var next = open.state.copy()
        var before = open._before.copy()
        var taken = open._take_guard()
        var staged = open._take_staged()
        var held = open._take_edit()
        var tx = held.take()
        if not tx.holds():
            self._flush()
        var lines = self._numbered(next, entries, tx.next_seq())
        var commit = Commit()
        commit.ops = Optional[Pair[OpsState]](Pair[OpsState](before^, next.copy()))
        commit.audit = lines^
        if staged and staged.value().part_changed():
            commit.desired = Optional[Pair[DesiredHeld]](
                Pair[DesiredHeld](staged.value().before.copy(), staged.value().after.copy())
            )
        var via = Via[Self.B](self._backend.copy())
        try:
            tx^.commit_or(commit, via)
        except e:
            raise ops_of_backend(e^)
        self._set_state(next^)
        self._generations.raise_for(entries)
        if staged:
            var done = staged.take()
            done^.finish()
        for entry in entries:
            announce(entry)
        taken.release()
        return entries^

    def _land_held(self, var open: OpenChange[Self.B], mut entries: List[AuditEntry]) -> Optional[OpsError]:
        """A memory-first change: in memory, then held pending under the marker and committed. Answers how the commit went;
        a commit that failed leaves the change pending."""
        var next = open.state.copy()
        var before = open._before.copy()
        var taken = open._take_guard()
        var tx = open._take_edit()
        var failed = open._take_failure()
        var first = Optional[UInt64]()
        if tx:
            first = tx.value().next_seq()
        var lines = self._numbered(next, entries, first)
        self._set_state(next^)
        for entry in entries:
            announce(entry)
        hold(self._cell, self._marker, self._backend[].epoch(), before^, lines^)
        var committed = Optional[OpsError]()
        if tx:
            try:
                self._commit_pending(tx.take())
            except e:
                committed = Optional[OpsError](e^)
        elif failed:
            committed = Optional[OpsError](ops_of_backend(failed.take()))
        else:
            try:
                self._flush()
            except e:
                committed = Optional[OpsError](e^)
        if committed:
            error[
                "a change stands in memory and is not yet written: its commit is tried again at every heartbeat and "
                "before the next change",
                "hostkeeper_coordinator_store.ops",
            ](Field("alert", ArgStr(String("halt"))), Field("why", ArgStr(String(committed.value()))))
        taken.release()
        return committed^

    def escape(self, var entry: AuditEntry) -> AuditEntry:
        """An entry that changes no state, made in memory first and never refused: the operator's abort. It stands pending
        when its commit fails."""
        var open = self._open_held()
        var entries = List[AuditEntry]()
        entries.append(entry^)
        _ = self._land_held(open^, entries)
        return entries[0].copy()

    def _numbered(
        self, mut next: OpsState, mut entries: List[AuditEntry], first: Optional[UInt64]
    ) -> List[AuditLine]:
        """Numbers `entries` from `first`, the audit counter's number, or, over a backend that has none, on from the newest
        number in memory or in storage; puts them in the ring of `next` (cut to the newest `AUDIT_RING`), and answers their
        audit lines, stamped now."""
        var seq: UInt64
        if first:
            seq = first.value() - 1 if first.value() > 0 else 0
        else:
            var ringed = UInt64(0)
            if len(next.audit) > 0:
                ringed = next.audit[len(next.audit) - 1].seq
            seq = self._backend[].last_seq()
            if ringed > seq:
                seq = ringed
        for i in range(len(entries)):
            seq += 1
            entries[i].seq = seq
            next.audit.append(entries[i].copy())
        var surplus = len(next.audit) - AUDIT_RING
        if surplus > 0:
            var kept = List[AuditEntry]()
            for i in range(surplus, len(next.audit)):
                kept.append(next.audit[i].copy())
            next.audit = kept^
        var at = self._unix.now()
        var lines = List[AuditLine]()
        for i in range(len(entries)):
            lines.append(AuditLine.of(entries[i], at))
        return lines^

    # ---- the audit-only line ---------------------------------------------------------------------

    def append_audit_only[
        A: AuditBy
    ](
        self, action: AuditOnly, by: A, node_id: Optional[String], reason: Optional[String]
    ) raises OpsError -> AuditEntry:
        """Appends a numbered audit line that changes no operations state (the console's): it takes the next audit number,
        waits for what is pending (and is refused when that fails, as a storage-first change is), and leaves the state, the
        ring and the facts generations as they are. Whatever keeps the line out is `AUDIT_UNAVAILABLE`."""
        var taken = self._writing.hold(self._who())
        try:
            self._flush()
        except e:
            raise _unavailable(e^)
        var entry = AuditEntry.of(by, String(action.as_str()))
        entry.node_id = node_id.copy()
        entry.reason = reason.copy()
        var edit: Edit[Self.B.Txn]
        try:
            edit = self._begin(Scope.AUDIT)
        except e:
            raise _unavailable(e^)
        var ringed = UInt64(0)
        var current = self.state()
        if len(current.audit) > 0:
            ringed = current.audit[len(current.audit) - 1].seq
        var next = edit.next_seq()
        if next:
            entry.seq = next.value()
        else:
            var last = self._backend[].last_seq()
            entry.seq = (last if last > ringed else ringed) + 1
        var commit = Commit()
        commit.audit.append(AuditLine.of(entry, self._unix.now()))
        var via = Via[Self.B](self._backend.copy())
        try:
            edit^.commit_or(commit, via)
        except e:
            raise _unavailable(ops_of_backend(e^))
        announce(entry)
        taken.release()
        return entry^

    # ---- the changes pending ---------------------------------------------------------------------

    def halt_unwritten(self) -> Bool:
        """Whether a change is pending, or the marker is not yet removed."""
        return halt_unwritten(self._cell)

    def unwritten_logged_at(self) -> Optional[UInt64]:
        """The second a failure to commit what is pending was last logged at; none once a commit has landed (the Rust
        `Pending.logged`, which the tests of the port read in place of the log line)."""
        self._cell[].mutex.lock()
        var logged = self._cell[].logged
        self._cell[].mutex.unlock()
        return logged

    def _flush(self) raises OpsError:
        """Commits what is pending, in an edit of its own; with nothing pending, removes the marker."""
        if not pending_changes(self._cell):
            unmark(self._cell, self._marker)
            return
        var edit = self._begin(Scope.OPS)
        self._commit_pending(edit^)

    def _commit_pending(self, var edit: Edit[Self.B.Txn]) raises OpsError:
        """Commits what is pending through `edit`: the state as last committed to the state in memory, with the audit lines
        not yet committed. A commit whose lines alone are refused commits the state without them, and the lines stay
        pending."""
        if pending_changes(self._cell):
            renumber(self._cell, edit.next_seq())
            var current = self.state()
            self._cell[].mutex.lock()
            var had_base = Bool(self._cell[].base)
            var base = current.copy()
            if self._cell[].base:
                base = self._cell[].base.value().copy()
            var lines = self._cell[].lines.copy()
            self._cell[].mutex.unlock()
            var commit = Commit()
            commit.ops = Optional[Pair[OpsState]](Pair[OpsState](base.copy(), current.copy()))
            commit.audit = lines^
            var via = Via[Self.B](self._backend.copy())
            var failed = Optional[OpsError]()
            try:
                edit^.commit_or(commit, via)
            except e:
                failed = Optional[OpsError](ops_of_backend(e^))
            if failed:
                if failed.value().kind == OpsError.AUDIT_UNAVAILABLE:
                    # Only the lines failed: the state is committed without them, as a raise always was over files, and the
                    # lines stay pending until they land.
                    var alone = Commit()
                    alone.ops = Optional[Pair[OpsState]](Pair[OpsState](base^, current^))
                    if had_base:
                        var landed = True
                        try:
                            self._backend[].commit(alone)
                        except:
                            landed = False
                        if landed:
                            self._cell[].mutex.lock()
                            self._cell[].base = Optional[OpsState]()
                            self._cell[].mutex.unlock()
                raise failed.take()
            self._cell[].mutex.lock()
            self._cell[].base = Optional[OpsState]()
            self._cell[].lines = List[AuditLine]()
            self._cell[].logged = Optional[UInt64]()
            self._cell[].mutex.unlock()
        unmark(self._cell, self._marker)

    def retry_unwritten(self, now: UInt64):
        """Tries one commit of what is pending (at every heartbeat): the marker is written again first, and a failure is
        logged at most once every `UNWRITTEN_LOG_EVERY` seconds."""
        if not halt_unwritten(self._cell):
            return
        var taken = self._writing.hold(self._who())
        if pending_changes(self._cell):
            mark(self._cell, self._marker, self._backend[].epoch())
        var failed = Optional[OpsError]()
        try:
            self._flush()
        except e:
            failed = Optional[OpsError](e^)
        if not failed:
            warn["a change that could not be written is written now", "hostkeeper_coordinator_store.ops"](
                Field("alert", ArgStr(String("halt")))
            )
        else:
            self._cell[].mutex.lock()
            var logged = self._cell[].logged
            var due = not logged or (now >= logged.value() and now - logged.value() >= UNWRITTEN_LOG_EVERY)
            if due:
                self._cell[].logged = Optional[UInt64](now)
            self._cell[].mutex.unlock()
            if due:
                error[
                    "a change is still not written: it stands in memory, and its commit is tried at every heartbeat",
                    "hostkeeper_coordinator_store.ops",
                ](Field("alert", ArgStr(String("halt"))), Field("why", ArgStr(String(failed.value()))))
        taken.release()

    # ---- the decision's seams --------------------------------------------------------------------

    def hold_writers(self, who: UInt64) -> Writing:
        """The writers' lock taken for `who`, which the decision that holds it chose."""
        return self._writing.hold(who)

    def take_decided(self, var state: OpsState, var facts: Facts):
        """Memory takes the state and the facts generations a decision read afresh."""
        self._set_state(state^)
        self._generations.replace(facts^)

    def checkpoint(self) -> Checkpoint:
        """A copy of the state in memory and of the facts generations, for a decision to put back."""
        return Checkpoint(self.state(), self._generations.copied())

    def rewind(self, var checkpoint: Checkpoint):
        """Memory takes `checkpoint` back, nothing is pending, and the marker is removed: a decision that did not land."""
        self._set_state(checkpoint.state.copy())
        self._generations.replace(checkpoint.facts.copy())
        self._cell[].mutex.lock()
        self._cell[].base = Optional[OpsState]()
        self._cell[].lines = List[AuditLine]()
        self._cell[].mutex.unlock()
        unmark(self._cell, self._marker)

    # ---- the backend's own calls the heartbeat makes -----------------------------------------------

    def keep_beat(self, beat: HostBeat):
        """Keeps a host's heartbeat in the fleet's rows, as the backend does (a no-op for a store one process owns)."""
        self._backend[].keep_beat(beat)

    def decide(self) raises BackendError -> Opened[Self.B.Deciding]:
        """Opens the decision of a heartbeat, as the backend does."""
        return self._backend[].decide()

    def stale(self) -> List[Part]:
        """The parts whose rows another coordinator changed since this one's copy was read."""
        return self._backend[].stale()

    def revive(self):
        """Asks the backend to make a lost link again."""
        self._backend[].revive()

    def take_landings(self) -> List[Landing]:
        """The commits of unknown outcome the backend has settled since the last call."""
        return self._backend[].take_landings()


def _load[B: Backend](backend: B) raises OpsError -> Loaded:
    try:
        return backend.load()
    except e:
        raise ops_of_backend(e^)


def ops_on_fake(fake: Fake, var state: OpsState) -> OpsStore[Fake]:
    """A store over `fake`, which is expected to hold `state` as committed (`OpsStore::on_fake`)."""
    return OpsStore[Fake].over(fake.copy(), state^)


def volatile_ops() -> OpsStore[Fake]:
    """A store that keeps nothing: a fake backend and the default state (`OpsStore::volatile`)."""
    return OpsStore[Fake].over(Fake(), OpsState())
