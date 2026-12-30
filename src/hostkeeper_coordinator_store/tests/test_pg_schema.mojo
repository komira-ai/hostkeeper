# =============================================================================
# test_pg_schema.mojo -- the schema as the Postgres store meets it: what an older release is refused, what a start refuses of
# the server, the audit table's trigger, the lock's fence, and the coordinators that share a database.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/schema.rs: `a_migration_marked_refuse_stops_an_older_release_and_may_run_does_not`,
# `an_older_release_is_refused_on_a_database_with_0003`, `a_desired_row_written_before_0003_reads_as_never_written`,
# `a_database_with_synchronous_commit_off_is_refused`, `the_audit_table_refuses_update_delete_and_truncate`,
# `a_commit_on_a_session_without_the_lock_fails`, `coordinators_share_the_database_and_an_exclusive_taker_is_refused` and, at the
# store, `the_lock_is_free_at_once_after_every_stop` and `..._after_every_drop`.
#
# Not here: `a_fresh_database_gets_every_migration_in_order`, the failing-migration, runner-text, concurrent-start and
# runner-lock cases are `test_pg_migrate.mojo`'s; the lock after a stop inside an aborted transaction is `test_pg_pool.mojo`'s.
#
# Differences from the Rust tests:
# - A session of the test's own is a `Session` from `Dial.connect`; a refusal is the `Fail` it raises, whose text is the
#   server's message with its SQLSTATE, so each refusal is found in the text.
# - The desired row of the release before is read by the store's own start, and its write record is the one the load gives.
# - A drop is `Postgres.stop` (the store has no destructor that reaches its sessions: they close when the last handle goes).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from db_postgres.wire.pg_types import PgValue

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.commit import Commit
from hostkeeper_coordinator_store.conformance_data import lines
from hostkeeper_coordinator_store.database_error import DatabaseError
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import ApplyError, Retry, Shipped, apply, checked, shipped
from hostkeeper_coordinator_store.postgres import Postgres, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount
from hostkeeper_coordinator_store.writer_types import LOCK_KEY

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
    server.create_database("tpl")
    var runner = MigrateSession(_dial(server, "tpl").connect(StatementCount(), False))
    _ = apply(runner, checked(shipped()))


def _clone(server: TestServer, db: String) raises:
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _prefix(count: Int) -> List[Shipped]:
    """The first `count` migrations: the set of a release that ships no more."""
    var all = shipped()
    var out = List[Shipped]()
    for i in range(count):
        out.append(all[i].copy())
    return out^


def _open(server: TestServer, db: String, holder: String) raises -> Postgres[SettableClock]:
    var started = open_store(_dsn(server, db), _options(), holder, AT, SettableClock(SPENT_NOW))
    return started.store.copy()


def _refused(server: TestServer, db: String, holder: String) raises -> DatabaseError:
    """The error of a start that must be refused."""
    var dsn = _dsn(server, db)
    var error = Optional[DatabaseError]()
    try:
        _ = open_store(dsn, _options(), holder, AT, SettableClock(SPENT_NOW))
    except e:
        error = Optional[DatabaseError](e^)
    if not error:
        raise Error("the start of " + holder + " was not refused")
    return error.take()


def _try_lock(mut session: Session) raises -> Bool:
    var rows = session.query_one("SELECT pg_try_advisory_lock($1)", [PgValue.int8(Int64(LOCK_KEY))])
    return rows.row(0).get_bool(0)


def _fails(mut session: Session, sql: String) raises -> String:
    """The text of the failure `sql` ends in."""
    try:
        _ = session.execute(sql, List[PgValue]())
    except fail:
        return String(fail)
    raise Error("the statement was not refused: " + sql)


# Proves: a database that holds a migration this build does not know is refused when that migration says `refuse`, with the
# text that names it, and taken when it says `may-run`.
# Catches: an older release that starts on a schema it would act wrongly on, or one that is refused for a migration that only
# added.
def test_a_migration_marked_refuse_stops_an_older_release_and_may_run_does_not(server: TestServer) raises:
    _clone(server, "sch_refuse")
    var first = _open(server, "sch_refuse", "first")
    first.stop()
    var next = String(NEWEST + 1)
    server.execute(
        "sch_refuse",
        "INSERT INTO hostkeeper.schema_version (version, name, older_releases) VALUES (" + next + ", 'later', 'refuse')",
    )
    var error = _refused(server, "sch_refuse", "older")
    assert_true(error.kind == DatabaseError.SCHEMA)
    assert_equal(String(error), "the database's schema is newer than this coordinator (migration " + next + ", later)")
    server.execute(
        "sch_refuse", "UPDATE hostkeeper.schema_version SET older_releases = 'may-run' WHERE version = " + next
    )
    var older = _open(server, "sch_refuse", "older")
    older.stop()


# Proves: the release before this one, which ships migrations 1 and 2 only, is refused on a database this release migrated,
# naming 3: the runner of the release before, given its own set, answers `the database's schema is newer than this
# coordinator (migration 3, generations)` and runs nothing, because 3 says older releases must not run on it.
# Catches: an older coordinator that starts on the database and writes a desired state without raising its generation, so a
# writer's `if_generation` would pass against a state it never saw.
def test_an_older_release_is_refused_on_a_database_with_0003(server: TestServer) raises:
    _clone(server, "sch_older")
    var runner = MigrateSession(_dial(server, "sch_older").connect(StatementCount(), False))
    var older = checked(_prefix(2))
    var refused = False
    try:
        _ = apply(runner, older)
    except error:
        refused = True
        assert_true(error.kind == ApplyError.NEWER)
        assert_equal(error.version, 3)
        assert_equal(String(error), "the database's schema is newer than this coordinator (migration 3, generations)")
    assert_true(refused)
    assert_equal(server.column("sch_older", "SELECT max(version)::text FROM hostkeeper.schema_version")[0], "35")


# Proves: this release starts on a database the release before wrote: a desired state written under 1 and 2 (with its
# registry) is loaded as it was after 3 runs, its write record read as never written (generation 0, no write id, nothing
# replaced).
# Catches: a migration that makes rows of the release before unreadable, or reads them as a write this release never saw.
def test_a_desired_row_written_before_0003_reads_as_never_written(server: TestServer) raises:
    server.create_database("sch_before")
    server.execute("postgres", 'ALTER DATABASE "sch_before" SET search_path TO hostkeeper')
    var runner = MigrateSession(_dial(server, "sch_before").connect(StatementCount(), False))
    var older = checked(_prefix(2))
    _ = apply(runner, older)
    var session = runner^.into_session()
    session.close()
    server.execute(
        "sch_before",
        "INSERT INTO hostkeeper.desired (service, version, max_updating, min_up, release_digest) VALUES "
        "('web', '1.0', '{\"frontend\":1,\"storage\":1,\"daemon\":2,\"mac-daemon\":2}', "
        "'{\"storage\":0,\"frontend\":0}', repeat('ab', 32)); "
        "INSERT INTO hostkeeper.desired_digests (service, version, release) VALUES "
        "('web', '1.0', to_jsonb(repeat('ab', 32)));",
    )
    var started = open_store(_dsn(server, "sch_before"), _options(), "this release", AT, SettableClock(SPENT_NOW))
    assert_equal(server.column("sch_before", "SELECT max(version)::text FROM hostkeeper.schema_version")[0], "35")
    assert_equal(started.loaded.desired.desired.get("web").value().version.as_str(), "1.0")
    assert_equal(len(started.loaded.desired.digests.get("web").value()), 1)
    assert_equal(len(started.loaded.desired.records), 0)
    assert_equal(
        server.column(
            "sch_before",
            "SELECT generation::text || '|' || coalesce(write_id, '-') || '|' || coalesce(replaced_version, '-') || '|' ||"
            " coalesce(replaced_min_up::text, '-') FROM hostkeeper.desired",
        )[0],
        "0|-|-|-",
    )
    started.store.stop()


# Proves: a database whose `synchronous_commit` is off is refused at the start with the text that says why, since the
# coordinator acknowledges what is committed.
# Catches: a coordinator that acknowledges a change the server has not made durable.
def test_a_database_with_synchronous_commit_off_is_refused(server: TestServer) raises:
    _clone(server, "sch_durable")
    server.execute("postgres", 'ALTER DATABASE "sch_durable" SET synchronous_commit = off')
    var error = _refused(server, "sch_durable", "durable")
    assert_true(error.kind == DatabaseError.REFUSED)
    assert_equal(
        String(error),
        "the database refused the coordinator: the database has synchronous_commit off; the coordinator acknowledges what is"
        " committed, so a commit must be on disk when it returns",
    )


# Proves: the audit table refuses UPDATE, DELETE and TRUNCATE from any session, each with the trigger's message, and the line
# committed is still there.
# Catches: an audit line that a client with the schema's rights can change or remove.
def test_the_audit_table_refuses_update_delete_and_truncate(server: TestServer) raises:
    _clone(server, "sch_audit")
    var store = _open(server, "sch_audit", "audit")
    var change = Commit()
    change.audit = lines(1, 1)
    store.commit(change)
    var client = _dial(server, "sch_audit").connect(StatementCount(), False)
    var update = _fails(client, "UPDATE hostkeeper.audit SET reason = 'changed'")
    var delete = _fails(client, "DELETE FROM hostkeeper.audit")
    var truncate = _fails(client, "TRUNCATE hostkeeper.audit")
    assert_true("the audit table is append-only: UPDATE is refused" in update)
    assert_true("the audit table is append-only: DELETE is refused" in delete)
    assert_true("the audit table is append-only: TRUNCATE is refused" in truncate)
    assert_equal(server.column("sch_audit", "SELECT seq::text || ' ' || reason FROM hostkeeper.audit")[0], "1 change 1")
    store.stop()


# Proves: an update of the lease from a session that does not hold the coordinator's advisory lock is refused with the
# fence's message; the same session, once it holds the lock, can make it, and can take the lock only once the store has let go
# of it.
# Catches: a deposed coordinator that could still commit, and a fence keyed to another lock than the one the store takes.
def test_a_commit_on_a_session_without_the_lock_fails(server: TestServer) raises:
    _clone(server, "sch_fence")
    var store = _open(server, "sch_fence", "fenced")
    var client = _dial(server, "sch_fence").connect(StatementCount(), False)
    var bump = "UPDATE hostkeeper.\"lease\" SET commits = commits + 1"
    assert_true("this session does not hold the coordinator's lock of the database" in _fails(client, bump))
    assert_false(_try_lock(client))
    store.stop()
    assert_true(_try_lock(client))
    assert_equal(client.execute(bump, List[PgValue]()), 1)
    client.close()


# Proves: any number of coordinators hold the database's lock together, each raising the epoch by one; a session that asks for
# the lock exclusively (the release before this one, an import) is refused while any of them runs, and takes it once the last
# has stopped; and a coordinator is refused, with the one text for it, while a session holds the lock exclusively, and the
# refused start does not raise the epoch.
# Catches: a second coordinator that cannot start beside the first (which makes a start-first update impossible), and a
# release before this one that starts beside a coordinator of this one.
def test_coordinators_share_the_database_and_an_exclusive_taker_is_refused(server: TestServer) raises:
    _clone(server, "sch_share")
    var first = _open(server, "sch_share", "first")
    var second = _open(server, "sch_share", "second")
    assert_equal(second.epoch().value(), first.epoch().value() + 1)
    var client = _dial(server, "sch_share").connect(StatementCount(), False)
    assert_false(_try_lock(client))
    first.stop()
    assert_false(_try_lock(client))
    second.stop()
    assert_true(_try_lock(client))
    var error = _refused(server, "sch_share", "third")
    assert_true(error.kind == DatabaseError.LOCKED)
    assert_equal(String(error), "another coordinator holds the lock of this database")
    assert_equal(server.column("sch_share", "SELECT epoch::text FROM hostkeeper.\"lease\"")[0], "2")
    client.close()


# Proves: once a store is stopped, and once its last handle is dropped, its advisory lock is free for another session at
# once, in each of a number of cycles of start, end and try.
# Catches: a lock still held a moment after the store is gone, which makes a successor's start fail.
def test_the_lock_is_free_at_once_after_every_stop_and_every_drop(server: TestServer) raises:
    _clone(server, "sch_cycles")
    var client = _dial(server, "sch_cycles").connect(StatementCount(), False)
    for cycle in range(10):
        var store = _open(server, "sch_cycles", "cycle")
        assert_false(_try_lock(client))
        if cycle % 2 == 0:
            store.stop()
        else:
            _drop(store^)
        assert_true(_try_lock(client))
        _ = client.query_one("SELECT pg_advisory_unlock_all()", List[PgValue]())
    client.close()


def _drop(var store: Postgres[SettableClock]):
    """The last handle of `store` goes."""
    _ = store^


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_a_migration_marked_refuse_stops_an_older_release_and_may_run_does_not(server)
    test_an_older_release_is_refused_on_a_database_with_0003(server)
    test_a_desired_row_written_before_0003_reads_as_never_written(server)
    test_a_database_with_synchronous_commit_off_is_refused(server)
    test_the_audit_table_refuses_update_delete_and_truncate(server)
    test_a_commit_on_a_session_without_the_lock_fails(server)
    test_coordinators_share_the_database_and_an_exclusive_taker_is_refused(server)
    test_the_lock_is_free_at_once_after_every_stop_and_every_drop(server)
    server.stop()
