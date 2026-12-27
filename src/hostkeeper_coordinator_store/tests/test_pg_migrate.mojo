# =============================================================================
# test_pg_migrate.mojo -- the migration runner over a real session (`MigrateSession`) on a real server.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/schema.rs: `a_fresh_database_gets_every_migration_in_order`,
# `a_migration_that_fails_is_rolled_back_whole_and_stops_the_start`, `the_runners_failures_say_what_failed` (the
# bookkeeping part: a read-only session), `starters_that_run_together_apply_each_migration_once` and
# `a_runner_that_cannot_get_the_runners_lock_runs_nothing`; and, from tests/migrate_ddl.rs, the retry of a migration that
# could not have its lock: it is rolled back, tried again after a pause and run once the lock is free, and refused as
# busy when no attempt gets it.
#
# Differences from the Rust tests:
# - The expected `schema_version` rows are read from `shipped()` and `checked()` (the other test files pin their names
#   and rules); the rule of migrations 1, 2, 3 and 8 is asserted as `refuse`, as the Rust list holds it.
# - The four starters are `fork_join` threads, each with a session of its own.
# - The pause between attempts is a recording `Pause`, so no test waits five seconds; the lock is let go from the pause.
# - One server serves the file; each test makes a database of its own.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from fork_join import ForkJoinBody, fork_join
from db_postgres.wire.pg_types import PgValue
from sync import SpinMutex

from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS, Timeouts
from hostkeeper_coordinator_store.migrate import (
    ApplyError,
    MIGRATE_KEY,
    Migration,
    OlderReleases,
    Pause,
    Retry,
    SqlParam,
    apply,
    apply_with,
    checked,
    shipped,
)
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount


def _dial(server: TestServer, db: String, timeouts: Timeouts) raises -> Dial:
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
        timeouts,
    )


def _fresh(server: TestServer, db: String) raises -> Dial:
    server.create_database(db)
    return _dial(server, db, TIMEOUTS)


def _versions(server: TestServer, db: String) raises -> List[String]:
    return server.column(
        db,
        "SELECT version::text || ' ' || name || ' ' || older_releases FROM hostkeeper.schema_version ORDER BY version",
    )


def _expected_rows() raises -> List[String]:
    var set = checked(shipped())
    var out = List[String]()
    for m in set:
        out.append(String(m.version) + " " + m.name + " " + m.older.as_str())
    return out^


def _numbers(upto: Int) -> List[Int]:
    var out = List[Int]()
    for n in range(1, upto + 1):
        out.append(n)
    return out^


# Proves: a fresh database gets every shipped migration once, in order, each recorded in `schema_version` with its name
# and its rule for older releases (1, 2, 3 and 8 refuse, the rest may run); a run on it again runs nothing and leaves
# those rows, and the time they ran, as they were.
# Catches: a migration run twice, or recorded under another number, name or rule.
def test_a_fresh_database_gets_every_migration_in_order(server: TestServer) raises:
    var dial = _fresh(server, "pgm_fresh")
    var runner = MigrateSession(dial.connect(StatementCount(), False))
    var set = checked(shipped())
    var ran = apply(runner, set)
    assert_equal(len(ran), 35)
    assert_true(ran == _numbers(35))
    var rows = _versions(server, "pgm_fresh")
    assert_true(rows == _expected_rows())
    assert_equal(len(rows), 35)
    assert_equal(rows[0], "1 state refuse")
    assert_equal(rows[1], "2 first_serving refuse")
    assert_equal(rows[2], "3 generations refuse")
    assert_equal(rows[7], "8 host_groups refuse")
    assert_equal(rows[3], "4 releases may-run")
    assert_equal(rows[34], "35 service_unhealthy may-run")
    var applied = server.column(
        "pgm_fresh", "SELECT string_agg(applied_unix::text, ',' ORDER BY version) FROM hostkeeper.schema_version"
    )
    var second = MigrateSession(runner^.into_session())
    var again = apply(second, set)
    assert_equal(len(again), 0)
    assert_true(_versions(server, "pgm_fresh") == rows)
    assert_true(
        server.column(
            "pgm_fresh", "SELECT string_agg(applied_unix::text, ',' ORDER BY version) FROM hostkeeper.schema_version"
        )
        == applied
    )


# Proves: a migration that fails is rolled back whole (what it made before the failing statement is gone, and its row is
# not written) and the error names it and the server's words; the migrations before it stay; a migration that works is
# run once, its number answered, and a run again runs nothing.
# Catches: a migration that half applies and leaves a database no start can finish.
def test_a_migration_that_fails_is_rolled_back_whole_and_stops_the_start(server: TestServer) raises:
    var dial = _fresh(server, "pgm_fails")
    var set = checked(shipped())
    var next = len(set) + 1
    var failing = set.copy()
    failing.append(Migration(next, "half", OlderReleases(OlderReleases.REFUSE), "CREATE TABLE half (x int); SELECT 1/0;"))
    var runner = MigrateSession(dial.connect(StatementCount(), False))
    var refused = Optional[ApplyError]()
    try:
        _ = apply(runner, failing)
    except e:
        refused = Optional[ApplyError](e.copy())
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, ApplyError.FAILED)
    assert_equal(refused.value().version, next)
    assert_equal(refused.value().name, "half")
    assert_equal(
        String(refused.value()),
        "migration "
        + String(next)
        + " (half) failed and was rolled back: ERROR: division by zero (SQLSTATE 22012)",
    )
    assert_equal(server.column("pgm_fails", "SELECT coalesce(to_regclass('hostkeeper.half')::text, 'none')")[0], "none")
    assert_true(_versions(server, "pgm_fails") == _expected_rows())

    var good = set.copy()
    good.append(Migration(next, "later", OlderReleases(OlderReleases.MAY_RUN), "CREATE TABLE later (x int)"))
    var ran = apply(runner, good)
    assert_equal(len(ran), 1)
    assert_equal(ran[0], next)
    assert_equal(len(apply(runner, good)), 0)
    var rows = _versions(server, "pgm_fails")
    assert_equal(len(rows), next)
    assert_equal(rows[next - 1], String(next) + " later may-run")


# Proves: a session that cannot write the bookkeeping (a read-only one) fails the runner as `the schema's migrations
# could not be read`, with the server's words, and a session the server ended fails it the same way with the client's
# own words (no SQLSTATE).
# Catches: a failure of the bookkeeping reported as a failed migration, or with no reason.
def test_the_runners_failures_say_what_failed(server: TestServer) raises:
    var dial = _fresh(server, "pgm_reads")
    var reader = MigrateSession(dial.connect(StatementCount(), True))
    var set = checked(shipped())
    var refused = Optional[ApplyError]()
    try:
        _ = apply(reader, set)
    except e:
        refused = Optional[ApplyError](e.copy())
    assert_true(Bool(refused))
    assert_equal(
        String(refused.value()),
        "the schema's migrations could not be read: ERROR: cannot execute CREATE SCHEMA in a read-only transaction"
        " (SQLSTATE 25006)",
    )

    var session = dial.connect(StatementCount(), False)
    var pid = session.backend_pid()
    server.execute("pgm_reads", "SELECT pg_terminate_backend(" + String(pid) + ")")
    var ended = MigrateSession(session^)
    var gone = Optional[ApplyError]()
    try:
        _ = apply(ended, set)
    except e:
        gone = Optional[ApplyError](e.copy())
    assert_true(Bool(gone))
    assert_equal(gone.value().kind, ApplyError.DATABASE)
    assert_true(gone.value().why.byte_length() > 0)


struct _Ran(Movable):
    var mutex: SpinMutex
    var versions: List[Int]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.versions = List[Int]()


struct _Starters(ForkJoinBody):
    """Four runners, each on a session of its own, that apply the shipped set together."""

    var dial: Dial
    var ran: ArcPointer[_Ran]

    def __init__(out self, var dial: Dial, var ran: ArcPointer[_Ran]):
        self.dial = dial^
        self.ran = ran^

    def run(self, tid: Int) raises:
        var runner = MigrateSession(self.dial.connect(StatementCount(), False))
        var set = checked(shipped())
        var mine = apply(runner, set)
        self.ran[].mutex.lock()
        for n in mine:
            self.ran[].versions.append(n)
        self.ran[].mutex.unlock()


# Proves: runners that start together on an empty database run each migration once between them: every run succeeds,
# the numbers the runners ran together are 1 to 35 with none twice, and `schema_version` holds each once. The sessions
# wait without a statement or lock timeout (0 turns each off), so a runner that waits for the runners' lock while another
# applies every migration waits as long as that takes, however loaded the machine.
# Catches: two starters that both find a migration missing, both run it, and one fails on the table it made.
def test_starters_that_run_together_apply_each_migration_once(server: TestServer) raises:
    server.create_database("pgm_together")
    var dial = _dial(server, "pgm_together", Timeouts(connect=5000, statement=0, lock=0, tcp=5000))
    var ran = ArcPointer[_Ran](_Ran())
    var body = _Starters(dial^, ran.copy())
    fork_join(body, 4)
    var versions = ran[].versions.copy()
    assert_equal(len(versions), 35)
    for n in range(1, 36):
        var seen = 0
        for v in versions:
            if v == n:
                seen += 1
        assert_equal(seen, 1, "migration " + String(n) + " ran once")
    assert_true(_versions(server, "pgm_together") == _expected_rows())


# Proves: a runner that cannot get the runners' lock within the session's lock timeout fails with the bookkeeping's
# error and runs nothing (the schema is not even made), and the next runner, once the lock is free, runs everything.
# Catches: a runner that waits for ever behind a starter that hangs, or that migrates without the lock.
def test_a_runner_that_cannot_get_the_runners_lock_runs_nothing(server: TestServer) raises:
    server.create_database("pgm_lock")
    var dial = _dial(server, "pgm_lock", Timeouts(connect=5000, statement=5000, lock=200, tcp=5000))
    var holder = dial.connect(StatementCount(), False)
    var key = List[PgValue]()
    key.append(PgValue.int8(Int64(MIGRATE_KEY)))
    _ = holder.execute("SELECT pg_advisory_lock($1)", key)
    var waiting = MigrateSession(dial.connect(StatementCount(), False))
    var set = checked(shipped())
    var refused = Optional[ApplyError]()
    try:
        _ = apply(waiting, set)
    except e:
        refused = Optional[ApplyError](e.copy())
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, ApplyError.DATABASE)
    assert_equal(
        server.column("pgm_lock", "SELECT count(*)::text FROM pg_namespace WHERE nspname = 'hostkeeper'")[0], "0"
    )
    _ = holder.execute("SELECT pg_advisory_unlock($1)", key)
    var ran = apply(waiting, set)
    assert_true(ran == _numbers(35))


struct _Release(Pause):
    """A pause that counts itself and, at the pause of a number, lets go of the lock the runner waits for."""

    var holder: Session
    var pauses: List[Int]
    var release_at: Int

    def __init__(out self, var holder: Session, release_at: Int):
        self.holder = holder^
        self.pauses = List[Int]()
        self.release_at = release_at

    def pause(mut self, millis: Int):
        self.pauses.append(millis)
        if len(self.pauses) == self.release_at:
            try:
                self.holder.batch("ROLLBACK")
            except:
                pass  # cov: unreachable the holder's session is open and idle in its transaction


def _hold_spent_tokens(dial: Dial) raises -> Session:
    """A session in a transaction that holds `spent_tokens` against a change of the table."""
    var holder = dial.connect(StatementCount(), False)
    holder.batch("BEGIN")
    holder.batch("LOCK TABLE spent_tokens IN ACCESS SHARE MODE")
    return holder^


def _alter(next: Int) -> Migration:
    return Migration(
        next, "wider", OlderReleases(OlderReleases.MAY_RUN), "ALTER TABLE spent_tokens ADD COLUMN note text"
    )


# Proves: a migration that could not have the lock its statement needs within the lock timeout is rolled back whole, the
# runner lets go of the runners' lock, pauses by the retry's pause, and tries again from that migration: once the
# lock is free it runs, once, and its number is answered.
# Catches: a migration that waits for ever behind a long reader, one that is retried without a pause, and one that is
# run twice.
def test_a_migration_that_could_not_have_its_lock_is_tried_again_after_a_pause(server: TestServer) raises:
    var dial = _fresh(server, "pgm_retry")
    var first = MigrateSession(dial.connect(StatementCount(), False))
    var base = checked(shipped())
    _ = apply(first, base)
    var next = 36
    var set = base.copy()
    set.append(_alter(next))
    var pause = _Release(_hold_spent_tokens(dial), 1)
    var runner = MigrateSession(dial.connect(StatementCount(), False))
    var retry = Retry(100, 7000, 3)
    var ran = apply_with(runner, set, retry, pause)
    assert_equal(len(ran), 1)
    assert_equal(ran[0], next)
    assert_equal(len(pause.pauses), 1)
    assert_equal(pause.pauses[0], 7000)
    assert_equal(_versions(server, "pgm_retry")[35], "36 wider may-run")
    assert_equal(
        server.column(
            "pgm_retry",
            "SELECT count(*)::text FROM information_schema.columns WHERE table_schema = 'hostkeeper' AND table_name ="
            " 'spent_tokens' AND column_name = 'note'",
        )[0],
        "1",
    )


# Proves: a migration that could not have its lock at any attempt is refused as busy, naming it, the attempts made and
# the server's words, with a pause between attempts and not after the last, and nothing of it is written.
# Catches: a start that retries for ever, and a refusal that does not say how often it tried.
def test_a_migration_that_never_has_its_lock_is_refused_as_busy(server: TestServer) raises:
    var dial = _fresh(server, "pgm_busy")
    var first = MigrateSession(dial.connect(StatementCount(), False))
    var base = checked(shipped())
    _ = apply(first, base)
    var set = base.copy()
    set.append(_alter(36))
    var pause = _Release(_hold_spent_tokens(dial), 99)
    var runner = MigrateSession(dial.connect(StatementCount(), False))
    var retry = Retry(100, 1, 2)
    var refused = Optional[ApplyError]()
    try:
        _ = apply_with(runner, set, retry, pause)
    except e:
        refused = Optional[ApplyError](e.copy())
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, ApplyError.BUSY)
    assert_equal(refused.value().attempts, 2)
    assert_equal(refused.value().version, 36)
    assert_equal(len(pause.pauses), 1)
    assert_equal(
        String(refused.value()),
        "migration 36 (wider) could not have its locks within its lock timeout in 2 attempts, each rolled back: ERROR:"
        " canceling statement due to lock timeout (SQLSTATE 55P03)",
    )
    assert_equal(len(_versions(server, "pgm_busy")), 35)


def main() raises:
    var server = TestServer.start()
    test_a_fresh_database_gets_every_migration_in_order(server)
    test_a_migration_that_fails_is_rolled_back_whole_and_stops_the_start(server)
    test_the_runners_failures_say_what_failed(server)
    test_starters_that_run_together_apply_each_migration_once(server)
    test_a_runner_that_cannot_get_the_runners_lock_runs_nothing(server)
    test_a_migration_that_could_not_have_its_lock_is_tried_again_after_a_pause(server)
    test_a_migration_that_never_has_its_lock_is_refused_as_busy(server)
    server.stop()
