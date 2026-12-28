# =============================================================================
# pg_edit.mojo -- an edit as one transaction on a writing session: the locks, the parts read afresh, the commit.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/edit.rs (docs/design/coordinator-multi-instance.md, sections
# 5.2 and 6), the Postgres side of `Edit` (`edit.mojo`): `begin` leases a writer of the pool for the edit and opens the
# transaction on it, which holds it while the caller makes its change:
#
# 1. the row of `tx_ledger`, first, as every transaction's (`writer.mojo`);
# 2. the locks of the edit's `Scope` in the one global order (`Scope.locks`): the gate, when a part a decision reads is among
#    its parts (an operator's edit queues for it; a heartbeat's asks with `SKIP LOCKED` and is refused at once when it is
#    held or asked for), then each part's row of `state_versions` in `Part`'s order, then the row of `audit_counter` when it
#    writes audit lines. Each waits at most `--operator-gate-wait-ms`, and a wait that runs out refuses the edit, its session
#    kept;
# 3. each part whose version is not the one this coordinator's copy carries, read afresh under its lock (no writer of it can
#    commit meanwhile), and handed to the caller with the number the counter gives its first audit line;
# 4. the caller makes its change on its memory, with the fresh parts taken into it, and gives the change to `PgOpen.commit`:
#    the rows that differ and the audit lines are written, the version of each part it wrote and the counter past the last
#    line moved on, and the transaction committed. A caller that drops the edit instead rolls it back.
#
# The counter's row is locked from the start of the edit to its commit, so the audit numbers follow the commits and a
# rollback leaves no gap; it is the last lock taken, so no transaction waits for another's gate or part while holding it.
#
# Differences from the Rust code:
# - No thread of the edit: the edit holds the writer's lease and the open transaction (`Tx`), and its calls run jobs on the
#   leased writer inline (`_OpenJob`, `_CommitJob`, `_AbandonJob`). Dropping the edit before its commit rolls the
#   transaction back (`PgOpen.__deinit__`, Rust's closed channel).
# - `begin` opens the store's own edit; joining a heartbeat's open decision is `decide.mojo`'s `begin_in`.
# - The `BTreeMap<Part, i64>` of the versions read and of the versions written are lists in `Part` order, and the
#   `BTreeSet<Part>` of the parts written is a bit mask in `Part` order.
# - The commit's `Owned` change is kept in the core under a token that the writer hands back to a revival (`store_core.mojo`).
# =============================================================================

from std.memory import ArcPointer

from db_postgres.wire.pg_types import PgValue

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.at import int_of
from hostkeeper_coordinator_store.commit import Commit, Owned
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.edit import (
    Edit,
    Fresh,
    Lock,
    OpenEdit,
    Part,
    Scope,
    Wait,
    all_parts,
)
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.link import State
from hostkeeper_coordinator_store.on_writer import STOPPED_TEXT
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.parts import AUDIT_ONLY, Raw, Versions, raw, unwritten
from hostkeeper_coordinator_store.pg_error import Fail, describe, waited_out
from hostkeeper_coordinator_store.pool import Lease, WriterJob
from hostkeeper_coordinator_store.postgres_audit import audit_insert
from hostkeeper_coordinator_store.queue_seq import stamped, stamps
from hostkeeper_coordinator_store.rows import Stmt, Tables, changes
from hostkeeper_coordinator_store.rows_small import (
    ACCOUNTS_TABLES,
    LAYOUT_TABLES,
    accounts_rows,
    layout_rows,
)
from hostkeeper_coordinator_store.session import int8_at, text_at
from hostkeeper_coordinator_store.state_desired import (
    DESIRED_TABLES,
    VERDICTS_TABLES,
    desired_rows,
    verdicts_rows,
)
from hostkeeper_coordinator_store.state_ops_rows import ops_rows, ops_tables
from hostkeeper_coordinator_store.store_core import Core, keep_change, reserve, take_owned
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld
from hostkeeper_coordinator_store.writer import Tx, Writer as StoreWriter
from hostkeeper_coordinator_store.writer_types import Halt, LOST_TEXT, WriteFail

comptime BUSY: StaticString = "the rollout gate is held: the next heartbeat writes again"
"""What a heartbeat's edit is refused with when the gate is held or asked for."""

comptime ABANDONED: StaticString = "the edit was dropped before its commit"
"""What an edit is refused with when its caller dropped it."""

comptime STATEMENT_MARGIN_MS: Int = 1000
"""How much longer than the wait for a lock a statement of the lock phase may run, so that the lock's own timeout, not the
statement's, ends a wait that runs out."""


# =============================================================================
# What an edit reads under its locks.
# =============================================================================


struct ReadPart(Copyable, Equatable, Movable, Writable):
    """The version of a part as read under its lock, and whether this coordinator's copy of it was older."""

    var part: Part
    var version: Int64
    var stale: Bool

    def __init__(out self, part: Part, version: Int64, stale: Bool):
        self.part = part
        self.version = version
        self.stale = stale

    def __eq__(self, other: Self) -> Bool:
        return self.part == other.part and self.version == other.version and self.stale == other.stale

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("(", self.part, ", ", self.version, ", ", self.stale, ")")


struct Opening(Copyable, Movable):
    """What an edit, or a heartbeat's decision, read under its locks."""

    var fresh: Fresh
    var read: List[ReadPart]
    """The version of each part locked, in `Part` order."""
    var next_seq: Optional[UInt64]
    """The number the counter gives the first audit line, when the edit locks the counter."""

    def __init__(out self, var fresh: Fresh, var read: List[ReadPart], next_seq: Optional[UInt64]):
        self.fresh = fresh^
        self.read = read^
        self.next_seq = next_seq


def _take_gate(mut tx: Tx, wait: Wait) raises Halt -> Bool:
    """Takes the gate as `wait` says: true when it is held now, false when a heartbeat found it held or asked for."""
    if wait == Wait.BEAT:
        var rows = tx.query_opt("SELECT 1 FROM rollout_gate WHERE id = 1 FOR UPDATE SKIP LOCKED", List[PgValue]())
        return rows.__len__() == 1
    _ = tx.query_one("SELECT 1 FROM rollout_gate WHERE id = 1 FOR UPDATE", List[PgValue]())
    return True


def _absorb(mut fresh: Fresh, var part: Fresh):
    """`part`, read afresh alone, laid into `fresh`."""
    if part.desired:
        fresh.desired = part.desired.copy()
    if part.ops:
        fresh.ops = part.ops.copy()
    if part.accounts:
        fresh.accounts = part.accounts.copy()
    if part.layout:
        fresh.layout = part.layout.copy()
    if part.verdicts:
        fresh.verdicts = part.verdicts.copy()


def _lock_refused(halt: Halt, wait_ms: Int) -> Halt:
    """A wait for a lock that ran out refuses the edit, its session kept; any other failure is the statement's."""
    if halt.kind == Halt.PG and waited_out(halt.fail.text):
        return Halt.refuse(
            String("the rollout gate or a part of the state was not free within ")
            + String(wait_ms)
            + " ms (--operator-gate-wait-ms): "
            + describe(halt.fail.text)
        )
    return halt.copy()


def _take_lock(
    mut tx: Tx, lock: Lock, wait: Wait, mut versions: List[ReadPart], mut next_seq: Optional[UInt64]
) raises Halt -> Bool:
    """Takes one lock; false when a heartbeat found the gate held."""
    if lock.kind == Lock.GATE:
        return _take_gate(tx, wait)
    if lock.kind == Lock.PART:
        var params = List[PgValue]()
        params.append(PgValue.text(String(lock.part.name())))
        var rows = tx.query_one("SELECT version FROM state_versions WHERE part = $1 FOR UPDATE", params^)
        var version: Int64
        try:
            version = int8_at(rows, 0, 0)
        except fail:
            raise Halt.pg(fail)
        for seen in versions:
            if seen.part == lock.part:
                return False
        versions.append(ReadPart(lock.part, version, False))
        return True
    var rows = tx.query_one("SELECT next FROM audit_counter WHERE id = 1 FOR UPDATE", List[PgValue]())
    try:
        var next = int8_at(rows, 0, 0)
        if next >= 0:
            next_seq = Optional[UInt64](UInt64(next))
    except fail:
        raise Halt.pg(fail)
    return True


def _quoted(setting: String) -> String:
    """The text of a setting the server answered, for a string literal."""
    return setting.replace("'", "''")


def open(mut tx: Tx, scope: Scope, known: Versions, wait_ms: Int) raises Halt -> Opening:
    """Takes the locks of `scope` in their order, each waiting at most `wait_ms`, and reads afresh each part whose version
    is not the one in `known`.

    Raises `Halt`: a lock was not free in time, or (a heartbeat's edit) the gate is held (`BUSY`); a statement failed; a
    part holds what this build refuses."""
    var params = List[PgValue]()
    params.append(PgValue.text(String(wait_ms) + "ms"))
    params.append(PgValue.text(String(wait_ms + STATEMENT_MARGIN_MS) + "ms"))
    # The session's own waits are put back after the locks: the session sets them with `SET` (komira's session limits), so
    # `SET LOCAL ... TO DEFAULT` would put back the server's (no wait bound) and leave every later statement of the edit
    # waiting for ever.
    var before = tx.query_one(
        "WITH old AS MATERIALIZED (SELECT current_setting('lock_timeout') AS lock_was, current_setting('statement_timeout')"
        " AS run_was) SELECT lock_was, run_was, set_config('lock_timeout', $1, true), set_config('statement_timeout', $2,"
        " true) FROM old",
        params^,
    )
    var lock_before: String
    var run_before: String
    try:
        lock_before = text_at(before, 0, 0)
        run_before = text_at(before, 0, 1)
    except fail:
        raise Halt.pg(fail)
    var versions = List[ReadPart]()
    var next_seq = Optional[UInt64]()
    for lock in scope.locks():
        var held: Bool
        try:
            held = _take_lock(tx, lock, scope.wait, versions, next_seq)
        except halt:
            raise _lock_refused(halt, wait_ms)
        if not held:
            raise Halt.refuse(String(BUSY))
    tx.batch(
        "SELECT set_config('lock_timeout', '"
        + _quoted(lock_before)
        + "', true); SELECT set_config('statement_timeout', '"
        + _quoted(run_before)
        + "', true)"
    )
    var fresh = Fresh()
    var read = List[ReadPart]()
    for entry in versions:
        var stale = known.get(entry.part)
        var is_stale = not stale or stale.value() != entry.version
        if is_stale:
            var rows: Raw
            try:
                rows = raw(tx.session, entry.part)
            except fail:
                raise Halt.pg(fail)
            var part: Fresh
            try:
                part = rows.fresh()
            except e:
                raise Halt.refuse(String(e))
            _absorb(fresh, part^)
        read.append(ReadPart(entry.part, entry.version, is_stale))
    return Opening(fresh^, read^, next_seq)


# =============================================================================
# What an edit writes.
# =============================================================================


struct Bumped(Copyable, Movable):
    """The version a part moved on to."""

    var part: Part
    var version: Int64

    def __init__(out self, part: Part, version: Int64):
        self.part = part
        self.version = version


def has_part(mask: UInt8, part: Part) -> Bool:
    """Whether the bit of `part` is in `mask`."""
    return (mask >> UInt8(part.index)) & 1 == 1


def settle(mut tx: Tx, bumps: UInt8, next: Optional[Int64]) raises Halt -> List[Bumped]:
    """Moves on the version of each part of `bumps`, and the counter to `next` when there is one."""
    var bumped = List[Bumped]()
    for part in all_parts():
        if not has_part(bumps, part):
            continue
        var params = List[PgValue]()
        params.append(PgValue.text(String(part.name())))
        var rows = tx.query_one(
            "UPDATE state_versions SET version = version + 1 WHERE part = $1 RETURNING version", params^
        )
        try:
            bumped.append(Bumped(part, int8_at(rows, 0, 0)))
        except fail:
            raise Halt.pg(fail)
    if next:
        var params = List[PgValue]()
        params.append(PgValue.int8(next.value()))
        _ = tx.execute("UPDATE audit_counter SET next = $1 WHERE id = 1", params^)
    return bumped^


def _write(mut tx: Tx, statements: List[Stmt], bumps: UInt8, next: Optional[Int64]) raises Halt -> List[Bumped]:
    """The statements, then the versions and the counter."""
    for statement in statements:
        _ = tx.execute(statement.sql, statement.params)
    return settle(tx, bumps, next)


def facts_raises(action: String) -> Bool:
    """Whether an audit entry of `action` changes what a host's facts say (`facts::raises`): a change of a host's labels,
    an approval, a replacement, an automatic approval, a move."""
    return (
        action == "set_labels"
        or action == "enroll_approve"
        or action == "enroll_replace"
        or action == "enrollment.auto_approved"
        or action == "host_move"
    )


def _audit_only(action: String) -> Bool:
    for only in AUDIT_ONLY():
        if only == action:
            return True
    return False


struct Planned(Copyable, Movable):
    """The statements of a change and the parts whose rows they write."""

    var statements: List[Stmt]
    var bumps: UInt8
    """The parts whose version moves on, a bit of each in `Part` order."""

    def __init__(out self, var statements: List[Stmt], bumps: UInt8):
        self.statements = statements^
        self.bumps = bumps


def _desired_rows(held: DesiredHeld) raises BackendError -> Tables:
    try:
        return desired_rows(held)
    except e:
        raise BackendError.of_desired(e)


def _ops_rows(state: OpsState) raises BackendError -> Tables:
    try:
        return ops_rows(state)
    except e:
        raise BackendError.of_desired(e)


def _append_all(mut into: List[Stmt], more: List[Stmt]):
    for one in more:
        into.append(one.copy())


def plan(change: Commit, scope: Scope) raises BackendError -> Planned:
    """The statements of `change` and the parts whose rows they write: each part's rows that differ, in the order of a
    commit's, then its audit lines, each line that changes a host's facts raising the host's facts generation to its
    number. A line in the ring of changes (one that is not audit-only) is a write of the ops part.

    Raises `BackendError`: a state this build cannot write as rows, or a part written that `scope` does not hold."""
    var statements = List[Stmt]()
    var bumps = UInt8(0)
    if change.desired:
        ref pair = change.desired.value()
        var written = changes(DESIRED_TABLES(), _desired_rows(pair.before), _desired_rows(pair.after))
        _append_all(written, stamps(pair.before, pair.after))
        if len(written) > 0:
            bumps |= UInt8(1) << UInt8(Part.DESIRED.index)
            _append_all(statements, written)
    if change.ops:
        ref pair = change.ops.value()
        var written = changes(ops_tables(), _ops_rows(pair.before), _ops_rows(pair.after))
        if len(written) > 0:
            bumps |= UInt8(1) << UInt8(Part.OPS.index)
            _append_all(statements, written)
    if change.verdicts:
        ref pair = change.verdicts.value()
        var written = changes(VERDICTS_TABLES(), verdicts_rows(pair.before), verdicts_rows(pair.after))
        if len(written) > 0:
            bumps |= UInt8(1) << UInt8(Part.VERDICTS.index)
            _append_all(statements, written)
    if change.accounts:
        ref pair = change.accounts.value()
        var written = changes(ACCOUNTS_TABLES(), accounts_rows(pair.before), accounts_rows(pair.after))
        if len(written) > 0:
            bumps |= UInt8(1) << UInt8(Part.ACCOUNTS.index)
            _append_all(statements, written)
    if change.layout:
        ref pair = change.layout.value()
        var written = changes(LAYOUT_TABLES(), layout_rows(pair.before), layout_rows(pair.after))
        if len(written) > 0:
            bumps |= UInt8(1) << UInt8(Part.LAYOUT.index)
            _append_all(statements, written)
    for line in change.audit:
        try:
            statements.append(audit_insert(line))
        except e:
            raise BackendError.of_desired(e)
        if not _audit_only(line.action):
            bumps |= UInt8(1) << UInt8(Part.OPS.index)
        if line.detail.node_id and facts_raises(line.action):
            var params = List[PgValue]()
            params.append(PgValue.text(line.detail.node_id.value()))
            try:
                params.append(PgValue.int8(int_of(line.seq)))
            except e:
                raise BackendError.of_desired(e)
            statements.append(
                Stmt(
                    String(
                        "UPDATE enrollment_hosts SET facts_generation = GREATEST(coalesce(facts_generation, 0), $2) "
                        "WHERE host_id = $1"
                    ),
                    params^,
                )
            )
    for part in all_parts():
        if has_part(bumps, part) and not has_part(scope.mask, part):
            raise unwritten(
                String("the change writes the part ") + String(part.name()) + " its edit does not hold"
            )
    return Planned(statements^, bumps)


# =============================================================================
# The jobs an edit runs on its writer.
# =============================================================================


struct _OpenJob(WriterJob):
    """Begins the transaction on the leased writer and opens the edit in it."""

    var scope: Scope
    var known: Versions
    var wait_ms: Int
    var tx: Optional[Tx]
    var opening: Optional[Opening]
    var fail: Optional[WriteFail]

    def __init__(out self, scope: Scope, var known: Versions, wait_ms: Int):
        self.scope = scope
        self.known = known^
        self.wait_ms = wait_ms
        self.tx = Optional[Tx]()
        self.opening = Optional[Opening]()
        self.fail = Optional[WriteFail]()

    def run(mut self, mut writer: StoreWriter):
        var tx: Tx
        try:
            tx = writer.begin()
        except fail:
            self.fail = Optional[WriteFail](fail^)
            return
        var opening: Opening
        try:
            opening = open(tx, self.scope, self.known, self.wait_ms)
        except halt:
            self.fail = Optional[WriteFail](writer.halted(tx^, halt))
            return
        self.opening = Optional[Opening](opening^)
        self.tx = Optional[Tx](tx^)


struct _CommitJob(WriterJob):
    """Writes the planned change in the open transaction and commits it."""

    var statements: List[Stmt]
    var bumps: UInt8
    var next: Optional[Int64]
    var token: UInt64
    var tx: Optional[Tx]
    var bumped: List[Bumped]
    var fail: Optional[WriteFail]

    def __init__(
        out self, var statements: List[Stmt], bumps: UInt8, next: Optional[Int64], token: UInt64, var tx: Optional[Tx]
    ):
        self.statements = statements^
        self.bumps = bumps
        self.next = next
        self.token = token
        self.tx = tx^
        self.bumped = List[Bumped]()
        self.fail = Optional[WriteFail]()

    def run(mut self, mut writer: StoreWriter):
        var tx = self.tx.take()
        try:
            self.bumped = _write(tx, self.statements, self.bumps, self.next)
        except halt:
            self.fail = Optional[WriteFail](writer.halted(tx^, halt))
            return
        try:
            writer.commit(tx^, Optional[UInt64](self.token))
        except fail:
            self.fail = Optional[WriteFail](fail^)


struct _AbandonJob(WriterJob):
    """Rolls back the transaction of an edit that was dropped before its commit."""

    var tx: Optional[Tx]

    def __init__(out self, var tx: Optional[Tx]):
        self.tx = tx^

    def run(mut self, mut writer: StoreWriter):
        var tx = self.tx.take()
        _ = writer.halted(tx^, Halt.refuse(String(ABANDONED)))


# =============================================================================
# The open edit.
# =============================================================================


struct PgOpen(OpenEdit):
    """An edit's transaction, open on a writer of the pool until it is committed or dropped."""

    var _core: ArcPointer[Core]
    var _lease: Optional[Lease]
    var _tx: Optional[Tx]
    var _scope: Scope
    var _read: List[ReadPart]
    var _taken: List[Part]

    def __init__(
        out self, var core: ArcPointer[Core], var lease: Lease, var tx: Tx, scope: Scope, var read: List[ReadPart]
    ):
        self._core = core^
        self._lease = Optional[Lease](lease^)
        self._tx = Optional[Tx](tx^)
        self._scope = scope
        self._read = read^
        self._taken = List[Part]()

    def __deinit__(deinit self):
        """A caller that drops the edit instead of committing it rolls the transaction back."""
        if self._tx and self._lease:
            var job = _AbandonJob(self._tx^)
            self._lease.value().run(job)

    def taken(mut self, part: Part):
        """Records that the caller took `part`, read afresh, into memory: its copy now carries the version read under the
        lock."""
        for entry in self._read:
            if entry.part == part:
                self._core[].known.set(part, entry.version)
                self._taken.append(part)

    def commit(var self, change: Commit) raises BackendError:
        """Commits `change` in the edit's transaction, its audit lines numbered from the counter's number. Each part it
        wrote whose copy the caller holds as read under the lock carries the new version once it landed; a copy older
        than the rows and not taken still carries its old one, and a part of a commit whose outcome is not known carries
        none.

        Raises `BackendError`: the change is not durable, or (a commit of unknown outcome) not known to be until the
        revival settles it."""
        var planned = plan(change, self._scope)
        var next = Optional[Int64]()
        if len(change.audit) > 0:
            var last = change.audit[len(change.audit) - 1].seq
            var after = last + 1 if last < UInt64.MAX else last
            try:
                next = Optional[Int64](int_of(after))
            except e:
                raise BackendError.of_desired(e)
        var token = keep_change(self._core, Owned(change))
        var job = _CommitJob(planned.statements.copy(), planned.bumps, next, token, self._tx.take())
        self._lease.value().run(job)
        var newest = Optional[UInt64]()
        if len(change.audit) > 0:
            newest = Optional[UInt64](change.audit[len(change.audit) - 1].seq)
        if not job.fail:
            _ = take_owned(self._core, token)
            for one in job.bumped:
                var stale = True
                for entry in self._read:
                    if entry.part == one.part:
                        stale = entry.stale
                var taken = False
                for part in self._taken:
                    if part == one.part:
                        taken = True
                if not stale or taken:
                    self._core[].known.set(one.part, one.version)
            # The numbers it took are in the rows, not in memory: read the part again.
            if change.desired and stamped(change.desired.value().before, change.desired.value().after):
                self._core[].known.forget(Part.DESIRED)
            reserve(self._core, newest)
            return
        var fail = job.fail.take()
        if fail.kind == WriteFail.UNKNOWN:
            for part in self._scope.parts():
                self._core[].known.forget(part)
            # Its numbers stay taken, whether or not the revival finds it landed.
            reserve(self._core, newest)
            raise unwritten(fail.why)
        _ = take_owned(self._core, token)
        raise unwritten(fail.why)


def begin(core: ArcPointer[Core], scope: Scope) raises BackendError -> Edit[PgOpen]:
    """Begins an edit of `scope` on the store whose core is `core` (`Backend.begin`).

    Raises `BackendError`: the store is lost, its locks were not free in time, or a heartbeat's edit found the gate held;
    nothing is held."""
    var state = core[].link.state()
    if state == State.STOPPED:
        raise unwritten(String(STOPPED_TEXT))
    if state != State.UP:
        raise unwritten(String(LOST_TEXT))
    var known = Versions()
    for part in scope.parts():
        var version = core[].known.get(part)
        if version:
            known.set(part, version.value())
    var leased = core[].pool.lease()
    if not leased:
        # The pool is stopped: the store is lost for good, which the alert says.
        core[].link.stop()
        raise unwritten(String(STOPPED_TEXT))
    var lease = leased.take()
    var job = _OpenJob(scope, known^, core[].gate_wait_ms)
    lease.run(job)
    if job.fail:
        raise unwritten(job.fail.value().why)
    var opening = job.opening.take()
    var open_edit = PgOpen(core.copy(), lease^, job.tx.take(), scope, opening.read.copy())
    return Edit[PgOpen].holding(open_edit^, opening.fresh.copy(), opening.next_seq)
