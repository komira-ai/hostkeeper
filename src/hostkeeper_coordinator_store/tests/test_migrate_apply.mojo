# =============================================================================
# test_migrate_apply.mojo -- the runner: apply and apply_with over a scripted session.
# =============================================================================
#
# The runner of crates/hostkeeper-coordinator/src/store/postgres/migrate.rs (`apply_with`, `apply_held`, `applied`,
# `newer`, `Retry`, `ApplyError`) run over a `FakeSession` that records every statement it is given, answers
# `schema_version` as the rows it holds (an INSERT of the runner adds one, as a commit does) and fails a statement on
# demand with a SQLSTATE. The Rust crate runs these cases against a server (tests/migrate_ddl.rs and the partial-set
# tests); the server cases of the Mojo store are in test_pg_migrate.mojo. Pauses are recorded, never slept.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.migrate import (
    ApplyError,
    Applied,
    LOCK_NOT_AVAILABLE,
    MIGRATE_KEY,
    Migration,
    MigrationError,
    MigrationSession,
    Pause,
    Retry,
    RetryError,
    SessionError,
    Shipped,
    SleepPause,
    SqlParam,
    apply,
    apply_with,
    checked,
    shipped,
)

comptime BOOKKEEPING = (
    "CREATE SCHEMA IF NOT EXISTS hostkeeper; CREATE TABLE IF NOT EXISTS schema_version (version integer PRIMARY KEY,"
    " name text NOT NULL, older_releases text NOT NULL CHECK (older_releases IN ('refuse', 'may-run')), applied_unix"
    " bigint NOT NULL DEFAULT extract(epoch FROM now()))"
)
comptime SELECT_ROWS = "SELECT version, name, older_releases FROM schema_version ORDER BY version"
comptime INSERT = "INSERT INTO schema_version (version, name, older_releases) VALUES ($1, $2, $3)"


struct FakeSession(MigrationSession):
    var log: List[String]
    var rows: List[List[String]]
    var fail_marker: String
    """A statement holding this text fails (while `fail_count` is above 0)."""
    var fail_count: Int
    var fail_state: String
    var fail_why: String
    var also: String
    """A statement holding this text fails too, with the same words (a failed ROLLBACK after a failed migration)."""

    def __init__(out self):
        self.log = List[String]()
        self.rows = List[List[String]]()
        self.fail_marker = String()
        self.fail_count = 0
        self.fail_state = String()
        self.fail_why = String()
        self.also = String()

    def fail(mut self, marker: String, count: Int, why: String, state: String = ""):
        self.fail_marker = marker
        self.fail_count = count
        self.fail_why = why
        self.fail_state = state

    def have(mut self, version: Int, name: String, older: String):
        var row = List[String]()
        row.append(String(version))
        row.append(name)
        row.append(older)
        self.rows.append(row^)

    def _check(mut self, sql: String) raises SessionError:
        if self.fail_count > 0 and (self.fail_marker in sql or (self.also.byte_length() > 0 and self.also in sql)):
            self.fail_count -= 1
            raise SessionError(self.fail_why, self.fail_state)

    def batch(mut self, sql: String) raises SessionError:
        self.log.append(sql)
        self._check(sql)

    def execute(mut self, sql: String, params: List[SqlParam]) raises SessionError:
        var text = sql
        for p in params:
            if p.kind == SqlParam.TEXT:
                text += " " + p.text
            elif p.kind == SqlParam.INT4:
                text += " int4:" + String(p.number)
            else:
                text += " int8:" + String(p.number)
        self.log.append(text)
        self._check(sql)
        if sql == INSERT:
            self.have(params[0].number, params[1].text, params[2].text)

    def query_text(mut self, sql: String) raises SessionError -> List[List[String]]:
        self.log.append(sql)
        self._check(sql)
        return self.rows.copy()


struct RecordPause(Pause):
    var millis: List[Int]

    def __init__(out self):
        self.millis = List[Int]()

    def pause(mut self, millis: Int):
        self.millis.append(millis)


def _set() raises -> List[Migration]:
    var set = List[Shipped]()
    set.append(Shipped(1, "first", "-- older-releases: refuse\nCREATE TABLE a (x int);"))
    set.append(Shipped(2, "second", "-- older-releases: may-run\nCREATE TABLE b (x int);"))
    set.append(Shipped(3, "third", "-- older-releases: may-run\nCREATE TABLE c (x int);"))
    return checked(set)


def _retry() raises RetryError -> Retry:
    return Retry(250, 7, 3)


def _migration_log(number: Int, name: String, older: String, sql: String) -> List[String]:
    var out = List[String]()
    out.append("BEGIN")
    out.append("SET LOCAL lock_timeout = 250")
    out.append(sql)
    out.append(INSERT + " int4:" + String(number) + " " + name + " " + older)
    out.append("COMMIT")
    return out^


def _lock() -> String:
    return "SELECT pg_advisory_lock($1) int8:" + String(MIGRATE_KEY)


def _unlock() -> String:
    return "SELECT pg_advisory_unlock($1) int8:" + String(MIGRATE_KEY)


def _same(found: List[String], want: List[String]) raises:
    assert_equal(len(found), len(want), msg="statements: " + String(len(found)) + " found")
    for i in range(len(want)):
        assert_equal(found[i], want[i], msg="statement " + String(i))


def _apply_error(mut session: FakeSession, set: List[Migration], mut pause: RecordPause) raises -> ApplyError:
    var retry = _retry()
    try:
        _ = apply_with(session, set, retry, pause)
    except e:
        return e^
    raise Error("applied")


# Proves a fresh database gets each migration in its own transaction, in order, with its schema_version row (number, name
# and the header's rule; applied_unix left to the server's default), under the runners' advisory lock, which is let go
# at the end, and that the numbers it ran are the answer. Catches a runner that skips the bookkeeping, runs two
# migrations in one transaction, or keeps the runners' lock.
def test_a_fresh_database_gets_every_migration_in_its_own_transaction() raises:
    var session = FakeSession()
    var pause = RecordPause()
    var set = _set()
    var ran = apply_with(session, set, _retry(), pause)
    assert_equal(len(ran), 3)
    assert_equal(ran[0], 1)
    assert_equal(ran[1], 2)
    assert_equal(ran[2], 3)
    var want = List[String]()
    want.append(_lock())
    want.append(BOOKKEEPING)
    want.append(SELECT_ROWS)
    want.extend(_migration_log(1, "first", "refuse", set[0].sql))
    want.extend(_migration_log(2, "second", "may-run", set[1].sql))
    want.extend(_migration_log(3, "third", "may-run", set[2].sql))
    want.append(_unlock())
    _same(session.log, want)
    assert_equal(len(pause.millis), 0)


# Proves a migration whose number is in schema_version is not run again, whatever name that row has, and the later ones
# are; and that a database with every migration runs nothing. Catches a runner that applies a migration twice or drifts
# on the name of a row.
def test_a_migration_the_database_holds_is_not_run_again() raises:
    var session = FakeSession()
    session.have(1, "renamed_by_hand", "refuse")
    var pause = RecordPause()
    var set = _set()
    var ran = apply_with(session, set, _retry(), pause)
    assert_equal(len(ran), 2)
    assert_equal(ran[0], 2)
    assert_equal(ran[1], 3)
    var again = apply_with(session, set, _retry(), pause)
    assert_equal(len(again), 0)
    var begins = 0
    for line in session.log:
        if line == "BEGIN":
            begins += 1
    assert_equal(begins, 2)


# Proves a database that holds a migration newer than the set which says refuse (or anything but may-run) is refused
# with the text that names it, nothing is run, and the runners' lock is let go; one that says may-run is taken.
# Catches an old release that starts on a schema it would act wrongly on, and one refused for a may-run migration.
def test_a_newer_schema_is_refused_unless_every_newer_migration_may_run() raises:
    var session = FakeSession()
    session.have(1, "first", "refuse")
    session.have(9, "later", "may-run")
    session.have(10, "latest", "refuse")
    var pause = RecordPause()
    var e = _apply_error(session, _set(), pause)
    assert_equal(e.kind, ApplyError.NEWER)
    assert_equal(String(e), "the database's schema is newer than this coordinator (migration 10, latest)")
    assert_equal(session.log[len(session.log) - 1], _unlock())
    for line in session.log:
        assert_false(line == "BEGIN")

    var accepting = FakeSession()
    accepting.have(1, "first", "refuse")
    accepting.have(9, "later", "may-run")
    var ran = apply_with(accepting, _set(), _retry(), pause)
    assert_equal(len(ran), 2)


# Proves a migration that fails is rolled back, stops the run with the text that names it and the server's words, runs
# nothing after it, retries nothing and lets go of the runners' lock. Catches a runner that commits half a migration,
# goes on past a failure, or retries what a retry cannot mend.
def test_a_migration_that_fails_is_rolled_back_and_stops_the_run() raises:
    var session = FakeSession()
    session.fail("CREATE TABLE b", 1, "ERROR: boom (SQLSTATE 42P07)", "42P07")
    var pause = RecordPause()
    var e = _apply_error(session, _set(), pause)
    assert_equal(e.kind, ApplyError.FAILED)
    assert_equal(
        String(e),
        "migration 2 (second) failed and was rolled back: ERROR: boom (SQLSTATE 42P07)",
    )
    var tail = List[String]()
    tail.append("BEGIN")
    tail.append("SET LOCAL lock_timeout = 250")
    tail.append("-- older-releases: may-run\nCREATE TABLE b (x int);")
    tail.append("ROLLBACK")
    tail.append(_unlock())
    var at = len(session.log) - len(tail)
    for i in range(len(tail)):
        assert_equal(session.log[at + i], tail[i])
    assert_equal(len(pause.millis), 0)
    # The first migration was committed before it.
    assert_equal(len(session.rows), 1)


# Proves a failed ROLLBACK (a lost session) and a failed unlock change nothing of the error the run ends with. Catches a
# runner that answers the cleanup's error in place of the migration's.
def test_a_failed_rollback_and_a_failed_unlock_are_ignored() raises:
    var session = FakeSession()
    var pause = RecordPause()
    var set = _set()
    session.fail("CREATE TABLE a", 2, "ERROR: first failure", "XX000")
    session.also = "ROLLBACK"
    var e = _apply_error(session, set, pause)
    assert_equal(e.kind, ApplyError.FAILED)
    assert_equal(String(e), "migration 1 (first) failed and was rolled back: ERROR: first failure")

    var unlocking = FakeSession()
    unlocking.fail("pg_advisory_unlock", 1, "connection lost")
    var ran = apply_with(unlocking, set, _retry(), pause)
    assert_equal(len(ran), 3)


# Proves a migration that cannot have its lock within the lock timeout (SQLSTATE 55P03) is rolled back, the runners' lock
# is let go, the runner pauses for the retry's pause and starts again from the migration it stopped at, which finds the
# earlier ones in the table. Catches a runner that restarts from 1, retries without letting go of its lock, or never
# pauses.
def test_a_migration_that_cannot_have_its_lock_is_retried_after_a_pause() raises:
    var session = FakeSession()
    session.fail("CREATE TABLE b", 2, "ERROR: lock timeout (SQLSTATE 55P03)", LOCK_NOT_AVAILABLE)
    var pause = RecordPause()
    var set = _set()
    var ran = apply_with(session, set, _retry(), pause)
    assert_equal(len(ran), 3)
    assert_equal(ran[0], 1)
    assert_equal(ran[1], 2)
    assert_equal(ran[2], 3)
    assert_equal(len(pause.millis), 2)
    assert_equal(pause.millis[0], 7)
    assert_equal(pause.millis[1], 7)
    var locks = 0
    var unlocks = 0
    var first_runs = 0
    for line in session.log:
        if line == _lock():
            locks += 1
        if line == _unlock():
            unlocks += 1
        if line == set[0].sql:
            first_runs += 1
    assert_equal(locks, 3)
    assert_equal(unlocks, 3)
    assert_equal(first_runs, 1)


# Proves a migration that cannot have its lock at any of its attempts ends the start with the text that names it, the
# number of attempts and the server's words, after one pause fewer than attempts. Catches a runner that retries without
# end or one that says nothing of the attempts.
def test_a_migration_that_never_has_its_lock_ends_the_start_as_busy() raises:
    var session = FakeSession()
    session.fail("CREATE TABLE b", 99, "ERROR: lock timeout (SQLSTATE 55P03)", LOCK_NOT_AVAILABLE)
    var pause = RecordPause()
    var e = _apply_error(session, _set(), pause)
    assert_equal(e.kind, ApplyError.BUSY)
    assert_equal(
        String(e),
        "migration 2 (second) could not have its locks within its lock timeout in 3 attempts, each rolled back: ERROR:"
        " lock timeout (SQLSTATE 55P03)",
    )
    assert_equal(len(pause.millis), 2)
    assert_equal(session.fail_count, 99 - 3)


# Proves the runners' lock that cannot be had, a schema_version that cannot be read, and rows that are not a version, a
# name and a rule are each the bookkeeping error with the session's words. Catches a start that goes on without the lock
# or reads a table it cannot make sense of.
def test_the_bookkeeping_that_cannot_be_read_is_the_database_error() raises:
    var pause = RecordPause()
    var no_lock = FakeSession()
    no_lock.fail("pg_advisory_lock", 1, "connection lost")
    var e = _apply_error(no_lock, _set(), pause)
    assert_equal(e.kind, ApplyError.DATABASE)
    assert_equal(String(e), "the schema's migrations could not be read: connection lost")

    var no_table = FakeSession()
    no_table.fail("CREATE SCHEMA", 1, "ERROR: permission denied (SQLSTATE 42501)", "42501")
    assert_equal(
        String(_apply_error(no_table, _set(), pause)),
        "the schema's migrations could not be read: ERROR: permission denied (SQLSTATE 42501)",
    )
    assert_equal(no_table.log[len(no_table.log) - 1], _unlock())

    var short = FakeSession()
    var row = List[String]()
    row.append("1")
    short.rows.append(row^)
    assert_equal(
        String(_apply_error(short, _set(), pause)),
        "the schema's migrations could not be read: a schema_version row has 1 columns, not 3",
    )

    var odd = FakeSession()
    odd.have(0, "x", "refuse")
    odd.rows[0][0] = "one"
    assert_equal(
        String(_apply_error(odd, _set(), pause)),
        "the schema's migrations could not be read: a schema_version row has the version one",
    )


# Proves a refused migration of the shipped set is an ApplyError that reads as the migration's own text. Catches a
# wrapper that changes the text callers show.
def test_a_refused_shipped_migration_reads_as_its_own_text() raises:
    var refused = MigrationError(MigrationError.REFUSED, version=4, name="x", what="a DROP")
    var e = ApplyError(ApplyError.SHIPPED, shipped=Optional[MigrationError](refused.copy()))
    assert_equal(String(e), String(refused))
    assert_equal(String(e), "migration 4 (x): a DROP is refused; a migration only adds")


# Proves the retry's defaults are a 3 second lock timeout, a 5 second pause and six attempts, and that none is a retry
# that tries a migration no time. Catches a changed default and a retry that would never run anything.
def test_the_retry_defaults_and_its_one_rule() raises:
    var d = Retry(defaults=True)
    assert_equal(d.lock_timeout_ms, 3000)
    assert_equal(d.pause_ms, 5000)
    assert_equal(d.attempts, 6)
    assert_true(d == Retry(3000, 5000, 6))
    var refused = String()
    try:
        _ = Retry(3000, 5000, 0)
    except e:
        refused = String(e)
    assert_equal(refused, "a migration is tried at least once: attempts is 0")


# Proves `apply` runs the whole shipped set against a session with the defaults (a lock timeout of 3000 ms in each
# transaction) and a pause can be asked for and returns. Catches an `apply` that is not the defaults of `apply_with`.
def test_apply_runs_a_set_with_the_default_lock_timeout() raises:
    var session = FakeSession()
    var set = _set()
    var ran = apply(session, set)
    assert_equal(len(ran), 3)
    var timeouts = 0
    for line in session.log:
        if line == "SET LOCAL lock_timeout = 3000":
            timeouts += 1
    assert_equal(timeouts, 3)
    var sleeper = SleepPause()
    sleeper.pause(0)
    assert_equal(String(SessionError("why", "XX000")), "why")
    assert_equal(len(shipped()), 35)
    assert_true(Applied(1, "a", "refuse") == Applied(1, "a", "refuse"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
