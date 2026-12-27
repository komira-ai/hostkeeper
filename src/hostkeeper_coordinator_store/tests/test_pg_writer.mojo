# =============================================================================
# test_pg_writer.mojo -- the writing session on a real server: a transaction and its ledger row, a refusal that keeps the
# session, a session that is lost, a commit of unknown outcome and how the revival settles it.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/store/postgres/tests/lost.rs that need the writer alone
# (`a_lost_session_is_revived`, `a_commit_that_landed_but_was_not_answered_is_settled_as_landed`,
# `a_commit_that_did_not_land_is_settled_as_not_landed`, `a_settle_waits_for_the_transaction_in_progress_and_finds_it_landed`,
# `a_settle_behind_a_transaction_that_rolls_back_finds_it_not_landed`,
# `a_commit_older_than_the_ledger_keeps_is_not_settled_as_not_landed`, `a_revival_that_cannot_be_made_is_tried_again`,
# `a_refused_statement_keeps_the_session_and_writes_nothing`, `a_session_lost_in_a_rollback_is_lost`,
# `a_commit_deletes_the_ledger_rows_older_than_an_hour_and_keeps_the_rest`) and, from tests/schema.rs,
# `a_commit_on_a_session_without_the_lock_fails` and `coordinators_share_the_database_and_an_exclusive_taker_is_refused`.
#
# Differences from the Rust tests:
# - A writer is used directly, with a `Link` of its own, where the Rust tests go through the store: the audit lines, the
#   epoch, the landings of the store and the `Locked` start error are the store's and are not here. What a write
#   changes is a row of `spent_tokens`, and the change a commit named is a token (`Optional[UInt64]`).
# - The settle behind a transaction in progress runs the revival on one `fork_join` thread while another thread, which
#   owns the other session, polls `pg_stat_activity` for the revival waiting and then ends its transaction.
# - The text of a refusal is the server's severity, message and SQLSTATE alone (komira's text has no table or constraint).
# - `a_stopped_store_answers_that_its_sessions_stopped` and `the_reading_session_is_made_again_after_it_is_lost` belong to
#   the store (its reader and its stop); a writer without a session answers a transaction as lost (here).
# - A copy of the migrated database (`CREATE DATABASE ... TEMPLATE`) is each test's database.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true
from std.time import sleep

from db_postgres.wire.pg_types import PgValue
from fork_join import ForkJoinBody, fork_join

from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.link import Link, Settled, State
from hostkeeper_coordinator_store.migrate import apply, checked, shipped
from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount, int4_at, int8_at, text_at
from hostkeeper_coordinator_store.writer import (
    OnceStatement,
    SessionWork,
    Tx,
    TxBody,
    TxWork,
    Writer,
    try_lock,
    try_lock_shared,
)
from hostkeeper_coordinator_store.writer_types import Fault, Halt, LEDGER_KEEP_SECS, WriteFail

comptime _LOST_TEXT = "the database session is lost"

# The bounds of the waits: a count of looks and the pause between two of them (no assertion reads a time).
comptime _TRIES = 5000
comptime _NAP = 0.005


def _dial(server: TestServer, db: String) raises -> Dial:
    return Dial.of(
        Dsn.parse(
            "host=127.0.0.1 port="
            + String(Int(server.port))
            + " user="
            + String(USER)
            + " password="
            + String(PASSWORD)
            + " dbname="
            + db
            + " sslmode=disable application_name="
            + db
        ),
        TIMEOUTS,
    )


def _template(server: TestServer) raises:
    server.create_database("tpl")
    var session = _dial(server, "tpl").connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


struct _Rig(Movable):
    """One writer on a copy of the migrated database, its link, and the dial it was made from."""

    var writer: Writer
    var link: Link
    var dial: Dial
    var db: String

    def __init__(out self, var writer: Writer, var link: Link, var dial: Dial, var db: String):
        self.writer = writer^
        self.link = link^
        self.dial = dial^
        self.db = db^


def _rig(server: TestServer, db: String) raises -> _Rig:
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    var dial = _dial(server, db)
    var link = Link(1)
    var statements = StatementCount()
    var session = dial.connect(statements, False)
    assert_true(try_lock_shared(session))
    return _Rig(Writer(dial.copy(), statements, session^, link), link^, dial^, db)


def _one(server: TestServer, db: String, sql: String) raises -> String:
    """The first column of the first row of `sql`."""
    return server.column(db, sql)[0]


def _database_now(server: TestServer, db: String) raises -> Int64:
    return Int64(Int(_one(server, db, "SELECT extract(epoch FROM now())::bigint::text")))


def _spent(server: TestServer, db: String) raises -> String:
    return _one(server, db, "SELECT count(*)::text FROM hostkeeper.spent_tokens")


def _ledger(server: TestServer, db: String) raises -> String:
    return _one(server, db, "SELECT count(*)::text FROM hostkeeper.tx_ledger")


struct _Insert(TxWork):
    """A write that inserts a row of `spent_tokens`."""

    var jti: String

    def __init__(out self, jti: String):
        self.jti = jti.copy()

    def run(mut self, mut tx: Tx) raises Halt:
        var params = List[PgValue]()
        params.append(PgValue.text(self.jti))
        _ = tx.execute("INSERT INTO spent_tokens (jti, until_unix) VALUES ($1, 1)", params)


struct _InsertNamed(TxBody):
    """A write that inserts a row of `spent_tokens` and names its change by `token`."""

    var jti: String
    var token: UInt64

    def __init__(out self, jti: String, token: UInt64):
        self.jti = jti.copy()
        self.token = token

    def run(mut self, mut tx: Tx) raises Halt -> Optional[UInt64]:
        var params = List[PgValue]()
        params.append(PgValue.text(self.jti))
        _ = tx.execute("INSERT INTO spent_tokens (jti, until_unix) VALUES ($1, 1)", params)
        return Optional[UInt64](self.token)


struct _Sql(TxWork):
    """A write that runs one statement."""

    var sql: String

    def __init__(out self, sql: String):
        self.sql = sql.copy()

    def run(mut self, mut tx: Tx) raises Halt:
        _ = tx.execute(self.sql, List[PgValue]())


struct _Reads(TxBody):
    """A write that reads, answering what the transaction read."""

    var answer: Int

    def __init__(out self):
        self.answer = 0

    def run(mut self, mut tx: Tx) raises Halt -> Optional[UInt64]:
        _ = tx.query_one("SELECT 1", List[PgValue]())
        var row = tx.query_one("SELECT 7::int", List[PgValue]())
        try:
            self.answer = Int(int4_at(row, 0, 0))
        except fail:
            raise Halt.pg(fail)
        var none = tx.query_opt("SELECT 1 WHERE false", List[PgValue]())
        var many = tx.query("SELECT generate_series(1, 3)", List[PgValue]())
        if none.__len__() != 0 or many.__len__() != 3:
            raise Halt.refuse("the rows are not what was asked")
        tx.batch("SELECT 1; SELECT 2")
        return Optional[UInt64]()


struct _Refuses(TxBody):
    """A body that refuses after a statement."""

    def __init__(out self):
        pass

    def run(mut self, mut tx: Tx) raises Halt -> Optional[UInt64]:
        _ = tx.execute("INSERT INTO spent_tokens (jti, until_unix) VALUES ('refused', 1)", List[PgValue]())
        raise Halt.refuse("the body refuses")


struct _EndsAndFails(TxBody):
    """A body whose statement is refused plainly and whose session the server ends before the rollback follows."""

    var server_port: Int
    var db: String
    var refusal: Optional[Halt]

    def __init__(out self, port: Int, db: String):
        self.server_port = port
        self.db = db.copy()
        self.refusal = Optional[Halt]()

    def run(mut self, mut tx: Tx) raises Halt -> Optional[UInt64]:
        var pid = Int(int4_at_halt(tx))
        self.refusal = Optional[Halt](_plain_refusal(tx))
        raise self.refusal.value().copy()


def int4_at_halt(mut tx: Tx) raises Halt -> Int32:
    try:
        return int4_at(tx.session.query_one("SELECT pg_backend_pid()", List[PgValue]()), 0, 0)
    except fail:
        raise Halt.pg(fail)


def _plain_refusal(mut tx: Tx) -> Halt:
    try:
        _ = tx.query_one("SELECT 1/0", List[PgValue]())
    except halt:
        return halt.copy()
    return Halt.refuse("the statement ran")


def _failed(mut writer: Writer, sql: String) raises -> WriteFail:
    """The failure of the write of `sql`; raises when it commits."""
    var work = _Sql(sql)
    var out = Optional[WriteFail]()
    try:
        writer.transact(Optional[UInt64](), work)
    except failure:
        out = Optional[WriteFail](failure.copy())
    if not out:
        raise Error("committed, and should not have: " + sql)
    return out.take()


def _insert(mut writer: Writer, jti: String) raises -> Optional[WriteFail]:
    """The failure of the write that inserts `jti`, none when it commits."""
    var work = _Insert(jti)
    try:
        writer.transact(Optional[UInt64](), work)
    except failure:
        return Optional[WriteFail](failure.copy())
    return Optional[WriteFail]()


def _end_session(server: TestServer, mut rig: _Rig) raises:
    """Ends the writer's session at the server, from a session of the test's own."""
    var work = _Pid()
    assert_true(rig.writer.with_session(work))
    server.execute(rig.db, "SELECT pg_terminate_backend(" + String(work.pid) + ")")


struct _Pid(SessionWork):
    var pid: Int

    def __init__(out self):
        self.pid = 0

    def run(mut self, mut session: Session):
        try:
            self.pid = session.backend_pid()
        except:
            self.pid = -1


def _revive(mut rig: _Rig):
    """What the store's revival does for one writer: asked for by the link, then run by the writer."""
    _ = rig.link.start_revival()
    rig.writer.revive()


# Proves: after the session is ended at the server a write finds it gone (lost), a write after that is refused at once as
# lost (the writer holds none), the link says it is lost, and a revival opens the session again and writes go on; a
# revival of a session that is up does nothing; each commit that landed made one row of the ledger, the refused ones none.
# Catches: a write that waits on a dead session, a revival that is never run, and a ledger row for a write that failed.
def test_a_lost_session_is_revived(server: TestServer) raises:
    var rig = _rig(server, "pgw_lost")
    assert_false(Bool(_insert(rig.writer, "1")))
    _revive(rig)
    assert_equal(rig.link.state(), State.UP, "a revival of a session that is up does nothing")
    _end_session(server, rig)
    var found = _insert(rig.writer, "2")
    assert_true(Bool(found))
    assert_equal(found.value().kind, WriteFail.LOST)
    assert_equal(rig.link.state(), State.LOST)
    assert_false(rig.writer.has_session())
    var at_once = _insert(rig.writer, "3")
    assert_true(Bool(at_once))
    assert_equal(String(at_once.value()), _LOST_TEXT)
    assert_equal(at_once.value().kind, WriteFail.LOST)
    assert_equal(_spent(server, "pgw_lost"), "1")
    assert_false(rig.link.unsettled())
    _revive(rig)
    assert_equal(rig.link.state(), State.UP)
    assert_true(rig.writer.has_session())
    assert_false(Bool(_insert(rig.writer, "4")))
    assert_equal(_spent(server, "pgw_lost"), "2")
    assert_equal(len(rig.link.take_settled()), 0)
    assert_equal(_ledger(server, "pgw_lost"), "2", "each commit that landed made a row of the ledger, the refused ones none")
    rig.writer.close()


# Proves: a revival finds a session that went away without a write finding it first: it asks one statement, sees the
# session gone, and opens it again.
# Catches: a store that is told it is up by a session nobody has asked since the server ended it.
def test_a_revival_finds_a_session_that_is_gone(server: TestServer) raises:
    var rig = _rig(server, "pgw_found")
    _end_session(server, rig)
    _revive(rig)
    assert_equal(rig.link.state(), State.UP)
    assert_true(rig.writer.has_session())
    assert_false(Bool(_insert(rig.writer, "1")))
    rig.writer.close()


# Proves: a statement the server refuses (a body that fails, a deferred check that fails at the COMMIT, a body that
# refuses on its own) is a refusal that keeps the session and writes nothing, and a transaction answers what its body
# reads.
# Catches: a refused statement that loses the session, or leaves half a transaction.
def test_a_refused_statement_keeps_the_session_and_writes_nothing(server: TestServer) raises:
    var rig = _rig(server, "pgw_refused")
    var failed = _failed(rig.writer, "INSERT INTO no_such_table VALUES (1)")
    assert_equal(failed.kind, WriteFail.REFUSED)
    assert_equal(String(failed), 'ERROR: relation "no_such_table" does not exist (SQLSTATE 42P01)')
    var deferred = _failed(
        rig.writer,
        "INSERT INTO enrollment_issued (request_id, round, serial, host_id, not_after, certificate_der) VALUES"
        " ('\\x01', 1, 1, 'h', 1, '\\x02')",
    )
    assert_equal(deferred.kind, WriteFail.REFUSED)
    assert_true(String(deferred).startswith('ERROR: insert or update on table "enrollment_issued"'), String(deferred))
    assert_equal(rig.link.state(), State.UP)
    var reads = _Reads()
    rig.writer.transact_naming(reads)
    assert_equal(reads.answer, 7)
    assert_equal(_one(server, "pgw_refused", "SELECT count(*)::text FROM hostkeeper.enrollment_issued"), "0")

    var refuses = _Refuses()
    var refusal = Optional[WriteFail]()
    try:
        rig.writer.transact_naming(refuses)
    except failure:
        refusal = Optional[WriteFail](failure.copy())
    assert_true(Bool(refusal))
    assert_equal(refusal.value().kind, WriteFail.REFUSED)
    assert_equal(String(refusal.value()), "the body refuses")
    assert_equal(_spent(server, "pgw_refused"), "0", "what the refusing body wrote is rolled back")
    assert_false(Bool(_insert(rig.writer, "after")))
    rig.writer.close()


# Proves: a statement whose bounded wait ran out (a lock another session holds past the session's lock timeout) is
# refused with the fixed words first and the server's after, nothing of the write lands, the session stays and the next
# write commits on it.
# Catches: a lock timeout told as a lost session, or a refusal with nothing to say that the session stays.
def test_a_wait_that_ran_out_is_refused_and_the_session_stays(server: TestServer) raises:
    var rig = _rig(server, "pgw_waited")
    var holder = rig.dial.connect(StatementCount(), False)
    holder.batch("BEGIN")
    holder.batch("LOCK TABLE spent_tokens IN ACCESS EXCLUSIVE MODE")
    rig.writer.fault.set(Fault.NONE)
    var session_work = _SetLock()
    assert_true(rig.writer.with_session(session_work))
    var failed = _failed(rig.writer, "INSERT INTO spent_tokens (jti, until_unix) VALUES ('x', 1)")
    assert_equal(failed.kind, WriteFail.REFUSED)
    assert_equal(
        String(failed),
        "a statement of this write ran out its bounded wait (for a lock another transaction held, or for its own run):"
        " nothing of it is written, and the session stays: ERROR: canceling statement due to lock timeout (SQLSTATE"
        " 55P03)",
    )
    holder.batch("ROLLBACK")
    assert_equal(rig.link.state(), State.UP)
    assert_false(Bool(_insert(rig.writer, "y")))
    assert_equal(_spent(server, "pgw_waited"), "1")
    rig.writer.close()


struct _SetLock(SessionWork):
    """Shortens the lock timeout of the writer's session."""

    def __init__(out self):
        pass

    def run(mut self, mut session: Session):
        try:
            session.batch("SET lock_timeout = '50ms'")
        except:
            pass  # cov: unreachable a session the test just used answers a SET


# Proves: a session lost while a refused statement is rolled back is lost, not refused: the caller is told it is lost and
# the writer revives.
# Catches: a refusal that keeps a session the server has already ended.
def test_a_session_lost_in_a_rollback_is_lost(server: TestServer) raises:
    var rig = _rig(server, "pgw_rollback")
    var body = _EndsAndFails(Int(server.port), "pgw_rollback")
    var pid_work = _Pid()
    assert_true(rig.writer.with_session(pid_work))
    server.execute("pgw_rollback", "SELECT 1")
    var tx = rig.writer.begin()
    var halted = _plain_refusal(tx)
    assert_equal(halted.kind, Halt.PG)
    server.execute("pgw_rollback", "SELECT pg_terminate_backend(" + String(pid_work.pid) + ", 10000)")
    var failure = rig.writer.halted(tx^, halted)
    assert_equal(failure.kind, WriteFail.LOST, String(failure))
    assert_equal(rig.link.state(), State.LOST)
    _revive(rig)
    assert_equal(rig.link.state(), State.UP)
    rig.writer.close()
    _ = body.db


# Proves: a commit whose COMMIT landed but whose answer was lost is refused to its caller as of unknown outcome with its
# transaction's id, is unsettled until the revival, and is then settled as landed with that id and the token of its change,
# taken once.
# Catches: a change that is in the database but is told to the caller as not made, and then forgotten.
def test_a_commit_that_landed_but_was_not_answered_is_settled_as_landed(server: TestServer) raises:
    var rig = _rig(server, "pgw_landed")
    rig.writer.fault.set(Fault.LOSE_AFTER_COMMIT)
    var body = _InsertNamed("landed", UInt64(42))
    var failed = Optional[WriteFail]()
    try:
        rig.writer.transact_naming(body)
    except failure:
        failed = Optional[WriteFail](failure.copy())
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, WriteFail.UNKNOWN)
    assert_true(failed.value().id.byte_length() > 0)
    assert_true(rig.link.unsettled())
    assert_equal(rig.link.state(), State.LOST)
    _revive(rig)
    assert_false(rig.link.unsettled())
    assert_equal(rig.link.state(), State.UP)
    var landings = rig.link.take_settled()
    assert_equal(len(landings), 1)
    assert_true(landings[0].landed)
    assert_equal(landings[0].id, failed.value().id)
    assert_true(landings[0].change.value() == UInt64(42))
    assert_equal(
        _one(server, "pgw_landed", "SELECT count(*)::text FROM hostkeeper.tx_ledger WHERE id = '" + landings[0].id + "'"),
        "1",
        "the id is the row the transaction itself inserted, and settling made no second",
    )
    assert_equal(_spent(server, "pgw_landed"), "1")
    assert_equal(len(rig.link.take_settled()), 0, "a landing is taken once")
    rig.writer.close()


# Proves: a commit that was lost before it landed (the session ended while its COMMIT ran) is settled as not landed:
# nothing of it is in the database, and the settle took its id, so it can never land.
# Catches: a change taken as made that the database does not hold.
def test_a_commit_that_did_not_land_is_settled_as_not_landed(server: TestServer) raises:
    var rig = _rig(server, "pgw_notlanded")
    server.execute(
        "pgw_notlanded",
        "SET search_path TO hostkeeper; CREATE FUNCTION test_die() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM"
        " pg_terminate_backend(pg_backend_pid(), 60000); RETURN NULL; END $$; CREATE CONSTRAINT TRIGGER test_die AFTER"
        " INSERT ON tx_ledger DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION test_die()",
    )
    var body = _InsertNamed("never", UInt64(1))
    var failed = Optional[WriteFail]()
    try:
        rig.writer.transact_naming(body)
    except failure:
        failed = Optional[WriteFail](failure.copy())
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, WriteFail.UNKNOWN)
    assert_true(rig.link.unsettled())
    server.execute(
        "pgw_notlanded", "SET search_path TO hostkeeper; DROP TRIGGER test_die ON tx_ledger; DROP FUNCTION test_die()"
    )
    _revive(rig)
    var landings = rig.link.take_settled()
    assert_equal(len(landings), 1)
    assert_false(landings[0].landed)
    assert_equal(_spent(server, "pgw_notlanded"), "0")
    assert_equal(
        _one(server, "pgw_notlanded", "SELECT count(*)::text FROM hostkeeper.tx_ledger WHERE id = '" + landings[0].id + "'"),
        "1",
        "settling took the id, so the transaction can never land",
    )
    assert_false(Bool(_insert(rig.writer, "later")))
    rig.writer.close()


# Proves: a COMMIT that is cancelled (in place of it, a statement the server cancels) may have landed all the same: it is
# of unknown outcome, the session is dropped, and the revival settles it, here as not landed.
# Catches: a cancelled COMMIT told to the caller as a refusal, so a change that may have landed is made again.
def test_a_commit_that_was_cancelled_is_of_unknown_outcome(server: TestServer) raises:
    var rig = _rig(server, "pgw_cancel")
    rig.writer.fault.set(Fault.CANCEL_AT_COMMIT)
    var body = _InsertNamed("cancelled", UInt64(5))
    var failed = Optional[WriteFail]()
    try:
        rig.writer.transact_naming(body)
    except failure:
        failed = Optional[WriteFail](failure.copy())
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, WriteFail.UNKNOWN)
    assert_equal(String(failed.value()), "ERROR: canceling statement due to user request (SQLSTATE 57014)")
    assert_equal(rig.link.state(), State.LOST)
    _revive(rig)
    var landings = rig.link.take_settled()
    assert_equal(len(landings), 1)
    assert_false(landings[0].landed)
    assert_true(landings[0].change.value() == UInt64(5))
    assert_equal(_spent(server, "pgw_cancel"), "0")
    rig.writer.close()


struct _Settling(Movable):
    """The two sessions of the settle test: the writer revives on one thread while the other ends the transaction."""

    var writer: Writer
    var other: Session
    var monitor: Session
    var failure: String
    var link: Link

    def __init__(out self, var writer: Writer, var other: Session, var monitor: Session, var link: Link):
        self.writer = writer^
        self.other = other^
        self.monitor = monitor^
        self.failure = String()
        self.link = link^


struct _Behind(ForkJoinBody):
    """Thread 0 runs the revival of a commit whose id another session's transaction is inserting; thread 1 sees the revival
    wait for that transaction and ends it."""

    var cell: ArcPointer[_Settling]
    var db: String
    var commit: Bool

    def __init__(out self, var cell: ArcPointer[_Settling], db: String, commit: Bool):
        self.cell = cell^
        self.db = db.copy()
        self.commit = commit

    def run(self, tid: Int) raises:
        if tid == 0:
            _ = self.cell[].link.start_revival()
            self.cell[].writer.revive()
            return
        var seen = False
        for _ in range(_TRIES):
            var waiting = text_at(
                self.cell[].monitor.query_one(
                    "SELECT count(*)::text FROM pg_stat_activity WHERE datname = '"
                    + self.db
                    + "' AND wait_event_type = 'Lock' AND query LIKE 'INSERT INTO tx_ledger%'",
                    List[PgValue](),
                ),
                0,
                0,
            )
            if waiting != "0":
                seen = True
                break
            sleep(_NAP)
        if not seen:
            self.cell[].failure = "the revival never waited for the transaction in progress"
        if self.commit:
            self.cell[].other.batch("COMMIT")
        else:
            self.cell[].other.batch("ROLLBACK")


def _settled_behind_a_transaction_in_progress(server: TestServer, db: String, commit: Bool) raises -> Bool:
    """A commit of unknown outcome of an id, settled at a revival while another session's transaction that inserted the
    id is still in progress; that session then commits when `commit`, else rolls back. Answers whether the settle found it
    landed. The revival waits for the other transaction at the unique index, and the test ends it when it sees the
    revival wait, not after a time."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    var dial = _dial(server, db)
    var link = Link(1)
    var statements = StatementCount()
    var first = dial.connect(statements, False)
    assert_true(try_lock_shared(first))
    var writer = Writer(dial.copy(), statements, first^, link)
    var other = dial.connect(StatementCount(), False)
    var id = text_at(other.query_one("SELECT gen_random_uuid()::text", List[PgValue]()), 0, 0)
    other.batch("BEGIN")
    other.batch("INSERT INTO tx_ledger (id, at_unix) VALUES ('" + id + "', 1)")
    writer.lose_unknown(id, _database_now(server, db))
    var monitor = dial.connect(StatementCount(), False)
    var cell = ArcPointer[_Settling](_Settling(writer^, other^, monitor^, link.copy()))
    var body = _Behind(cell.copy(), db, commit)
    fork_join(body, 2)
    assert_equal(cell[].failure, "")
    assert_equal(cell[].link.state(), State.UP)
    var landings = cell[].link.take_settled()
    assert_equal(len(landings), 1)
    assert_equal(landings[0].id, id)
    var landed = landings[0].landed
    cell[].writer.close()
    return landed


# Proves: a commit of unknown outcome whose transaction is still in progress on another session when the revival looks is
# settled as landed once that transaction commits: the revival waits for it instead of reading the ledger before it is there.
# Catches: a settle by a plain read of the ledger, which finds nothing while the first backend is still finishing its
# COMMIT, calls the commit lost, and lets a second coordinator redo it.
def test_a_settle_waits_for_the_transaction_in_progress_and_finds_it_landed(server: TestServer) raises:
    assert_true(_settled_behind_a_transaction_in_progress(server, "pgw_behind_commit", True))


# Proves: the same wait, with the other transaction rolled back, settles the commit as not landed.
# Catches: a settle that calls a rolled-back transaction landed.
def test_a_settle_behind_a_transaction_that_rolls_back_finds_it_not_landed(server: TestServer) raises:
    assert_false(_settled_behind_a_transaction_in_progress(server, "pgw_behind_roll", False))


# Proves: a commit of unknown outcome that began longer ago than the ledger keeps its rows, and whose row is gone, is not
# settled as not landed (the purge may have removed the row of a commit that landed): the writer stays lost with the
# commit unsettled and no row is made for it; and the same old commit whose row is still there is settled as landed.
# Catches: a settle that reads a purged row as never landed, so a landed change is never taken and its pending change is
# committed twice.
def test_a_commit_older_than_the_ledger_keeps_is_not_settled_as_not_landed(server: TestServer) raises:
    var rig = _rig(server, "pgw_old")
    var id = "00000000-0000-0000-0000-0000000000aa"
    rig.writer.lose_unknown(id, 1)
    _revive(rig)
    assert_equal(rig.link.state(), State.LOST)
    assert_true(rig.link.unsettled(), "the commit stays unsettled")
    assert_equal(len(rig.link.take_settled()), 0)
    assert_equal(
        _one(server, "pgw_old", "SELECT count(*)::text FROM hostkeeper.tx_ledger WHERE id = '" + id + "'"),
        "0",
        "no row is made for a commit that may have landed",
    )
    server.execute("pgw_old", "INSERT INTO hostkeeper.tx_ledger (id, at_unix) VALUES ('" + id + "', 1)")
    _revive(rig)
    assert_equal(rig.link.state(), State.UP)
    var landings = rig.link.take_settled()
    assert_equal(len(landings), 1)
    assert_true(landings[0].landed, "a row that is there is an answer")
    assert_equal(LEDGER_KEEP_SECS, 3600)
    rig.writer.close()


# Proves: a revival that finds the lock held exclusively by another session, or the database refusing the connection, or
# not making commits durable, or the ledger unwritable, leaves the writer lost and tries again at the next heartbeat; once
# the cause is gone the writer is up again and the commit that waited is settled.
# Catches: a store that gives up after one failed revival, or that comes up without the lock.
def test_a_revival_that_cannot_be_made_is_tried_again(server: TestServer) raises:
    var rig = _rig(server, "pgw_again")
    _end_session(server, rig)
    var first = _insert(rig.writer, "1")
    assert_true(Bool(first))

    # Another session holds the lock.
    var holder = rig.dial.connect(StatementCount(), False)
    assert_true(try_lock(holder))
    _revive(rig)
    assert_equal(rig.link.state(), State.LOST)
    holder.batch("SELECT pg_advisory_unlock_all()")
    holder.close()

    # The database does not take connections.
    server.execute("postgres", 'ALTER DATABASE "pgw_again" ALLOW_CONNECTIONS false')
    _revive(rig)
    assert_equal(rig.link.state(), State.LOST)
    server.execute("postgres", 'ALTER DATABASE "pgw_again" ALLOW_CONNECTIONS true')

    # The database no longer makes commits durable.
    server.execute("postgres", 'ALTER DATABASE "pgw_again" SET synchronous_commit = off')
    _revive(rig)
    assert_equal(rig.link.state(), State.LOST)
    server.execute("postgres", 'ALTER DATABASE "pgw_again" RESET synchronous_commit')

    # The ledger cannot be written, and a commit waits to be settled in it.
    rig.writer.lose_unknown("00000000-0000-0000-0000-000000000001", _database_now(server, "pgw_again"))
    server.execute("pgw_again", "ALTER TABLE hostkeeper.tx_ledger RENAME TO tx_ledger_away")
    _revive(rig)
    assert_equal(rig.link.state(), State.LOST)
    assert_true(rig.link.unsettled(), "the commit stays to be settled")
    server.execute("pgw_again", "ALTER TABLE hostkeeper.tx_ledger_away RENAME TO tx_ledger")

    _revive(rig)
    assert_equal(rig.link.state(), State.UP)
    var landings = rig.link.take_settled()
    assert_equal(len(landings), 1)
    assert_false(landings[0].landed, "no transaction of that id ever began")
    assert_false(Bool(_insert(rig.writer, "2")))
    rig.writer.close()


# Proves: an ordinary commit deletes the ledger's rows that began more than an hour before it, both one long gone and one
# a minute past the hour, and keeps a row a minute old and its own: the ledger holds exactly those two after it.
# Catches: a purge that never runs, so the ledger grows with every commit, and one that deletes rows still inside the
# hour, so a recent commit of unknown outcome is settled as not landed.
def test_a_commit_deletes_the_ledger_rows_older_than_an_hour_and_keeps_the_rest(server: TestServer) raises:
    var rig = _rig(server, "pgw_purge")
    var long_gone = "00000000-0000-0000-0000-0000000000b1"
    var past_the_hour = "00000000-0000-0000-0000-0000000000b2"
    var recent = "00000000-0000-0000-0000-0000000000b3"
    server.execute(
        "pgw_purge",
        "DELETE FROM hostkeeper.tx_ledger; INSERT INTO hostkeeper.tx_ledger (id, at_unix) VALUES ('"
        + long_gone
        + "', 1), ('"
        + past_the_hour
        + "', extract(epoch FROM now())::bigint - 3660), ('"
        + recent
        + "', extract(epoch FROM now())::bigint - 60)",
    )
    assert_false(Bool(_insert(rig.writer, "purging")))
    var ids = server.column("pgw_purge", "SELECT id::text FROM hostkeeper.tx_ledger ORDER BY at_unix, id")
    assert_equal(len(ids), 2, "the recent row and the commit's own")
    assert_equal(ids[0], recent, "the recent row is kept")
    assert_true(ids[1] != long_gone and ids[1] != past_the_hour and ids[1] != recent, "the other row is the commit's own")
    rig.writer.close()


struct _Autocommit(OnceStatement):
    """One statement that commits on its own."""

    var sql: String
    var changed: UInt64

    def __init__(out self, sql: String):
        self.sql = sql.copy()
        self.changed = 0

    def run(mut self, mut session: Session) raises Fail:
        self.changed = session.execute(self.sql, List[PgValue]())


def _once(mut writer: Writer, sql: String) raises -> Optional[WriteFail]:
    var statement = _Autocommit(sql)
    try:
        writer.once(statement)
    except failure:
        return Optional[WriteFail](failure.copy())
    return Optional[WriteFail]()


# Proves: a statement run outside a transaction commits on its own and leaves no row of the ledger; a refusal keeps the
# session; a session the server ended is lost by it and the writer then answers at once that it is lost.
# Catches: a heartbeat's write that leaves a ledger row for every beat, or a refused one that loses the session.
def test_a_statement_outside_a_transaction_commits_alone_and_a_loss_is_a_loss(server: TestServer) raises:
    var rig = _rig(server, "pgw_once")
    assert_false(Bool(_once(rig.writer, "INSERT INTO spent_tokens (jti, until_unix) VALUES ('beat', 1)")))
    assert_equal(_spent(server, "pgw_once"), "1")
    assert_equal(_ledger(server, "pgw_once"), "0", "no row of the ledger for a statement of its own")
    var refused = _once(rig.writer, "SELECT 1/0")
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, WriteFail.REFUSED)
    assert_equal(String(refused.value()), "ERROR: division by zero (SQLSTATE 22012)")
    assert_equal(rig.link.state(), State.UP)
    _end_session(server, rig)
    var lost = _once(rig.writer, "SELECT 1")
    assert_true(Bool(lost))
    assert_equal(lost.value().kind, WriteFail.LOST)
    assert_equal(rig.link.state(), State.LOST)
    var again = _once(rig.writer, "SELECT 1")
    assert_equal(String(again.value()), _LOST_TEXT)
    var no_session = _SetLock()
    assert_false(rig.writer.with_session(no_session), "a writer without a session runs no work on it")
    rig.writer.close()


def _lock_holders_become(mut watcher: Session, count: Int) raises:
    """Waits, a bounded number of polls, until the advisory locks of the database are held by `count` sessions other
    than `watcher`: a session's server process lets go of its locks when it ends, which is after the client's `close`
    returns."""
    for _ in range(_TRIES):
        var held = text_at(
            watcher.query_one(
                "SELECT count(DISTINCT pid)::text FROM pg_locks WHERE locktype = 'advisory' AND database = (SELECT oid"
                " FROM pg_database WHERE datname = current_database()) AND pid <> pg_backend_pid()",
                List[PgValue](),
            ),
            0,
            0,
        )
        if held == String(count):
            return
        sleep(_NAP)
    raise Error("the advisory locks never came to be held by " + String(count) + " other sessions")


# Proves: an update of the lease from a session that does not hold the coordinator's advisory lock is refused with the
# fence's message; the same session, once it holds the lock, can make it, and can take the lock only once the writer has
# let go of it; two writers hold the lock together, an exclusive taker is refused while either runs and has it once both
# are closed; and a writer is told the lock is held when a session holds it exclusively.
# Catches: a deposed coordinator that could still commit, a fence keyed to another lock than the one the writer takes, and a
# second coordinator that cannot start beside the first.
def test_the_lock_fences_the_lease_and_coordinators_share_it(server: TestServer) raises:
    var rig = _rig(server, "pgw_fence")
    var client = rig.dial.connect(StatementCount(), False)
    var bump = 'UPDATE hostkeeper."lease" SET commits = commits + 1'
    var fenced = Optional[Fail]()
    try:
        _ = client.execute(bump, List[PgValue]())
    except e:
        fenced = Optional[Fail](e.copy())
    assert_true(Bool(fenced))
    assert_equal(
        String(fenced.value()),
        "ERROR: this session does not hold the coordinator's lock of the database (SQLSTATE 55000)",
    )
    assert_false(try_lock(client), "the writer holds the lock")
    var second_session = rig.dial.connect(StatementCount(), False)
    assert_true(try_lock_shared(second_session), "a second coordinator holds it beside the first")
    rig.writer.close()
    _lock_holders_become(client, 1)
    assert_false(try_lock(client), "one holder is left")
    second_session.close()
    _lock_holders_become(client, 0)
    assert_true(try_lock(client), "the lock is free once both are closed")
    assert_equal(client.execute(bump, List[PgValue]()), UInt64(1))
    var third = rig.dial.connect(StatementCount(), False)
    assert_false(try_lock_shared(third), "an exclusive holder refuses a coordinator")
    client.close()
    _lock_holders_become(third, 0)
    assert_true(try_lock_shared(third), "and the lock is free once the exclusive holder is closed")


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_a_lost_session_is_revived(server)
    test_a_revival_finds_a_session_that_is_gone(server)
    test_a_refused_statement_keeps_the_session_and_writes_nothing(server)
    test_a_wait_that_ran_out_is_refused_and_the_session_stays(server)
    test_a_session_lost_in_a_rollback_is_lost(server)
    test_a_commit_that_landed_but_was_not_answered_is_settled_as_landed(server)
    test_a_commit_that_did_not_land_is_settled_as_not_landed(server)
    test_a_commit_that_was_cancelled_is_of_unknown_outcome(server)
    test_a_settle_waits_for_the_transaction_in_progress_and_finds_it_landed(server)
    test_a_settle_behind_a_transaction_that_rolls_back_finds_it_not_landed(server)
    test_a_commit_older_than_the_ledger_keeps_is_not_settled_as_not_landed(server)
    test_a_revival_that_cannot_be_made_is_tried_again(server)
    test_a_commit_deletes_the_ledger_rows_older_than_an_hour_and_keeps_the_rest(server)
    test_a_statement_outside_a_transaction_commits_alone_and_a_loss_is_a_loss(server)
    test_the_lock_fences_the_lease_and_coordinators_share_it(server)
    server.stop()
