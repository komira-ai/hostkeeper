# =============================================================================
# test_pg_lost.mojo -- the Postgres store when its sessions are lost: a revival, a commit of unknown outcome and how it is
# settled, a revival that cannot be made, the reading session made again, the purge of the ledger every commit makes, and the
# bounded waits of a commit.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/lost.rs (`a_lost_session_is_revived`, `a_commit_that_landed_
# but_was_not_answered_is_settled_as_landed`, `a_commit_that_did_not_land_is_settled_as_not_landed`, `a_store_whose_epoch_was_
# raised_meanwhile_is_revived`, `a_commit_older_than_the_ledger_keeps_is_not_settled_as_not_landed`, `a_revival_that_cannot_
# be_made_is_tried_again`, `a_stopped_store_answers_that_its_sessions_stopped`, `the_reading_session_is_made_again_after_it_
# is_lost`, `a_commit_deletes_the_ledger_rows_older_than_an_hour_and_keeps_the_rest`) and waits.rs (`a_commit_purges_around_
# the_ledger_rows_another_transaction_holds`, `a_commit_purges_at_most_a_batch_of_the_ledger_the_oldest_first`, `a_commit_
# whose_commit_is_cancelled_is_of_unknown_outcome`, `a_write_whose_lock_wait_runs_out_is_refused_with_what_it_waited_for`).
#
# Differences from the Rust tests:
# - The fault a commit meets (`Fault::LoseAfterCommit`, `CancelAtCommit`) and the loss of a commit of an id of the test's own
#   (`lose_unknown`) are set on the writer of the pool by a job run on it; the store of these tests has a pool of one writing
#   session, so the writer the job runs on is the one the next commit takes.
# - A revival runs on the caller (`Postgres.revive` returns when the sessions are made again), so no test waits for it.
# - `a_settle_waits_for_the_transaction_in_progress_and_finds_it_landed` and its rollback twin, `a_refused_statement_keeps_the_
#   session_and_writes_nothing`, `a_session_lost_in_a_rollback_is_lost` and `a_statement_alone_whose_lock_wait_runs_out_is_
#   refused_and_keeps_the_session` run a transaction or a statement of the writer itself (`Store::write`, `on_writer`), which is
#   the writer's and is ported in test_pg_writer.mojo with the writer in hand; the two heartbeat tests of waits.rs need the
#   enrollment farm.
# - The alerts the Rust tests find in the log (`store_unreachable`, `the database session is back`) are not asserted: the log is
#   not captured.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true
from std.time import sleep

from db_postgres.wire.pg_types import PgValue

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.audit import AuditEntry, AuditLine
from hostkeeper_coordinator_store.backend import Health
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.conformance_data import lines, rich_ops, ring
from hostkeeper_coordinator_store.database_error import DatabaseError
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS, Timeouts
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, Shipped, apply, checked, shipped
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.pool import WriterJob
from hostkeeper_coordinator_store.postgres import Postgres, Started, open_store, open_store_with
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount, text_at
from hostkeeper_coordinator_store.writer import Writer
from hostkeeper_coordinator_store.writer_types import Fault, LOCK_KEY

comptime _TRIES = 5000
comptime _NAP = 0.002
comptime LOST = "database:database: the database session is lost"

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime NEWEST = 35


def _dsn(server: TestServer, db: String) raises -> Dsn:
    return Dsn.parse(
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
    )


def _dial(server: TestServer, db: String) raises -> Dial:
    return Dial.of(_dsn(server, db), TIMEOUTS)


def _options() -> Options:
    return Options(
        4, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", 30_000, Timing.of(30, 30)
    )


def _template(server: TestServer) raises:
    """The database `tpl` with every migration applied, which each test copies."""
    server.create_database("tpl")
    var runner = MigrateSession(_dial(server, "tpl").connect(StatementCount(), False))
    _ = apply(runner, checked(shipped()))


def _clone(server: TestServer, db: String) raises:
    """The database `db`, a copy of the migrated template, with the store's schema first on its search path."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _bare(server: TestServer, db: String) raises:
    """The database `db` with nothing in it, as the release before's runner finds a new one."""
    server.create_database(db)
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _start(server: TestServer, db: String, holder: String) raises -> Started[SettableClock]:
    """The store opened on `db`, as a start opens it."""
    return open_store(_dsn(server, db), _options(), holder, AT, SettableClock(SPENT_NOW))


def _fresh(server: TestServer, db: String, holder: String = "coordinator") raises -> Started[SettableClock]:
    """A copy of the template named `db`, and the store opened on it."""
    _clone(server, db)
    return _start(server, db, holder)


def _start_error(server: TestServer, db: String, holder: String) raises -> DatabaseError:
    """The refusal of a start on `db`."""
    var error = Optional[DatabaseError]()
    var dsn = _dsn(server, db)
    try:
        _ = open_store(dsn, _options(), holder, AT, SettableClock(SPENT_NOW))
    except e:
        error = Optional[DatabaseError](e^)
    if not error:
        raise Error("the start of " + holder + " was not refused")
    return error.take()


def _prefix(count: Int) -> List[Shipped]:
    """The first `count` migrations: the set of a release that ships no more."""
    var all = shipped()
    var out = List[Shipped]()
    for i in range(count):
        out.append(all[i].copy())
    return out^


def _joined(values: List[String]) -> String:
    var out = String()
    for i in range(len(values)):
        if i > 0:
            out += ","
        out += values[i]
    return out^


def _col(server: TestServer, db: String, sql: String) raises -> String:
    """The first column of every row `sql` answers, comma separated."""
    return _joined(server.column(db, sql))


def _one(server: TestServer, db: String, sql: String) raises -> String:
    return server.column(db, sql)[0]


def _range(first: Int, last: Int) -> String:
    var out = String()
    for n in range(first, last + 1):
        if n > first:
            out += ","
        out += String(n)
    return out^


def _versions(server: TestServer, db: String) raises -> String:
    return _col(server, db, "SELECT version::text FROM hostkeeper.schema_version ORDER BY schema_version.version")


def _refuses(server: TestServer, db: String, sql: String) raises -> Bool:
    """Whether the server refuses `sql`."""
    try:
        server.execute(db, sql)
    except:
        return True
    return False


def _ran(runner_set: List[Int]) -> String:
    var out = String()
    for i in range(len(runner_set)):
        if i > 0:
            out += ","
        out += String(runner_set[i])
    return out^


def _opts(pool: Int, gate_wait: Int) -> Options:
    return Options(
        pool, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", gate_wait, Timing.of(30, 30)
    )


def _store(
    server: TestServer, db: String, holder: String = "coordinator", pool: Int = 4, timeouts: Timeouts = TIMEOUTS
) raises -> Postgres[SettableClock]:
    """A copy of the template named `db`, and its store opened with `pool` writing sessions and the bounded waits."""
    _clone(server, db)
    return _again(server, db, holder, pool, timeouts)


def _again(
    server: TestServer, db: String, holder: String, pool: Int = 4, timeouts: Timeouts = TIMEOUTS
) raises -> Postgres[SettableClock]:
    var started = open_store_with(_dsn(server, db), timeouts, _opts(pool, 30_000), holder, AT, SettableClock(SPENT_NOW))
    return started.store.copy()


def _short() -> Timeouts:
    """Waits short enough that a write which waits for a lock the test holds is refused within the test, and long enough
    that a write which waits for nothing never meets them."""
    return Timeouts(connect=5000, statement=2000, lock=500, tcp=5000)


def _line(store: Postgres[SettableClock], seq: UInt64) raises:
    var change = Commit()
    change.audit = lines(seq, seq)
    store.commit(change)


def _seqs(server: TestServer, db: String) raises -> String:
    return _col(server, db, "SELECT seq::text FROM hostkeeper.audit ORDER BY audit.seq")


def _ledger(server: TestServer, db: String) raises -> String:
    return _one(server, db, "SELECT count(*)::text FROM hostkeeper.tx_ledger")


def _now(server: TestServer, db: String) raises -> Int64:
    return Int64(Int(_one(server, db, "SELECT extract(epoch FROM now())::bigint::text")))


def _end_sessions(server: TestServer, db: String) raises:
    """Ends every session on `db` but this one, and waits until none is left."""
    server.execute(
        "postgres",
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '"
        + db
        + "' AND pid <> pg_backend_pid()",
    )
    for _ in range(_TRIES):
        var left = server.column(
            "postgres",
            "SELECT count(*)::text FROM pg_stat_activity WHERE datname = '" + db + "' AND pid <> pg_backend_pid()",
        )[0]
        if left == "0":
            return
        sleep(_NAP)
    raise Error("the sessions of " + db + " did not end")


struct _SetFault(WriterJob):
    var fault: Fault

    def __init__(out self, fault: Fault):
        self.fault = fault

    def run(mut self, mut writer: Writer):
        writer.fault.set(self.fault)


struct _LoseUnknown(WriterJob):
    var id: String
    var begun: Int64

    def __init__(out self, id: String, begun: Int64):
        self.id = id.copy()
        self.begun = begun

    def run(mut self, mut writer: Writer):
        writer.lose_unknown(self.id, self.begun)


def _fault(store: Postgres[SettableClock], fault: Fault) raises:
    var job = _SetFault(fault)
    var core = store.core()
    assert_true(core[].pool.call(job))


def _lose_unknown(store: Postgres[SettableClock], id: String, begun: Int64) raises:
    var job = _LoseUnknown(id, begun)
    var core = store.core()
    assert_true(core[].pool.call(job))


def _text_of_commit(store: Postgres[SettableClock], seq: UInt64) raises -> String:
    """The refusal of the commit of line `seq`, empty when it is made."""
    try:
        _line(store, seq)
    except e:
        return String(e)
    return String()


def _ops_change(first: UInt64, last: UInt64) raises -> Commit:
    """A change of the operations state and its audit lines `first` to `last`."""
    var change = Commit()
    var after = rich_ops()
    after.audit = ring(lines(first, last))
    change.ops = Optional[Pair[OpsState]](Pair[OpsState](OpsState(), after^))
    change.audit = lines(first, last)
    return change^


# Proves: after the store's sessions are ended every write is refused at once as lost (a commit, a spend, a load), the store
# says it is lost, a revival opens the sessions again, and writes go on, nothing written meanwhile; each commit made one row of
# the ledger.
# Catches: a write that waits on a dead session, a revival that is never asked for, and a store that comes back on another
# epoch.
def test_a_lost_session_is_revived(server: TestServer) raises:
    var store = _store(server, "lost_revived", "lost")
    _line(store, 1)
    assert_true(store.health() == Health.UP)
    store.revive()
    assert_true(store.health() == Health.UP, "a revival of a session that is up does nothing")

    _end_sessions(server, "lost_revived")
    assert_true(_text_of_commit(store, 2).byte_length() > 0, "the commit finds the session gone")
    assert_true(store.health() == Health.LOST)
    assert_equal(_text_of_commit(store, 3), LOST)
    var load_text = String()
    try:
        _ = store.load()
    except e:
        load_text = String(e)
    assert_equal(load_text, LOST)
    var spend_text = String()
    try:
        store.spend("j", 10, 1)
    except e:
        spend_text = String(e)
    assert_equal(spend_text, LOST)
    assert_equal(_seqs(server, "lost_revived"), "1")
    assert_false(store.unsettled())

    var epoch = store.epoch().value()
    store.revive()
    assert_true(store.health() == Health.UP)
    assert_equal(store.epoch().value(), epoch)
    _line(store, 4)
    assert_equal(_seqs(server, "lost_revived"), "1,4")
    assert_equal(store.last_seq(), 4)
    assert_equal(len(store.take_landings()), 0)
    assert_equal(_ledger(server, "lost_revived"), "2", "each commit that landed made a row of the ledger, the refused ones none")
    store.stop()


# Proves: a commit whose `COMMIT` landed but whose answer was lost is refused to its caller, is unsettled until the revival, and
# is then settled as landed with its id and its audit lines, taken once.
# Catches: a change that is in the database but is told to the caller as not made, and then forgotten.
def test_a_commit_that_landed_but_was_not_answered_is_settled_as_landed(server: TestServer) raises:
    var store = _store(server, "lost_landed", "landed", 1)
    _fault(store, Fault.LOSE_AFTER_COMMIT)
    var change = _ops_change(1, 2)
    var refused = False
    try:
        store.commit(change)
    except e:
        refused = True
    assert_true(refused)
    assert_true(store.unsettled())
    assert_true(store.health() == Health.LOST)
    store.revive()
    assert_false(store.unsettled())
    assert_true(store.health() == Health.UP)
    var landings = store.take_landings()
    assert_equal(len(landings), 1)
    assert_true(landings[0].landed)
    assert_equal(
        _one(server, "lost_landed", "SELECT count(*)::text FROM hostkeeper.tx_ledger WHERE id = '" + landings[0].id + "'"),
        "1",
        "the id is the row the transaction itself inserted, and settling made no second",
    )
    assert_equal(len(landings[0].lines()), 2)
    assert_equal(_seqs(server, "lost_landed"), "1,2")
    assert_equal(_one(server, "lost_landed", "SELECT service FROM hostkeeper.\"services\" ORDER BY service"), "kbf")
    assert_equal(len(store.take_landings()), 0, "a landing is taken once")
    store.stop()


# Proves: a commit that was lost before it landed (the session ended while its `COMMIT` ran) is settled as not landed: nothing
# of it is in the database, and its audit lines are not given back.
# Catches: a change taken into memory that the database does not hold.
def test_a_commit_that_did_not_land_is_settled_as_not_landed(server: TestServer) raises:
    var store = _store(server, "lost_notlanded", "not-landed", 1)
    server.execute(
        "lost_notlanded",
        "CREATE FUNCTION test_die() RETURNS trigger LANGUAGE plpgsql AS $$ "
        "BEGIN PERFORM pg_terminate_backend(pg_backend_pid(), 60000); RETURN NULL; END $$; "
        "CREATE CONSTRAINT TRIGGER test_die AFTER INSERT ON tx_ledger DEFERRABLE INITIALLY DEFERRED "
        "FOR EACH ROW EXECUTE FUNCTION test_die()",
    )
    assert_true(_text_of_commit(store, 1).byte_length() > 0)
    assert_true(store.unsettled())
    server.execute("lost_notlanded", "DROP TRIGGER test_die ON tx_ledger; DROP FUNCTION test_die()")
    store.revive()
    var landings = store.take_landings()
    assert_equal(len(landings), 1)
    assert_false(landings[0].landed)
    assert_equal(len(landings[0].lines()), 0)
    assert_equal(_seqs(server, "lost_notlanded"), "")
    assert_equal(
        _one(
            server, "lost_notlanded", "SELECT count(*)::text FROM hostkeeper.tx_ledger WHERE id = '" + landings[0].id + "'"
        ),
        "1",
        "settling took the id, so the transaction can never land",
    )
    _line(store, 2)
    assert_equal(_seqs(server, "lost_notlanded"), "2")
    store.stop()


# Proves: a coordinator that started while this one's session was lost, and so raised the epoch, does not stop it: the revival
# brings the session back and writes go on beside the other.
# Catches: a coordinator that exits when another starts, which makes a start-first update stop the instance that is still
# serving.
def test_a_store_whose_epoch_was_raised_meanwhile_is_revived(server: TestServer) raises:
    var store = _store(server, "lost_epoch", "first")
    var epoch = store.epoch().value()
    _end_sessions(server, "lost_epoch")
    assert_true(_text_of_commit(store, 1).byte_length() > 0)
    var other = _again(server, "lost_epoch", "other")
    assert_equal(other.epoch().value(), epoch + 1)
    store.revive()
    assert_true(store.health() == Health.UP)
    _line(store, 2)
    _line(other, 3)
    assert_equal(_seqs(server, "lost_epoch"), "2,3")
    store.stop()
    other.stop()


# Proves: a commit of unknown outcome that began longer ago than the ledger keeps its rows, and whose row is gone, is not
# settled as not landed (the purge may have removed the row of a commit that landed): the store stays lost with the commit
# unsettled and no row is made for it; and the same old commit whose row is still there is settled as landed.
# Catches: a settle that reads a purged row as "never landed", so a landed change is never taken into memory and its pending
# change is committed twice.
def test_a_commit_older_than_the_ledger_keeps_is_not_settled_as_not_landed_at_the_store(server: TestServer) raises:
    var store = _store(server, "lost_old", "old")
    var id = "00000000-0000-0000-0000-0000000000aa"
    _lose_unknown(store, id, 1)
    store.revive()
    assert_true(store.health() == Health.LOST)
    assert_true(store.unsettled(), "the commit stays unsettled")
    assert_equal(len(store.take_landings()), 0)
    assert_equal(
        _one(server, "lost_old", "SELECT count(*)::text FROM hostkeeper.tx_ledger WHERE id = '" + id + "'"),
        "0",
        "no row is made for a commit that may have landed",
    )
    server.execute("lost_old", "INSERT INTO tx_ledger (id, at_unix) VALUES ('" + id + "', 1)")
    store.revive()
    assert_true(store.health() == Health.UP)
    var landings = store.take_landings()
    assert_equal(len(landings), 1)
    assert_true(landings[0].landed, "a row that is there is an answer")
    store.stop()


def _alter(server: TestServer, db: String, setting: String) raises:
    server.execute("postgres", 'ALTER DATABASE "' + db + '" ' + setting)


# Proves: a revival that finds the lock held exclusively by another session, or the database unreachable, or refusing the
# session, or the ledger unwritable, leaves the store lost and tries again at the next heartbeat; once the cause is gone the
# store is up again.
# Catches: a store that gives up after one failed revival, or that comes up without the lock.
def test_a_revival_that_cannot_be_made_is_tried_again_at_the_store(server: TestServer) raises:
    var store = _store(server, "lost_again", "again")
    _end_sessions(server, "lost_again")
    assert_true(_text_of_commit(store, 1).byte_length() > 0)

    # Another session holds the lock.
    var holder = _dial(server, "lost_again").connect(StatementCount(), False)
    var key = List[PgValue]()
    key.append(PgValue.int8(Int64(LOCK_KEY)))
    _ = holder.execute("SELECT pg_advisory_lock($1)", key.copy())
    store.revive()
    assert_true(store.health() == Health.LOST)
    _ = holder.execute("SELECT pg_advisory_unlock($1)", key^)
    holder.close()

    # The database does not take connections.
    _alter(server, "lost_again", "ALLOW_CONNECTIONS false")
    store.revive()
    assert_true(store.health() == Health.LOST)
    _alter(server, "lost_again", "ALLOW_CONNECTIONS true")

    # The database no longer makes commits durable.
    _alter(server, "lost_again", "SET synchronous_commit = off")
    store.revive()
    assert_true(store.health() == Health.LOST)
    _alter(server, "lost_again", "RESET synchronous_commit")

    # The ledger cannot be written, and a commit waits to be settled in it.
    _lose_unknown(store, "00000000-0000-0000-0000-000000000001", _now(server, "lost_again"))
    server.execute("lost_again", "ALTER TABLE tx_ledger RENAME TO tx_ledger_away")
    store.revive()
    assert_true(store.health() == Health.LOST)
    assert_true(store.unsettled(), "the commit stays to be settled")
    server.execute("lost_again", "ALTER TABLE tx_ledger_away RENAME TO tx_ledger")

    store.revive()
    assert_true(store.health() == Health.UP)
    var landings = store.take_landings()
    assert_equal(len(landings), 1)
    assert_false(landings[0].landed, "no transaction of that id ever began")
    _line(store, 2)
    store.stop()


# Proves: a store that is stopped answers every call that its sessions stopped, without a panic, and says it is lost.
# Catches: a call on a stopped store that waits for ever or panics.
def test_a_stopped_store_answers_that_its_sessions_stopped(server: TestServer) raises:
    var store = _store(server, "lost_stopped", "stopped", 1)
    _end_sessions(server, "lost_stopped")
    assert_true(_text_of_commit(store, 1).byte_length() > 0)
    store.stop()
    var second = _again(server, "lost_stopped", "second")
    second.stop()
    assert_equal(_text_of_commit(second, 2), "database:database: the writing session stopped")
    assert_true(second.health() == Health.LOST, "a store whose writer is gone is lost, and its alert stands")
    var load_text = String()
    try:
        _ = second.load()
    except e:
        load_text = String(e)
    assert_equal(load_text, "database:database: the writing session stopped")
    second.stop()


# Proves: the reading session is made when a read first needs it, is dropped when a read finds it gone and made again by the
# next read, and a read that cannot connect says why in the server's words.
# Catches: a reader that stays dead after one lost connection.
def test_the_reading_session_is_made_again_after_it_is_lost(server: TestServer) raises:
    var store = _store(server, "lost_reader", "reader")
    var read = Optional[UInt64]()
    read = store.audit_pruned_before()
    _end_sessions(server, "lost_reader")
    # The writer is gone too; the reader finds out at its next read.
    var refused = False
    try:
        _ = store.audit_pruned_before()
    except e:
        refused = True
    assert_true(refused)
    _ = store.audit_pruned_before()

    _end_sessions(server, "lost_reader")
    var again = False
    try:
        _ = store.audit_pruned_before()
    except e:
        again = True
    assert_true(again)
    _alter(server, "lost_reader", "ALLOW_CONNECTIONS false")
    var no_connection = String()
    try:
        _ = store.audit_pruned_before()
    except e:
        no_connection = String(e)
    assert_true("FATAL: " in no_connection, no_connection)
    _alter(server, "lost_reader", "ALLOW_CONNECTIONS true")
    _alter(server, "lost_reader", "SET synchronous_commit = off")
    var not_durable = String()
    try:
        _ = store.audit_pruned_before()
    except e:
        not_durable = String(e)
    assert_true(
        "the database has synchronous_commit off; the coordinator acknowledges what is committed, so a commit must be on disk"
        " when it returns"
        in not_durable,
        not_durable,
    )
    _alter(server, "lost_reader", "RESET synchronous_commit")
    _ = store.audit_pruned_before()
    store.stop()


# Proves: an ordinary commit deletes the ledger's rows that began more than an hour before it, both one long gone and one a
# minute past the hour, and keeps a row a minute old and its own: the ledger holds exactly those two after it.
# Catches: a purge that never runs, so the ledger grows with every commit, and one that deletes rows still inside the hour, so
# a recent commit of unknown outcome is settled as not landed.
def test_a_store_commit_deletes_the_ledger_rows_older_than_an_hour_and_keeps_the_rest(server: TestServer) raises:
    var store = _store(server, "lost_purge", "purge")
    var long_gone = "00000000-0000-0000-0000-0000000000b1"
    var past_the_hour = "00000000-0000-0000-0000-0000000000b2"
    var recent = "00000000-0000-0000-0000-0000000000b3"
    server.execute(
        "lost_purge",
        "DELETE FROM tx_ledger; INSERT INTO tx_ledger (id, at_unix) VALUES ('"
        + long_gone
        + "', 1), ('"
        + past_the_hour
        + "', extract(epoch FROM now())::bigint - 3660), ('"
        + recent
        + "', extract(epoch FROM now())::bigint - 60)",
    )
    _line(store, 1)
    var ids = server.column("lost_purge", "SELECT id::text FROM tx_ledger ORDER BY at_unix, tx_ledger.id")
    assert_equal(len(ids), 2, "the recent row and the commit's own")
    assert_equal(ids[0], recent, "the recent row is kept")
    assert_true(ids[1] != long_gone and ids[1] != past_the_hour and ids[1] != recent, "the other row is the commit's own")
    store.stop()


def _expired(server: TestServer, db: String) raises -> String:
    return _col(
        server,
        db,
        "SELECT id::text FROM tx_ledger WHERE at_unix < extract(epoch FROM now())::bigint - 3600 ORDER BY tx_ledger.id",
    )


# Proves: a commit made while another transaction holds expired rows of the ledger (it deleted them and has not ended) lands,
# and the store stays up: its purge skips the rows held and deletes the expired row nothing holds; once the holder rolls back,
# the next commit deletes the rows it held.
# Catches: a purge that waits for another transaction's purge, so a write waits for whatever that transaction waits for (a
# heartbeat's open decision) until its lock timeout refuses it.
def test_a_commit_purges_around_the_ledger_rows_another_transaction_holds(server: TestServer) raises:
    var store = _store(server, "wait_around", "purge-around", 4, _short())
    var held = "00000000-0000-0000-0000-0000000000c1"
    var free = "00000000-0000-0000-0000-0000000000c2"
    server.execute(
        "wait_around",
        "DELETE FROM tx_ledger; INSERT INTO tx_ledger (id, at_unix) VALUES ('"
        + held
        + "', extract(epoch FROM now())::bigint - 7200)",
    )
    var holder = _dial(server, "wait_around").connect(StatementCount(), False)
    holder.batch(
        "BEGIN; DELETE FROM hostkeeper.tx_ledger WHERE at_unix < extract(epoch FROM now())::bigint - 3600"
    )
    server.execute(
        "wait_around",
        "INSERT INTO tx_ledger (id, at_unix) VALUES ('" + free + "', extract(epoch FROM now())::bigint - 7200)",
    )
    _line(store, 1)
    assert_true(store.health() == Health.UP)
    assert_equal(_expired(server, "wait_around"), held, "the row nothing held is deleted, the held one is left")
    holder.batch("ROLLBACK")
    holder.close()
    _line(store, 2)
    assert_equal(_expired(server, "wait_around"), "", "and deletes it")
    assert_true(store.health() == Health.UP)
    store.stop()


# Proves: one commit deletes at most 100 expired rows of the ledger, the oldest first: of 150 rows a second apart, the 50
# youngest are left, and a row a minute old is kept.
# Catches: a purge that deletes a whole backlog in one transaction (made long by it), and one that deletes the rows nearest the
# hour first, so the oldest are kept longest.
def test_a_commit_purges_at_most_a_batch_of_the_ledger_the_oldest_first(server: TestServer) raises:
    var store = _store(server, "wait_batch", "purge-batch")
    var base = _now(server, "wait_batch") - 7200
    server.execute(
        "wait_batch",
        "DELETE FROM tx_ledger; INSERT INTO tx_ledger (at_unix) SELECT "
        + String(base)
        + " - i FROM generate_series(0, 149) AS i; INSERT INTO tx_ledger (at_unix) VALUES ("
        + String(base + 7140)
        + ")",
    )
    _line(store, 1)
    var left = _col(
        server,
        "wait_batch",
        "SELECT (" + String(base) + " - at_unix)::text FROM tx_ledger WHERE at_unix <= " + String(base) + " ORDER BY at_unix DESC",
    )
    var want = String()
    for i in range(50):
        if i > 0:
            want += ","
        want += String(i)
    assert_equal(left, want)
    assert_equal(
        _one(server, "wait_batch", "SELECT count(*)::text FROM tx_ledger WHERE at_unix = " + String(base + 7140)),
        "1",
        "the row a minute old is kept",
    )
    store.stop()


# Proves: a commit whose `COMMIT` the server cancels is refused as of unknown outcome, with the server's exact text: the store
# is lost with it unsettled, and once revived it is settled as not landed, its audit line nowhere.
# Catches: a cancelled `COMMIT` taken as a plain refusal that keeps the session, which would call a commit that may have landed
# not made.
def test_a_commit_whose_commit_is_cancelled_is_of_unknown_outcome_at_the_store(server: TestServer) raises:
    var store = _store(server, "wait_cancelled", "cancelled-commit", 1)
    _fault(store, Fault.CANCEL_AT_COMMIT)
    assert_equal(
        _text_of_commit(store, 1), "database:database: ERROR: canceling statement due to user request (SQLSTATE 57014)"
    )
    assert_true(store.health() == Health.LOST)
    assert_true(store.unsettled())
    var open_states = String()
    for _ in range(200):
        open_states = _col(
            server,
            "wait_cancelled",
            "SELECT state || ' ' || coalesce(wait_event, '-') || ' ' || left(query, 40) FROM pg_stat_activity WHERE datname = 'wait_cancelled' AND state LIKE 'idle in transaction%'",
        )
        if open_states.byte_length() == 0:
            break
        sleep(_NAP)
    assert_equal(open_states, "", "the dropped session's transaction ended")
    store.revive()
    assert_true(store.health() == Health.UP)
    var landings = store.take_landings()
    assert_equal(len(landings), 1)
    assert_false(landings[0].landed)
    assert_equal(_seqs(server, "wait_cancelled"), "")
    store.stop()


# Proves: a write whose wait for a lock runs out (the audit table locked by another session past the store's `lock_timeout`) is
# refused with the exact text that says another transaction held what it waited for, and the server's, and writes nothing; the
# store stays up, and once the lock is released the next write lands on the same session, with no revival.
# Catches: a lock timeout that drops the session, and a refusal that does not say it waited for another transaction (an
# operator's `store_failed` the log cannot explain).
def test_a_write_whose_lock_wait_runs_out_is_refused_with_what_it_waited_for(server: TestServer) raises:
    var store = _store(server, "wait_lock", "lock-wait", 4, _short())
    var holder = _dial(server, "wait_lock").connect(StatementCount(), False)
    holder.batch("BEGIN; LOCK TABLE hostkeeper.audit IN ACCESS EXCLUSIVE MODE")
    assert_equal(
        _one(
            server,
            "wait_lock",
            "SELECT count(*)::text FROM pg_locks WHERE mode = 'AccessExclusiveLock' AND relation = 'hostkeeper.audit'::regclass",
        ),
        "1",
        "the holder holds the table",
    )
    assert_equal(
        _text_of_commit(store, 1),
        (
            "database:database: a statement of this write ran out its bounded wait (for a lock another transaction held,"
            " or for its own run): nothing of it is written, and the session stays: ERROR: canceling statement due to"
            " lock timeout (SQLSTATE 55P03)"
        ),
    )
    assert_true(store.health() == Health.UP)
    holder.batch("ROLLBACK")
    holder.close()
    assert_equal(_seqs(server, "wait_lock"), "")
    _line(store, 2)
    assert_equal(_seqs(server, "wait_lock"), "2")
    assert_true(store.health() == Health.UP)
    store.stop()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_a_lost_session_is_revived(server)
    test_a_commit_that_landed_but_was_not_answered_is_settled_as_landed(server)
    test_a_commit_that_did_not_land_is_settled_as_not_landed(server)
    test_a_store_whose_epoch_was_raised_meanwhile_is_revived(server)
    test_a_commit_older_than_the_ledger_keeps_is_not_settled_as_not_landed_at_the_store(server)
    test_a_revival_that_cannot_be_made_is_tried_again_at_the_store(server)
    test_a_stopped_store_answers_that_its_sessions_stopped(server)
    test_the_reading_session_is_made_again_after_it_is_lost(server)
    test_a_store_commit_deletes_the_ledger_rows_older_than_an_hour_and_keeps_the_rest(server)
    test_a_commit_purges_around_the_ledger_rows_another_transaction_holds(server)
    test_a_commit_purges_at_most_a_batch_of_the_ledger_the_oldest_first(server)
    test_a_commit_whose_commit_is_cancelled_is_of_unknown_outcome_at_the_store(server)
    test_a_write_whose_lock_wait_runs_out_is_refused_with_what_it_waited_for(server)
    server.stop()
