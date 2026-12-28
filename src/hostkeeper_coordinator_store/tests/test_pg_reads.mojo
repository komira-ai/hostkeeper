# =============================================================================
# test_pg_reads.mojo -- the reads that are not decisions (the audit log, the retention mark), the commit that has nothing to
# write, and a start the database refuses at the lease.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/reads.rs (`a_commit_with_nothing_in_it_writes_nothing`,
# `the_audit_log_is_paged_by_actor_and_a_failed_read_is_an_error`, `the_retention_mark_is_the_newest_imports`,
# `a_refused_read_keeps_the_reading_session`, `a_start_whose_epoch_the_database_refuses_is_refused`), and adds what the
# Rust coordinator's tests reach through its stores: the log read in batches past `LIMIT 1024`, a page's limit of none and its
# newest end, every filter of a page by hand (the suite of the conformance file does the ten).
#
# Differences from the Rust tests: `Postgres::read` is `read_on` over a `ReadJob`, which keeps what it read; the sessions of a
# database are ended by `pg_terminate_backend` and waited for by polling `pg_stat_activity`, bounded by a count.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true
from std.time import sleep

from db_postgres.wire.pg_types import PgValue

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.audit import Actor, Filter, Logged, Query
from hostkeeper_coordinator_store.backend import Backend, LoggedVisitor
from hostkeeper_coordinator_store.commit import Commit
from hostkeeper_coordinator_store.conformance_data import lines
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.postgres import Postgres, open_store
from hostkeeper_coordinator_store.pg_error import ends_session
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount, int4_at
from hostkeeper_coordinator_store.store_core import ReadJob, read_on

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime _TRIES = 5000
comptime _NAP = 0.002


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


def _options() -> Options:
    return Options(
        4, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", 30_000, Timing.of(30, 30)
    )


def _template(server: TestServer) raises:
    """The database `tpl` with every migration applied, which each test copies."""
    server.create_database("tpl")
    var session = Dial.of(_dsn(server, "tpl"), TIMEOUTS).connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


def _open(server: TestServer, db: String, holder: String) raises -> Postgres[SettableClock]:
    """The store opened on a copy of the template named `db`, as a start opens it."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    return _reopen(server, db, holder)


def _reopen(server: TestServer, db: String, holder: String) raises -> Postgres[SettableClock]:
    var started = open_store(_dsn(server, db), _options(), holder, AT, SettableClock(SPENT_NOW))
    return started.store.copy()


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


struct _Seqs(LoggedVisitor):
    var seqs: List[UInt64]

    def __init__(out self):
        self.seqs = List[UInt64]()

    def visit(mut self, var line: Logged):
        self.seqs.append(line.entry.seq)


def _seqs(page: List[Logged]) -> List[UInt64]:
    var out = List[UInt64]()
    for logged in page:
        out.append(logged.entry.seq)
    return out^


def _of(a: Int, b: Int = -1, c: Int = -1) -> List[UInt64]:
    """The numbers given: one, two or three."""
    var out = List[UInt64]()
    out.append(UInt64(a))
    if b >= 0:
        out.append(UInt64(b))
    if c >= 0:
        out.append(UInt64(c))
    return out^


def _numbers(first: Int, last: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for n in range(first, last + 1):
        out.append(UInt64(n))
    return out^


def _count(server: TestServer, db: String) raises -> String:
    return server.column(db, "SELECT count(*)::text FROM hostkeeper.tx_ledger")[0]


# Proves: a commit with nothing in it is answered at once and writes nothing (the ledger does not move), and a commit with an
# audit line numbers it above the newest.
# Catches: an empty change that takes a transaction (a ledger row), or a last number that does not move.
def test_a_commit_with_nothing_in_it_writes_nothing(server: TestServer) raises:
    var store = _open(server, "reads_empty", "empty")
    store.commit(Commit())
    assert_equal(_count(server, "reads_empty"), "0")
    assert_equal(store.last_seq(), 0)
    var change = Commit()
    change.audit = lines(1, 3)
    store.commit(change)
    assert_equal(_count(server, "reads_empty"), "1")
    assert_equal(store.last_seq(), 3)


def _page(store: Postgres[SettableClock], actor: Actor) raises -> List[Logged]:
    var filter = Filter()
    filter.actor = Optional[Actor](actor)
    return store.audit_page(Query(0, 100, False, filter^))


# Proves: the audit log is paged by who did it (an operator is neither the coordinator nor CI), every line is visited in
# order, and a read the database cannot answer is refused with the place of the error rather than an empty page: the reading
# session that was ended is found gone by the read that takes it, and made again by the next.
# Catches: a filter by actor that keeps the wrong lines, and a failed read read as no lines.
def test_the_audit_log_is_paged_by_actor_and_a_failed_read_is_an_error(server: TestServer) raises:
    var store = _open(server, "reads_audit", "audit")
    var change = Commit()
    change.audit = lines(1, 9)
    store.commit(change)
    # `lines` names its actors alice, coordinator and ci in turn by the line's number.
    var coordinator = _seqs(_page(store, Actor.COORDINATOR))
    assert_equal(len(coordinator), 3)
    assert_true(coordinator == _of(1, 4, 7))
    assert_true(_seqs(_page(store, Actor.CI)) == _of(2, 5, 8))
    assert_true(_seqs(_page(store, Actor.OPERATOR)) == _of(3, 6, 9))
    var visited = _Seqs()
    store.audit_each(visited)
    assert_true(visited.seqs == _numbers(1, 9))

    # The reader's session is the page's above; it is ended, and each read after finds it gone.
    _end_sessions(server, "reads_audit")
    var refused = False
    try:
        _ = _page(store, Actor.CI)
    except e:
        refused = True
        assert_true(String(e).startswith("database:database: "))
    assert_true(refused)
    _ = store.audit_pruned_before()
    _end_sessions(server, "reads_audit")
    var each_refused = False
    try:
        store.audit_each(visited)
    except e:
        each_refused = True
        assert_true(String(e).startswith("database:database: "))
    assert_true(each_refused)
    _ = store.audit_pruned_before()
    _end_sessions(server, "reads_audit")
    var pruned_refused = False
    try:
        _ = store.audit_pruned_before()
    except e:
        pruned_refused = True
        assert_true(String(e).startswith("database:database: "))
    assert_true(pruned_refused)


# Proves: the log is read in batches of 1024 and every line is visited once, in order, whatever the batch it falls in; a page's
# limit of none is one line, and the newest end of a page is the newest lines, oldest first.
# Catches: a batch that skips or repeats the line a batch ends on, a limit of none that answers no page, and a newest page that
# comes back newest first.
def test_the_log_is_read_in_batches_and_a_page_takes_at_least_one_line(server: TestServer) raises:
    var store = _open(server, "reads_batches", "batches")
    server.execute(
        "reads_batches",
        "SET search_path TO hostkeeper; INSERT INTO audit (seq, at_unix, by_name, action) SELECT n, 1, 'alice', 'halt' "
        "FROM generate_series(1, 2100) AS n",
    )
    var visited = _Seqs()
    store.audit_each(visited)
    assert_true(visited.seqs == _numbers(1, 2100))
    var one = store.audit_page(Query(0, 0, False, Filter()))
    assert_true(_seqs(one) == _of(1))
    var newest = store.audit_page(Query(0, 3, True, Filter()))
    assert_true(_seqs(newest) == _of(2098, 2099, 2100))
    var after = store.audit_page(Query(2098, 100, False, Filter()))
    assert_true(_seqs(after) == _of(2099, 2100))


# Proves: the time of the oldest audit line still held after a retention is the newest import's mark, none when there is no
# import or the import deleted nothing, and none for a mark the code cannot hold.
# Catches: a mark of an older import answered for the newest, and a negative mark taken as a time.
def test_the_retention_mark_is_the_newest_imports(server: TestServer) raises:
    var store = _open(server, "reads_pruned", "pruned")
    assert_false(Bool(store.audit_pruned_before()))
    server.execute(
        "reads_pruned",
        "SET search_path TO hostkeeper; INSERT INTO imports (id, at_unix, manifest, audit_pruned_before) VALUES (1, 1, '{}', 77)",
    )
    assert_equal(store.audit_pruned_before().value(), 77)
    server.execute(
        "reads_pruned", "SET search_path TO hostkeeper; INSERT INTO imports (id, at_unix, manifest) VALUES (2, 2, '{}')"
    )
    assert_false(Bool(store.audit_pruned_before()))
    server.execute(
        "reads_pruned",
        "SET search_path TO hostkeeper; INSERT INTO imports (id, at_unix, manifest, audit_pruned_before) VALUES (3, 3, '{}', -4)",
    )
    assert_false(Bool(store.audit_pruned_before()))


struct _Pid(ReadJob):
    var pid: Int
    var refused: String

    def __init__(out self):
        self.pid = 0
        self.refused = String()

    def run(mut self, mut session: Session) -> Bool:
        try:
            self.pid = session.backend_pid()
        except fail:
            self.refused = String(fail)
        return True


struct _Divide(ReadJob):
    var refused: String

    def __init__(out self):
        self.refused = String()

    def run(mut self, mut session: Session) -> Bool:
        try:
            _ = session.query_one("SELECT 1/0", List[PgValue]())
        except fail:
            self.refused = String(fail)
            return not ends_session(fail.text, fail.closed)
        return True


# Proves: a read the server refuses with a plain error is an error to its caller and keeps the reading session (the same
# server process answers the next read).
# Catches: a reader that is dropped, and made again, for a statement that only failed.
def test_a_refused_read_keeps_the_reading_session(server: TestServer) raises:
    var store = _open(server, "reads_reader", "reader")
    var first = _Pid()
    assert_false(Bool(read_on(store.core(), first)))
    assert_true(first.pid > 0)
    var divide = _Divide()
    assert_false(Bool(read_on(store.core(), divide)))
    assert_equal(divide.refused, "ERROR: division by zero (SQLSTATE 22012)")
    var second = _Pid()
    assert_false(Bool(read_on(store.core(), second)))
    assert_equal(second.pid, first.pid)


# Proves: a start whose raising of the epoch the database refuses fails with the server's words as a refusal, and leaves the
# lock to the next start.
# Catches: a start that goes on without an epoch of its own.
def test_a_start_whose_epoch_the_database_refuses_is_refused(server: TestServer) raises:
    var first = _open(server, "reads_epoch", "first")
    first.stop()
    server.execute(
        "reads_epoch",
        "SET search_path TO hostkeeper; CREATE FUNCTION test_refuse() RETURNS trigger LANGUAGE plpgsql AS $$ "
        "BEGIN RAISE EXCEPTION 'the test refuses this start'; END $$; "
        "CREATE TRIGGER test_refuse BEFORE UPDATE ON lease FOR EACH ROW EXECUTE FUNCTION test_refuse()",
    )
    var refused = False
    try:
        _ = _reopen(server, "reads_epoch", "second")
    except e:
        refused = True
        assert_equal(
            String(e), "the database refused the coordinator: ERROR: the test refuses this start (SQLSTATE P0001)"
        )
    assert_true(refused)
    server.execute("reads_epoch", "SET search_path TO hostkeeper; DROP TRIGGER test_refuse ON lease")
    var third = _reopen(server, "reads_epoch", "third")
    third.stop()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_a_commit_with_nothing_in_it_writes_nothing(server)
    test_the_audit_log_is_paged_by_actor_and_a_failed_read_is_an_error(server)
    test_the_log_is_read_in_batches_and_a_page_takes_at_least_one_line(server)
    test_the_retention_mark_is_the_newest_imports(server)
    test_a_refused_read_keeps_the_reading_session(server)
    test_a_start_whose_epoch_the_database_refuses_is_refused(server)
    server.stop()
