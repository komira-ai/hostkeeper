# =============================================================================
# writer.mojo -- the writing session: transactions with a ledger row, loss and revival.
# =============================================================================
#
# The port of `Writer`, `Tx`, `Halt`, `WriteFail`, `try_lock_shared`, `try_lock` and the constants of
# crates/hostkeeper-coordinator/src/store/postgres/writer.rs (the `Link` it reports to is `link.mojo`, the pool of
# writers `pool.mojo`).
#
# Every transaction inserts a row of `tx_ledger` as its first statement and so has an id before its `COMMIT`. A session
# lost while its `COMMIT` was in flight is settled at the reconnect by inserting the same id again, doing nothing when it
# exists: the insert waits for the first transaction while it is in progress, so the database says whether it landed (no
# row inserted: it did; one inserted: it did not, and now never will). Every transaction also deletes a batch of the
# ledger's rows older than `LEDGER_KEEP_SECS`, skipping each row another transaction holds (`FOR UPDATE SKIP LOCKED`).
#
# A statement whose bounded wait ran out (a lock another transaction held past `lock_timeout`, or a run past
# `statement_timeout`) is refused: its transaction is rolled back, the refusal says what it waited for, and the session
# stays. A session that a write finds gone is lost: its writer drops it, and from then on every call is answered at once
# that the store is lost (`Link`), until a revival (`Writer.revive`) opens each session that is gone again and takes the
# lock again.
#
# Differences from the Rust code:
# - No thread: a job runs inline on the thread that calls it, while it holds the writer (`pool.mojo`). A Rust closure is
#   a struct that holds its answer: `TxBody` and `TxWork` (a transaction's body), `OnceStatement` and `SessionWork`.
# - The transaction's session moves into a `Tx` for the body, and back to the writer after it. `transact_naming` is
#   `begin`, the body, and `commit` (or `halted`), which are public so that a caller holding the writer across calls
#   can keep a transaction open between them.
# - The change a commit made is a token the caller chose (`Optional[UInt64]`), as in `link.mojo`.
# - A statement's failure is a `Fail`; a body raises `Halt`, which holds the `Fail` of a statement (`Tx`'s methods raise
#   it) or the body's refusal.
# - The faults a Rust test makes the next commit meet (`Fault`, cfg(test) there) are a field of the writer, `fault`, that
#   is `Fault.NONE` unless a test sets it.
# - The tracing events are komira `log` calls with the same message and the field `alert`.
# =============================================================================

from db_postgres.wire.pg_types import PgRows, PgValue
from log import ArgStr, Field, error, warn

from hostkeeper_coordinator_store.link import Link, Settled
from hostkeeper_coordinator_store.pg_error import Fail, describe, ends_session, waited_out
from hostkeeper_coordinator_store.session import (
    Dial,
    Session,
    StatementCount,
    bool_at,
    int8_at,
    text_at,
)
from hostkeeper_coordinator_store.writer_types import (
    Fault,
    FaultSlot,
    Halt,
    LEDGER_KEEP_SECS,
    LEDGER_PURGE_BATCH,
    LOCK_KEY,
    LOST_TEXT,
    Unknown,
    WriteFail,
    refusal,
)

struct Tx(Movable):
    """The writing session within one transaction: it holds the session until the writer takes it back."""

    var session: Session
    var _id: String
    var _begun: Int64

    def __init__(out self, var session: Session, var id: String, begun: Int64):
        self.session = session^
        self._id = id^
        self._begun = begun

    def execute(mut self, sql: String, params: List[PgValue]) raises Halt -> UInt64:
        """Runs a statement; the number of rows it changed."""
        try:
            return self.session.execute(sql, params)
        except fail:
            raise Halt.pg(fail)

    def query_one(mut self, sql: String, params: List[PgValue]) raises Halt -> PgRows:
        """Runs a statement that returns exactly one row."""
        try:
            return self.session.query_one(sql, params)
        except fail:
            raise Halt.pg(fail)

    def query_opt(mut self, sql: String, params: List[PgValue]) raises Halt -> PgRows:
        """Runs a statement that returns at most one row (the rows, none or one)."""
        try:
            return self.session.query_opt(sql, params)
        except fail:
            raise Halt.pg(fail)

    def query(mut self, sql: String, params: List[PgValue]) raises Halt -> PgRows:
        """Runs a statement; its rows, as many as there are."""
        try:
            return self.session.query(sql, params)
        except fail:
            raise Halt.pg(fail)

    def batch(mut self, sql: String) raises Halt:
        """Runs statements that take no parameters and return nothing."""
        try:
            self.session.batch(sql)
        except fail:
            raise Halt.pg(fail)

    def into_session(deinit self) -> Session:
        """The session, for the writer to take back."""
        return self.session^


trait TxBody:
    """The body of a transaction that says what change it made (`Writer.transact_naming`): the token of the change, for
    a revival to hand back when the commit's outcome is not known, or none. It keeps its answer in its fields."""

    def run(mut self, mut tx: Tx) raises Halt -> Optional[UInt64]:
        ...


trait TxWork:
    """The body of a transaction whose change the caller names (`Writer.transact`). It keeps its answer in its fields."""

    def run(mut self, mut tx: Tx) raises Halt:
        ...


trait OnceStatement:
    """One statement that commits on its own (`Writer.once`). It keeps its answer in its fields."""

    def run(mut self, mut session: Session) raises Fail:
        ...


trait SessionWork:
    """What runs on the writer's session outside a transaction (`Writer.with_session`). It keeps its answer, and what
    failed, in its fields."""

    def run(mut self, mut session: Session):
        ...


def try_lock_shared(mut session: Session) raises Fail -> Bool:
    """Takes the coordinator's advisory lock on `session` shared, without waiting: false when a session holds it
    exclusively (a release before this one, an import or an export)."""
    var params = List[PgValue]()
    params.append(PgValue.int8(Int64(LOCK_KEY)))
    return bool_at(session.query_one("SELECT pg_try_advisory_lock_shared($1)", params), 0, 0)


def try_lock(mut session: Session) raises Fail -> Bool:
    """Takes the coordinator's advisory lock on `session` exclusively, without waiting: false when any session holds
    it, shared or not. What an import or an export takes, so none runs beside a coordinator."""
    var params = List[PgValue]()
    params.append(PgValue.int8(Int64(LOCK_KEY)))
    return bool_at(session.query_one("SELECT pg_try_advisory_lock($1)", params), 0, 0)


def _too_old(mut session: Session, begun: Int64) raises Fail -> Bool:
    """Whether a transaction that began at `begun` is as old as the ledger's retention, by the database's clock."""
    var rows = session.query_one("SELECT extract(epoch FROM now())::bigint", List[PgValue]())
    return int8_at(rows, 0, 0) - begun >= Int64(LEDGER_KEEP_SECS)


struct _Revived(Movable):
    """A session opened again: the session and whether the transaction waiting to be settled landed, or the lock held
    exclusively by another session (no session)."""

    var session: Optional[Session]
    var landed: Optional[Bool]

    def __init__(out self, var session: Optional[Session], landed: Optional[Bool]):
        self.session = session^
        self.landed = landed


struct Writer(Movable):
    """One writing session of the pool."""

    var _dial: Dial
    var _statements: StatementCount
    var _session: Optional[Session]
    var _unknown: Optional[Unknown]
    """The commit of unknown outcome this writer lost its session with, until its revival settles it."""
    var _link: Link
    var fault: FaultSlot
    """The fault the next commit meets: a test sets it."""

    def __init__(out self, var dial: Dial, statements: StatementCount, var session: Session, link: Link):
        """A writer over `session`, which holds the lock, reporting its state to `link`."""
        self._dial = dial^
        self._statements = statements.copy()
        self._session = Optional[Session](session^)
        self._unknown = Optional[Unknown]()
        self._link = link.copy()
        self.fault = FaultSlot()

    def close(mut self):
        """Lets go of the lock before the session closes, so the lock is free once the writer is gone. Closing a session
        only sends the server its end and returns; the server ends the session, and frees the lock with it, a moment
        later, when a successor may already be trying the lock. The server answers the unlock once the lock is free. A
        transaction left open is rolled back first, so an aborted one does not refuse the unlock. A lost writer holds no
        session: nothing to do."""
        if self._session:
            var session = self._session.take()
            try:
                session.batch("ROLLBACK; SELECT pg_advisory_unlock_all()")
            except:
                pass  # A session that cannot run it is broken, and the server frees the lock as it ends it.

    def __deinit__(deinit self):
        self.close()

    def lose_unknown(mut self, id: String, begun: Int64):
        """Drops the session as lost while the `COMMIT` of transaction `id`, begun at `begun` by the database's clock, was
        in flight: what a test makes a commit of unknown outcome of an id of its own with."""
        self._lose("a test lost the session", Optional[Unknown](Unknown(id.copy(), Optional[UInt64](), begun)))

    def has_session(self) -> Bool:
        """Whether the writer holds its session."""
        return Bool(self._session)

    def with_session[W: SessionWork](mut self, mut work: W) -> Bool:
        """Runs `work` on the session, outside a transaction; false (and `work` not run) when the writer holds none."""
        if not self._session:
            return False
        var session = self._session.take()
        work.run(session)
        self._session = Optional[Session](session^)
        return True

    def _batch(mut self, sql: String) raises Fail:
        """Runs `sql` on the writer's session, which it holds."""
        var session = self._session.take()
        try:
            session.batch(sql)
        except fail:
            self._session = Optional[Session](session^)
            raise fail.copy()
        self._session = Optional[Session](session^)

    def _lose(mut self, why: String, var unknown: Optional[Unknown]):
        """Drops the session: lost, with the transaction `unknown` in flight if one was."""
        error[
            "the database session is lost: nothing is written until it is back",
            "hostkeeper_coordinator_store.writer",
        ](Field("alert", ArgStr("store_unreachable")), Field("why", ArgStr(why)))
        var held = Bool(self._session)
        if held:
            _ = self._session.take()
        self._link.lose(held, Bool(unknown))
        self._unknown = unknown^

    def _failed(mut self, fail: Fail) -> WriteFail:
        """The failure of a statement of a transaction: the session stays for a refusal (after a `ROLLBACK`), a wait that
        ran out among them (`WAITED`), and is lost otherwise."""
        var why = describe(fail.text)
        if ends_session(fail.text, fail.closed):
            self._lose(why, Optional[Unknown]())
            return WriteFail.lost(why)
        return self._refused(refusal(fail.text, why))

    def _refused(mut self, why: String) -> WriteFail:
        """A transaction refused for `why`, its session still there: rolled back, and the session lost when even that
        fails."""
        if self._session:
            try:
                self._batch("ROLLBACK")
            except fail:
                var lost = describe(fail.text)
                self._lose(lost, Optional[Unknown]())
                return WriteFail.lost(lost)
        return WriteFail.refused(why)

    def once[S: OnceStatement](mut self, mut statement: S) raises WriteFail:
        """Runs `statement`, one statement that commits on its own, outside a transaction and with no row of
        `tx_ledger`: for a write that the next call makes again whatever became of this one (a heartbeat's row), so an
        outcome lost with the session is never asked after. A failure that ends the session loses it, as a
        transaction's does.

        Raises `WriteFail`: `LOST` (the session is lost, or was lost by it) or `REFUSED` (the server refused it, or its
        bounded wait ran out, `WAITED`, and the session stays)."""
        if not self._session:
            raise WriteFail.lost(String(LOST_TEXT))
        var session = self._session.take()
        try:
            statement.run(session)
        except fail:
            self._session = Optional[Session](session^)
            var why = describe(fail.text)
            if ends_session(fail.text, fail.closed):
                self._lose(why, Optional[Unknown]())
                raise WriteFail.lost(why)
            raise WriteFail.refused(refusal(fail.text, why))
        self._session = Optional[Session](session^)

    def begin(mut self) raises WriteFail -> Tx:
        """Begins a transaction: `BEGIN`, the transaction's row of `tx_ledger`, and the purge of at most
        `LEDGER_PURGE_BATCH` rows older than `LEDGER_KEEP_SECS` that no other transaction holds. The session moves into
        the `Tx`, for the body; `commit` or `halted` takes it back."""
        if not self._session:
            raise WriteFail.lost(String(LOST_TEXT))
        var session = self._session.take()
        var id = String()
        var begun = Int64(0)
        try:
            session.batch("BEGIN")
            var row = session.query_one(
                "INSERT INTO tx_ledger (at_unix) VALUES (extract(epoch FROM now())::bigint) RETURNING id::text,"
                " at_unix",
                List[PgValue](),
            )
            id = text_at(row, 0, 0)
            begun = int8_at(row, 0, 1)
            var params = List[PgValue]()
            params.append(PgValue.int8(Int64(LEDGER_KEEP_SECS)))
            params.append(PgValue.int8(Int64(LEDGER_PURGE_BATCH)))
            _ = session.execute(
                "DELETE FROM tx_ledger WHERE id IN (SELECT id FROM tx_ledger WHERE at_unix < extract(epoch FROM"
                " now())::bigint - $1 ORDER BY at_unix LIMIT $2 FOR UPDATE SKIP LOCKED)",
                params,
            )
        except fail:
            self._session = Optional[Session](session^)
            raise self._failed(fail)
        return Tx(session^, id^, begun)

    def halted(mut self, var tx: Tx, halt: Halt) -> WriteFail:
        """The failure of a body that stopped with `halt`: the session goes back to the writer, which keeps it for a
        refusal (rolled back) and loses it for the end of the session."""
        self._session = Optional[Session](tx^.into_session())
        if halt.kind == Halt.PG:
            return self._failed(halt.fail)
        return self._refused(halt.why)

    def commit(mut self, var tx: Tx, change: Optional[UInt64]) raises WriteFail:
        """Commits `tx`, whose session goes back to the writer, naming `change` for a revival to hand back when the
        outcome is not known.

        Raises `WriteFail`: `UNKNOWN` when the session ended, or the `COMMIT` was cancelled or ran out, so it may have
        landed; `REFUSED` when the server refused the commit (a deferred check), which rolled it back."""
        var id = tx._id.copy()
        var begun = tx._begun
        self._session = Optional[Session](tx^.into_session())
        var fault = self.fault.take()
        var statement = String("COMMIT")
        if fault == Fault.CANCEL_AT_COMMIT:
            statement = String(
                "SELECT pg_cancel_backend(pg_backend_pid()), count(*) FROM generate_series(1, 1000000)"
            )
        var outcome = Optional[Fail]()
        try:
            self._batch(statement)
            if fault == Fault.LOSE_AFTER_COMMIT:
                try:
                    self._batch("SELECT pg_terminate_backend(pg_backend_pid())")
                except:
                    pass
                self._batch("SELECT 1")
        except fail:
            outcome = Optional[Fail](fail.copy())
        if not outcome:
            return
        var failure = outcome.take()
        if ends_session(failure.text, failure.closed) or waited_out(failure.text):
            # A `COMMIT` cancelled or out of time may have landed all the same: its outcome is not known, and the
            # session is dropped for the revival to settle it.
            var why = describe(failure.text)
            self._lose(why, Optional[Unknown](Unknown(id.copy(), change, begun)))
            raise WriteFail.unknown(id, why)
        # A deferred check refused the commit: the server rolled it back.
        raise WriteFail.refused(describe(failure.text))

    def transact[W: TxWork](mut self, change: Optional[UInt64], mut body: W) raises WriteFail:
        """Runs `body` in one transaction, after inserting the transaction's row of `tx_ledger` (and deleting at most
        `LEDGER_PURGE_BATCH` rows older than `LEDGER_KEEP_SECS` that no other transaction holds), and commits it, naming
        `change` for a revival to hand back when the commit's outcome is not known.

        Raises `WriteFail`: nothing of it is written, or (`UNKNOWN`) its outcome is not known until the session is
        back."""
        var tx = self.begin()
        try:
            body.run(tx)
        except halt:
            raise self.halted(tx^, halt)
        self.commit(tx^, change)

    def transact_naming[B: TxBody](mut self, mut body: B) raises WriteFail:
        """`transact` of a body that says what change it made, and that may refuse (`Halt.refuse`) without losing the
        session.

        Raises `WriteFail`, as `transact`; a body's refusal is `REFUSED`."""
        var tx = self.begin()
        var change = Optional[UInt64]()
        try:
            change = body.run(tx)
        except halt:
            raise self.halted(tx^, halt)
        self.commit(tx^, change)

    def revive(mut self):
        """Runs the revival on this writer: a session that is up is asked one statement, and kept when it answers; a
        session that is gone, or found gone so, is opened again, the lock taken again, and the commit of unknown outcome
        this writer lost it with settled, if it has one. A session that cannot be opened or locked leaves the store lost,
        for the next heartbeat to try again."""
        if self._session:
            try:
                self._batch("SELECT 1")
                self._link.revived(False, Optional[Settled]())
                return
            except fail:
                self._lose(describe(fail.text), Optional[Unknown]())
        var unknown = Optional[Unknown]()
        if self._unknown:
            unknown = Optional[Unknown](self._unknown.value().copy())
        try:
            var revived = self._reopen(unknown)
            if revived.session:
                var settled = Optional[Settled]()
                if self._unknown:
                    var gone = self._unknown.take()
                    var landed = False
                    if revived.landed:
                        landed = revived.landed.value()
                    settled = Optional[Settled](Settled(gone.id.copy(), landed, gone.change))
                self._session = Optional[Session](revived.session.take())
                self._link.revived(True, settled^)
                warn["the database session is back", "hostkeeper_coordinator_store.writer"](
                    Field("alert", ArgStr("store_unreachable"))
                )
            else:
                error[
                    "another session holds the coordinator's lock of the database exclusively",
                    "hostkeeper_coordinator_store.writer",
                ](Field("alert", ArgStr("store_unreachable")))
                self._link.revived(False, Optional[Settled]())
        except fail:
            error[
                "the database session could not be opened again",
                "hostkeeper_coordinator_store.writer",
            ](Field("alert", ArgStr("store_unreachable")), Field("why", ArgStr(String(fail))))
            self._link.revived(False, Optional[Settled]())

    def _reopen(mut self, unknown: Optional[Unknown]) raises Fail -> _Revived:
        """A new session holding the lock, and whether the transaction `unknown` landed: none when there is none to
        settle. The settle inserts the id again: no row inserted means the first insert committed (the insert waited for
        it while it was in progress), a row inserted means the transaction never committed and now cannot."""
        var session = self._dial.connect(self._statements, False)
        if not try_lock_shared(session):
            return _Revived(Optional[Session](), Optional[Bool]())
        var landed = Optional[Bool]()
        if unknown:
            var id = unknown.value().id.copy()
            var params = List[PgValue]()
            params.append(PgValue.text(id))
            if _too_old(session, unknown.value().begun):
                # The ledger may have purged the row of a commit that landed, so a missing row proves nothing: only a
                # row that is there is an answer.
                var found = int8_at(
                    session.query_one("SELECT count(*) FROM tx_ledger WHERE id = $1::text::uuid", params), 0, 0
                )
                if found == 0:
                    raise Fail.refused(
                        "the commit "
                        + id
                        + " began over "
                        + String(LEDGER_KEEP_SECS)
                        + " seconds ago and its row of the ledger is gone: whether it landed cannot be told; restart"
                        " this coordinator to read the database afresh"
                    )
                landed = Optional[Bool](True)
            else:
                var inserted = session.execute(
                    "INSERT INTO tx_ledger (id, at_unix) VALUES ($1::text::uuid, extract(epoch FROM"
                    " now())::bigint) ON CONFLICT (id) DO NOTHING",
                    params,
                )
                landed = Optional[Bool](inserted == 0)
        return _Revived(Optional[Session](session^), landed)
