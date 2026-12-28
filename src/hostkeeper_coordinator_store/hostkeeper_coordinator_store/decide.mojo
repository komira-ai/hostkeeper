# =============================================================================
# decide.mojo -- a heartbeat's deciding transaction on a writing session, and the stage claim made in it.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/decide.rs (docs/design/coordinator-multi-instance.md, sections
# 5.2 and 5.3), the Postgres side of `Decision` (`decision.mojo`). `decide` takes the writer of the pool kept for decisions
# and opens the transaction on it, which holds it until the decision ends:
#
# 1. the row of `tx_ledger`, first (`writer.mojo`);
# 2. the locks of `Scope.DECIDE` in the one global order (`pg_edit.open`): the gate with `SKIP LOCKED` (held, or asked for by
#    an operator's edit that waits, it refuses the decision at once: `Opened.busy()`), the rows of `state_versions` of the
#    parts a decision reads and writes, and the audit counter;
# 3. each of those parts this coordinator's copy is older than, read afresh under its lock, and the fleet's rows
#    (`decide_rows.read`), each statement seeing every commit made before the gate was granted;
# 4. while the caller decides, each change a store makes is an edit **joined** to the decision (`begin_in`, `join`): its
#    rows and audit lines are written in the decision's transaction at once, numbered on from the counter's number; a stage
#    the decision enters is first claimed by a compare-and-set on the plan's row (`claim`);
# 5. at the end (`PgDecision.finish`) the orders that differ from those read, each conditional on the row as read, the tries
#    no longer outstanding, the version of each part written and the counter; then the commit.
#
# A write that fails ends the decision: its transaction is rolled back, every later change of it is refused, and its end
# answers the failure. A caller that drops the decision rolls it back. A decision whose commit outcome is not known writes
# nothing twice: it carries no change of its own to settle, and the parts it held are read again before they are trusted.
#
# Differences from the Rust code:
# - No thread of the decision: it holds the decisions' writer (`Lease`) and the open transaction in a `Line` its edits share,
#   and each step (a change's rows, a claim, the end) runs as a job on the leased writer, inline on its caller, one at a
#   time under the line's lock. Dropping the decision rolls the transaction back (`PgDecision.__deinit__`, Rust's closed
#   channel), and an edit joined to a decision that is over finds the line ended.
# - The seat is a `Seat` the store holds (`Seat`, one per store, shared by its handles): Rust reads the thread id, which
#   Mojo cannot read, so an edit begun while a decision is open on the store joins it, whichever thread begins it. A store
#   whose decisions and operators' edits run on different threads at once must keep those edits out of the decision's
#   window itself.
# - One type serves the store's open edit and its joined edit: `PgTxn` (`Backend.Txn`), which holds either.
# - the map `read` of `Open` of the versions read is the list `PgDecision._read`, in `Part` order.
# =============================================================================

from std.memory import ArcPointer

from db_postgres.wire.pg_types import PgValue
from sync import SpinMutex

from hostkeeper_coordinator_store.at import int_of
from hostkeeper_coordinator_store.commit import Commit
from hostkeeper_coordinator_store.decide_rows import orders, read
from hostkeeper_coordinator_store.decision import Decision, OpenDecision, Opened, Rows, StageClaim, Writes
from hostkeeper_coordinator_store.edit import Edit, OpenEdit, Part, Scope, all_parts
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.link import State
from hostkeeper_coordinator_store.on_writer import STOPPED_TEXT
from hostkeeper_coordinator_store.parts import Versions, unwritten
from hostkeeper_coordinator_store.pg_edit import (
    BUSY,
    Bumped,
    Opening,
    PgOpen,
    ReadPart,
    begin,
    has_part,
    plan,
    settle,
)
from hostkeeper_coordinator_store.pg_edit import open as take_locks
from hostkeeper_coordinator_store.pg_error import describe
from hostkeeper_coordinator_store.pool import Lease, WriterJob
from hostkeeper_coordinator_store.rows import Stmt
from hostkeeper_coordinator_store.session import bool_at
from hostkeeper_coordinator_store.store_core import Core, reserve
from hostkeeper_coordinator_store.writer import Tx, Writer as StoreWriter
from hostkeeper_coordinator_store.writer_types import Halt, LOST_TEXT, WriteFail

comptime ABANDONED: StaticString = "the decision was dropped before its commit"
"""What the decision is refused with when its caller dropped it."""

comptime ENDED: StaticString = "a write of this heartbeat's decision failed: it is rolled back"
"""What a change is refused with after a write of its decision failed."""


# =============================================================================
# The line to the decision's transaction, and the seat that says which decision a store holds.
# =============================================================================


struct Line(Movable):
    """A decision's transaction, shared by the decision and the edits joined to it: the decisions' writer, the open
    transaction, and what the steps made so far."""

    var mutex: SpinMutex
    var lease: Optional[Lease]
    """The decisions' writer, until the decision ends."""
    var tx: Optional[Tx]
    """The open transaction, until it is committed, rolled back or lost."""
    var next_seq: Optional[UInt64]
    """The number the next audit line takes."""
    var counter: Optional[Int64]
    """The number the audit counter is moved to at the end."""
    var bumps: UInt8
    """The parts whose rows a change wrote, a bit of each in `Part` order."""
    var failed: Optional[String]
    """Why a write of the decision failed, once one did."""
    var wrote: Bool
    """Whether a change or a claim of the decision wrote a row."""

    def __init__(out self, var lease: Lease, var tx: Tx, next_seq: Optional[UInt64]):
        self.mutex = SpinMutex()
        self.lease = Optional[Lease](lease^)
        self.tx = Optional[Tx](tx^)
        self.next_seq = next_seq
        self.counter = Optional[Int64]()
        self.bumps = 0
        self.failed = Optional[String]()
        self.wrote = False


struct _SeatCell(Movable):
    var mutex: SpinMutex
    var line: List[ArcPointer[Line]]
    """Zero or one: the decision the store holds open."""

    def __init__(out self):
        self.mutex = SpinMutex()
        self.line = List[ArcPointer[Line]]()


struct Seat(Copyable, Movable):
    """The decision a store holds open, if any: a store's edit begun meanwhile joins it. A copy is another handle to the
    same seat (`Mutex<Option<(ThreadId, Arc<Line>)>>`)."""

    var _cell: ArcPointer[_SeatCell]

    def __init__(out self):
        self._cell = ArcPointer[_SeatCell](_SeatCell())

    def get(self) -> Optional[ArcPointer[Line]]:
        """The decision held open, if any."""
        self._cell[].mutex.lock()
        var found = Optional[ArcPointer[Line]]()
        if len(self._cell[].line) > 0:
            found = Optional[ArcPointer[Line]](self._cell[].line[0].copy())
        self._cell[].mutex.unlock()
        return found^

    def hold(self, line: ArcPointer[Line]):
        """Seats the decision `line`."""
        self._cell[].mutex.lock()
        self._cell[].line.clear()
        self._cell[].line.append(line.copy())
        self._cell[].mutex.unlock()

    def clear(self):
        """Empties the seat: one decision holds it at a time, so what it held was the decision that ends."""
        self._cell[].mutex.lock()
        self._cell[].line.clear()
        self._cell[].mutex.unlock()


def _failed(line: ArcPointer[Line]) -> Optional[String]:
    line[].mutex.lock()
    var why = line[].failed.copy()
    line[].mutex.unlock()
    return why^


def _fail(line: ArcPointer[Line], why: String) -> BackendError:
    """Notes that a write of the decision failed (the first reason stays) and answers the refusal."""
    line[].mutex.lock()
    if not line[].failed:
        line[].failed = Optional[String](why.copy())
    line[].mutex.unlock()
    return unwritten(why)


def _why_of(halt: Halt) -> String:
    """What the client said of the statement that stopped a step."""
    return describe(halt.fail.text)


# =============================================================================
# The jobs a decision runs on its writer.
# =============================================================================


struct _OpenJob(WriterJob):
    """Begins the transaction on the leased writer, takes the decision's locks in it and reads the fleet's rows."""

    var known: Versions
    var wait_ms: Int
    var instance: String
    var tx: Optional[Tx]
    var opening: Optional[Opening]
    var rows: Optional[Rows]
    var fail: Optional[WriteFail]

    def __init__(out self, var known: Versions, wait_ms: Int, instance: String):
        self.known = known^
        self.wait_ms = wait_ms
        self.instance = instance.copy()
        self.tx = Optional[Tx]()
        self.opening = Optional[Opening]()
        self.rows = Optional[Rows]()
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
            opening = take_locks(tx, Scope.DECIDE, self.known, self.wait_ms)
        except halt:
            self.fail = Optional[WriteFail](writer.halted(tx^, halt))
            return
        var rows: Rows
        try:
            rows = read(tx.session, self.instance)
        except fail:
            self.fail = Optional[WriteFail](writer.halted(tx^, Halt.pg(fail)))
            return
        self.opening = Optional[Opening](opening^)
        self.rows = Optional[Rows](rows^)
        self.tx = Optional[Tx](tx^)


struct _WriteJob(WriterJob):
    """Writes the rows and audit lines of a store's change in the open transaction."""

    var statements: List[Stmt]
    var tx: Optional[Tx]
    var why: Optional[String]

    def __init__(out self, var statements: List[Stmt], var tx: Tx):
        self.statements = statements^
        self.tx = Optional[Tx](tx^)
        self.why = Optional[String]()

    def run(mut self, mut writer: StoreWriter):
        var tx = self.tx.take()
        try:
            for statement in self.statements:
                _ = tx.execute(statement.sql, statement.params)
        except halt:
            self.why = Optional[String](_why_of(halt))
            _ = writer.halted(tx^, halt)
            return
        self.tx = Optional[Tx](tx^)


struct _ClaimJob(WriterJob):
    """Runs the compare-and-set of a stage, whose one row answers whether it took."""

    var statement: Stmt
    var tx: Optional[Tx]
    var took: Bool
    var why: Optional[String]

    def __init__(out self, var statement: Stmt, var tx: Tx):
        self.statement = statement^
        self.tx = Optional[Tx](tx^)
        self.took = False
        self.why = Optional[String]()

    def run(mut self, mut writer: StoreWriter):
        var tx = self.tx.take()
        try:
            var rows = tx.session.query_one(self.statement.sql, self.statement.params)
            self.took = bool_at(rows, 0, 0)
        except fail:
            self.why = Optional[String](describe(fail.text))
            _ = writer.halted(tx^, Halt.pg(fail))
            return
        self.tx = Optional[Tx](tx^)


struct _FinishJob(WriterJob):
    """Writes the orders and tries, moves the versions and the counter on, and commits."""

    var writes: Writes
    var bumps: UInt8
    var counter: Optional[Int64]
    var tx: Optional[Tx]
    var bumped: List[Bumped]
    var fail: Optional[WriteFail]

    def __init__(out self, var writes: Writes, bumps: UInt8, counter: Optional[Int64], var tx: Tx):
        self.writes = writes^
        self.bumps = bumps
        self.counter = counter
        self.tx = Optional[Tx](tx^)
        self.bumped = List[Bumped]()
        self.fail = Optional[WriteFail]()

    def run(mut self, mut writer: StoreWriter):
        var tx = self.tx.take()
        try:
            orders(tx, self.writes)
            self.bumped = settle(tx, self.bumps, self.counter)
        except halt:
            self.fail = Optional[WriteFail](writer.halted(tx^, halt))
            return
        try:
            writer.commit(tx^, Optional[UInt64]())
        except fail:
            self.fail = Optional[WriteFail](fail^)


struct _AbandonJob(WriterJob):
    """Rolls back the transaction of a decision that was dropped before its end."""

    var tx: Optional[Tx]

    def __init__(out self, var tx: Tx):
        self.tx = Optional[Tx](tx^)

    def run(mut self, mut writer: StoreWriter):
        var tx = self.tx.take()
        _ = writer.halted(tx^, Halt.refuse(String(ABANDONED)))


# =============================================================================
# The steps: one job each, on the line's writer.
# =============================================================================


def _write(
    line: ArcPointer[Line], var statements: List[Stmt], bumps: UInt8, counter: Optional[Int64]
) -> Optional[String]:
    """Writes a change's statements in the decision's transaction: none when they were written, otherwise why not (a
    statement was refused, which ended the decision, or the decision is over)."""
    line[].mutex.lock()
    if not line[].tx:
        line[].mutex.unlock()
        return Optional[String](String(ENDED))
    var job = _WriteJob(statements^, line[].tx.take())
    line[].lease.value().run(job)
    if not job.why:
        line[].tx = job.tx.take()
        line[].bumps |= bumps
        if counter:
            line[].counter = counter
        line[].wrote = True
    line[].mutex.unlock()
    return job.why.copy()


struct _Claimed(Movable):
    var took: Bool
    var why: Optional[String]

    def __init__(out self, took: Bool, var why: Optional[String]):
        self.took = took
        self.why = why^


def _claim_step(line: ArcPointer[Line], var statement: Stmt) -> _Claimed:
    """Runs the compare-and-set `statement`: whether it took, or why it could not run."""
    line[].mutex.lock()
    if not line[].tx:
        line[].mutex.unlock()
        return _Claimed(False, Optional[String](String(ENDED)))
    var job = _ClaimJob(statement^, line[].tx.take())
    line[].lease.value().run(job)
    if not job.why:
        line[].tx = job.tx.take()
        if job.took:
            line[].wrote = True
    line[].mutex.unlock()
    return _Claimed(job.took, job.why.copy())


struct _Done(Movable):
    var bumped: List[Bumped]
    var why: Optional[String]

    def __init__(out self, var bumped: List[Bumped], var why: Optional[String]):
        self.bumped = bumped^
        self.why = why^


def _finish_step(line: ArcPointer[Line], writes: Writes) -> _Done:
    """The end of the decision: its orders, its versions and the commit; the versions that moved, or why it did not
    land."""
    line[].mutex.lock()
    if not line[].tx:
        line[].mutex.unlock()
        return _Done(List[Bumped](), Optional[String](String(ENDED)))
    var job = _FinishJob(writes.copy(), line[].bumps, line[].counter, line[].tx.take())
    line[].lease.value().run(job)
    line[].mutex.unlock()
    var why = Optional[String]()
    if job.fail:
        why = Optional[String](job.fail.value().why.copy())
    return _Done(job.bumped.copy(), why^)


def _abandon(line: ArcPointer[Line]):
    """Rolls back the transaction when it is still open and gives the decisions' writer back."""
    line[].mutex.lock()
    if line[].tx:
        var job = _AbandonJob(line[].tx.take())
        line[].lease.value().run(job)
    line[].lease = Optional[Lease]()
    line[].mutex.unlock()


# =============================================================================
# The decision.
# =============================================================================


struct PgDecision(OpenDecision):
    """A decision's transaction, open on the decisions' writer until it is finished or dropped."""

    var _core: ArcPointer[Core]
    var _line: ArcPointer[Line]
    var _seat: Seat
    var _read: List[ReadPart]
    """The version of each part, as read under its lock, and whether this coordinator's copy of it was older."""

    def __init__(out self, var core: ArcPointer[Core], var line: ArcPointer[Line], var seat: Seat, var read: List[ReadPart]):
        self._core = core^
        self._line = line^
        self._seat = seat^
        self._read = read^

    def __deinit__(deinit self):
        """A caller that drops the decision instead of finishing it rolls the transaction back and frees the seat and the
        writer."""
        self._seat.clear()
        _abandon(self._line)

    def taken(mut self, part: Part):
        """Records that the caller took `part`, read afresh, into memory: its copy now carries the version read under the
        lock."""
        for entry in self._read:
            if entry.part == part:
                self._core[].known.set(part, entry.version)

    def finish(var self, writes: Writes) raises BackendError:
        """Writes `writes` and commits. Each part written carries its new version once the commit landed, but the desired
        state, whose rows the commit stamps with numbers memory does not hold: it is read again. A decision that failed
        leaves every part of it to be read again.

        Raises `BackendError`: a write of the decision failed, or the commit did not land or its outcome is not known."""
        var why = _failed(self._line)
        var bumped = List[Bumped]()
        if not why:
            var line_wrote = False
            self._line[].mutex.lock()
            line_wrote = self._line[].wrote
            self._line[].mutex.unlock()
            if not line_wrote and writes.is_empty():
                # Nothing to write: the transaction is rolled back, which frees the gate as a commit would and leaves no
                # row of the ledger, so a heartbeat that decides nothing writes nothing.
                return
            var done = _finish_step(self._line, writes)
            bumped = done.bumped.copy()
            why = done.why.copy()
        if why:
            for part in Scope.DECIDE.parts():
                self._core[].known.forget(part)
            raise unwritten(why.value())
        for one in bumped:
            self._core[].known.set(one.part, one.version)
            if one.part == Part.DESIRED:
                self._core[].known.forget(Part.DESIRED)


def decide(core: ArcPointer[Core], seat: Seat) raises BackendError -> Opened[PgDecision]:
    """Opens a heartbeat's decision on the store whose core is `core` (`Backend.decide`), seated in `seat`.

    Raises `BackendError`: the store is lost, or the decision's locks or reads failed; nothing is held."""
    var state = core[].link.state()
    if state == State.STOPPED:
        raise unwritten(String(STOPPED_TEXT))
    if state != State.UP:
        raise unwritten(String(LOST_TEXT))
    var known = Versions()
    for part in Scope.DECIDE.parts():
        var version = core[].known.get(part)
        if version:
            known.set(part, version.value())
    var leased = core[].pool.lease_deciding()
    if not leased:
        # The pool is stopped: the store is lost for good, which the alert says.
        core[].link.stop()
        raise unwritten(String(STOPPED_TEXT))
    var lease = leased.take()
    var job = _OpenJob(known^, core[].gate_wait_ms, core[].instance.id)
    lease.run(job)
    if job.fail:
        var fail = job.fail.take()
        if fail.kind == WriteFail.REFUSED and fail.why == String(BUSY):
            return Opened[PgDecision].busy()
        raise unwritten(fail.why)
    var opening = job.opening.take()
    var line = ArcPointer[Line](Line(lease^, job.tx.take(), opening.next_seq))
    seat.hold(line)
    var open = PgDecision(core.copy(), line^, seat.copy(), opening.read.copy())
    return Opened[PgDecision].deciding(Decision[PgDecision](open^, opening.fresh.copy(), job.rows.take()))


# =============================================================================
# The changes made in a decision.
# =============================================================================


struct Joined(Movable):
    """A store's edit joined to the decision the store holds open."""

    var _core: ArcPointer[Core]
    var _line: ArcPointer[Line]
    var _scope: Scope

    def __init__(out self, var core: ArcPointer[Core], var line: ArcPointer[Line], scope: Scope):
        self._core = core^
        self._line = line^
        self._scope = scope

    def commit(var self, change: Commit) raises BackendError:
        """Writes `change` in the decision's transaction, its audit lines numbered from the number the edit was begun with.

        Raises `BackendError`: the change writes a part its edit does not hold, or its rows were refused, which ends the
        decision."""
        var planned = plan(change, self._scope)
        var counter = Optional[Int64]()
        var newest = Optional[UInt64]()
        if len(change.audit) > 0:
            var last = change.audit[len(change.audit) - 1].seq
            var after = last + 1 if last < UInt64.MAX else last
            try:
                counter = Optional[Int64](int_of(after))
            except e:
                raise BackendError.of_desired(e)
            newest = Optional[UInt64](last)
        var why = _write(self._line, planned.statements.copy(), planned.bumps, counter)
        if why:
            raise _fail(self._line, why.value())
        if counter:
            self._line[].mutex.lock()
            self._line[].next_seq = Optional[UInt64](UInt64(counter.value()))
            self._line[].mutex.unlock()
        reserve(self._core, newest)


struct PgTxn(OpenEdit):
    """The transaction of a store's edit: its own, or the decision's it joined (`Backend.Txn`)."""

    var _open: Optional[PgOpen]
    var _joined: Optional[Joined]

    def __init__(out self):
        self._open = Optional[PgOpen]()
        self._joined = Optional[Joined]()

    @staticmethod
    def of_open(var open: PgOpen) -> Self:
        var txn = Self()
        txn._open = Optional[PgOpen](open^)
        return txn^

    @staticmethod
    def of_joined(var joined: Joined) -> Self:
        var txn = Self()
        txn._joined = Optional[Joined](joined^)
        return txn^

    def taken(mut self, part: Part):
        """Records that the caller took `part` into memory (an edit that holds its own transaction)."""
        if self._open:
            self._open.value().taken(part)

    def commit(var self, change: Commit) raises BackendError:
        """Commits `change` in the edit's own transaction, or in the decision's."""
        if self._open:
            var open = self._open.take()
            open^.commit(change)
        else:
            var joined = self._joined.take()
            joined^.commit(change)


def join(core: ArcPointer[Core], line: ArcPointer[Line], scope: Scope) raises BackendError -> Edit[PgTxn]:
    """A store's edit of `scope`, begun while the decision `line` is open: it takes no lock (the decision holds every lock of
    its parts), reads nothing afresh (the decision did), and its commit writes into the decision's transaction.

    Raises `BackendError`: a part outside the decision's, or a decision a write of which failed."""
    for part in all_parts():
        if has_part(scope.mask, part) and not has_part(Scope.DECIDE.mask, part):
            raise unwritten(String("a heartbeat's decision does not hold the part ") + String(part.name()))
    var why = _failed(line)
    if why:
        raise unwritten(why.value())
    line[].mutex.lock()
    var next_seq = line[].next_seq
    line[].mutex.unlock()
    return Edit[PgTxn].joined(PgTxn.of_joined(Joined(core.copy(), line.copy(), scope)), next_seq)


def begin_in(core: ArcPointer[Core], seat: Seat, scope: Scope) raises BackendError -> Edit[PgTxn]:
    """`Backend.begin` of the store whose core is `core` and whose seat is `seat`: an edit joined to the decision the store
    holds open, and otherwise an edit of its own (`pg_edit.begin`).

    Raises `BackendError`: as `join` and `begin`."""
    var seated = seat.get()
    if seated:
        return join(core, seated.take(), scope)
    var own = begin(core, scope)
    return Edit[PgTxn].holding(PgTxn.of_open(own._open.take()), own._fresh.copy(), own._next_seq)


def claim(core: ArcPointer[Core], seat: Seat, claim: StageClaim) raises BackendError -> Bool:
    """Claims the stage of `claim` in the decision the store holds: the plan's row moves to the stage `to` only if it is at
    the stage the decision read it at (or, when it read no plan at this version, there is none at it yet). True when this
    decision took it; outside a decision, true (the edit that writes the stage holds the gate).

    Raises `BackendError`: the statement failed, which ends the decision."""
    var seated = seat.get()
    if not seated:
        return True
    var line = seated.take()
    var table = String("rollouts")
    if claim.group:
        table = String("group_rollouts")
    var params = List[PgValue]()
    params.append(PgValue.text(claim.service.copy()))
    params.append(PgValue.text(claim.version.copy()))
    var sql: String
    if claim.from_stage:
        var from_stage: Int64
        var to_stage: Int64
        try:
            from_stage = int_of(claim.from_stage.value())
            to_stage = int_of(claim.to)
        except e:
            raise BackendError.of_desired(e)
        params.append(PgValue.int8(from_stage))
        params.append(PgValue.int8(to_stage))
        sql = (
            String("WITH taken AS (UPDATE ")
            + table
            + ' SET entered = $4 WHERE "service" = $1 AND "version" = $2 AND entered = $3'
            + String(" AND host_group = $5" if claim.group else "")
            + " RETURNING 1) SELECT EXISTS (SELECT 1 FROM taken)"
        )
    else:
        sql = (
            String("SELECT NOT EXISTS (SELECT 1 FROM ")
            + table
            + ' WHERE "service" = $1 AND "version" = $2'
            + String(" AND host_group = $3" if claim.group else "")
            + ")"
        )
    if claim.group:
        params.append(PgValue.text(claim.group.value().copy()))
    var answer = _claim_step(line, Stmt(sql^, params^))
    if answer.why:
        raise _fail(line, answer.why.value())
    return answer.took
