# =============================================================================
# test_pg_session.mojo -- one session on a real server: what it is set up with, what a failed statement does to it,
# what the server's refusals read as, and what the answers hold.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/session.rs
# (`a_connect_is_not_up_by_the_clients_typed_errors_only`,
# `a_session_ends_when_the_server_ends_it_and_not_for_a_refusal_or_a_wait_that_ran_out`,
# `a_write_a_constraint_refuses_names_the_table_and_the_constraint`) and tests/connect.rs
# (`a_refused_connection_names_neither_the_password_nor_the_file`, `a_database_where_nothing_listens_is_not_up`), and
# tests/schema.rs `a_database_with_synchronous_commit_off_is_refused`, against the server of `hostkeeper_testdb`.
#
# Differences from the Rust tests:
# - komira's error text has no table, no constraint and no `where` of a lock wait, so `describe` of a refusal is
#   `SEVERITY: message (SQLSTATE code)` alone: the table and the constraint of a refused write, and the row a lock
#   timeout waited for, are not in the expected texts. The session's ending reads as any text that is not a server's.
# - The test server takes SCRAM only, so a role that does not exist is told as the server tells a wrong password.
# - The server that answers `57P03` and the one that closes the connection without a word are not made: they need a
#   listening socket the test controls (`a_server_not_up_is_told_by_the_code_or_the_errno` of test_pg_error.mojo holds
#   the texts); a port where nothing listens is the last test, after the server is stopped.
# - `the_worker` test (`a_worker_runs_its_jobs_in_order_and_answers_nothing_once_gone`) is not ported: there is no
#   worker thread (see pool.mojo).
# - One server serves the file; each test makes a database of its own and migrates it where it needs the tables.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from db_postgres.wire.pg_types import OID_TEXT, PgValue

from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS, Timeouts
from hostkeeper_coordinator_store.migrate import apply, checked, shipped
from hostkeeper_coordinator_store.pg_error import (
    Fail,
    FailKind,
    ends_session,
    not_up,
    server_error,
    waited_out,
)
from hostkeeper_coordinator_store.session import (
    Dial,
    MigrateSession,
    Session,
    StatementCount,
    bool_at,
    int4_at,
    int8_at,
    text_at,
)


def _dial(server: TestServer, db: String, timeouts: Timeouts) raises -> Dial:
    """The dial of database `db` of `server`, made from a connection string as the coordinator makes it, whose
    application name is the database's."""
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


def _migrated(server: TestServer, db: String) raises -> Dial:
    """A database `db` of its own with every migration applied, and the dial of it."""
    server.create_database(db)
    var dial = _dial(server, db, TIMEOUTS)
    var session = dial.connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))
    return dial^


def _no_params() -> List[PgValue]:
    return List[PgValue]()


def _show(mut session: Session, setting: String) raises -> String:
    return text_at(session.query_one(String("SHOW ") + setting, _no_params()), 0, 0)


def _fail_of(mut session: Session, sql: String) raises -> Fail:
    """The failure `sql` raises on `session`; raises when it runs."""
    var out = Optional[Fail]()
    try:
        _ = session.query_one(sql, _no_params())
    except e:
        out = Optional[Fail](e.copy())
    if not out:
        raise Error("ran, and should not have: " + sql)
    return out.take()


def _connect_fail(dial: Dial) raises -> Fail:
    """The failure of a connect with `dial`; raises when it connects."""
    var out = Optional[Fail]()
    try:
        _ = dial.connect(StatementCount(), False)
    except e:
        out = Optional[Fail](e.copy())
    if not out:
        raise Error("connected, and should not have")
    return out.take()


# Proves: a session is made with the settings the store reads its tables by: the search path is the store's schema, a
# transaction is read committed and writable (read-only for a reading session), the statement and lock timeouts of the
# connection string's waits and the idle-in-transaction timeout are set, the application name is the string's; and the
# store's count of statements holds the three checks and the settings batch, then one per call.
# Catches: a session whose table names resolve to another schema, a reader that can write, and a count that misses a call.
def test_a_session_is_set_up_as_the_store_needs_it(server: TestServer) raises:
    server.create_database("pgs_set")
    var dial = _dial(server, "pgs_set", TIMEOUTS)
    var count = StatementCount()
    var session = dial.connect(count, False)
    assert_equal(count.value(), UInt64(4), "the three durability checks and the settings")
    assert_equal(_show(session, "search_path"), "hostkeeper")
    assert_equal(_show(session, "default_transaction_isolation"), "read committed")
    assert_equal(_show(session, "default_transaction_read_only"), "off")
    assert_equal(_show(session, "statement_timeout"), "5s")
    assert_equal(_show(session, "lock_timeout"), "3s")
    assert_equal(_show(session, "idle_in_transaction_session_timeout"), "5s")
    assert_equal(_show(session, "application_name"), "pgs_set")
    assert_equal(count.value(), UInt64(11))
    session.batch("SELECT 1")
    assert_equal(count.value(), UInt64(12))
    assert_false(session.closed())

    var reader = dial.connect(count, True)
    assert_equal(_show(reader, "default_transaction_read_only"), "on")
    var refused = Optional[Fail]()
    try:
        reader.batch("CREATE SCHEMA nope")
    except e:
        refused = Optional[Fail](e.copy())
    assert_true(Bool(refused))
    assert_equal(
        String(refused.value()), "ERROR: cannot execute CREATE SCHEMA in a read-only transaction (SQLSTATE 25006)"
    )
    assert_false(ends_session(refused.value().text, refused.value().closed))
    reader.close()
    assert_true(reader.closed())


# Proves: a database whose `synchronous_commit` is off is refused at connect with the text that says why, as a refusal of
# the store (not the client's error), and the same database takes the session again once the setting is gone.
# Catches: a coordinator that acknowledges a change the server has not made durable.
def test_a_database_with_synchronous_commit_off_is_refused(server: TestServer) raises:
    server.create_database("pgs_durable")
    server.execute("postgres", 'ALTER DATABASE "pgs_durable" SET synchronous_commit = off')
    var dial = _dial(server, "pgs_durable", TIMEOUTS)
    var fail = _connect_fail(dial)
    assert_true(fail.kind == FailKind.REFUSED)
    assert_equal(
        String(fail),
        "the database has synchronous_commit off; the coordinator acknowledges what is committed, so a commit must be on"
        " disk when it returns",
    )
    server.execute("postgres", 'ALTER DATABASE "pgs_durable" RESET synchronous_commit')
    var session = dial.connect(StatementCount(), False)
    assert_equal(_show(session, "synchronous_commit"), "on")


# Proves: a login the server refuses (a role that does not exist) and a database that does not exist fail the connect
# with the server's own words as the client's error, neither is "not up", and no text holds the password.
# Catches: a database that refuses the coordinator being waited on as one that is still starting, and a password in the
# text of a refused start.
def test_a_refused_connection_is_not_up_and_names_no_password(server: TestServer) raises:
    server.create_database("pgs_refuse")
    var dial = _dial(server, "pgs_refuse", TIMEOUTS)
    dial.config.user = "nobody_pgs"
    var login = _connect_fail(dial)
    assert_true(login.kind == FailKind.PG)
    var parsed = server_error(login.text)
    assert_true(Bool(parsed))
    assert_equal(parsed.value().severity, "FATAL")
    assert_true(parsed.value().code == "28P01" or parsed.value().code == "28000")
    assert_false(not_up(login.text))
    assert_equal(String(login).find(String(PASSWORD)).or_else(-1), -1)

    var other = _dial(server, "pgs_refuse", TIMEOUTS)
    other.config.database = "nodb"
    var missing = _connect_fail(other)
    assert_equal(String(missing), 'FATAL: database "nodb" does not exist (SQLSTATE 3D000)')
    assert_false(not_up(missing.text))


# Proves: a session that was ended by the server ends the session, while a statement the server refuses keeps it: a
# plain error (a division by zero), and a wait that ran out (a cancel, a lock taken NOWAIT, a lock not had within
# `lock_timeout`), which alone is `waited_out`. The text of each is the server's severity, message and SQLSTATE; after
# each refusal the same session answers the next statement; after the session is ended by another session every call
# fails, and each failure ends the session.
# Catches: a store that keeps writing on a dead session, one that drops a good session for a refused statement or a wait
# that ran out (so every write is refused until a revival).
def test_a_session_ends_when_the_server_ends_it_and_not_for_a_refusal_or_a_wait_that_ran_out(
    server: TestServer,
) raises:
    var dial = _migrated(server, "pgs_ends")
    var session = dial.connect(StatementCount(), False)
    var refused = _fail_of(session, "SELECT 1/0")
    assert_false(ends_session(refused.text, refused.closed))
    assert_false(waited_out(refused.text))
    assert_equal(String(refused), "ERROR: division by zero (SQLSTATE 22012)")

    var cancelled = _fail_of(
        session, "SELECT pg_cancel_backend(pg_backend_pid()), count(*) FROM generate_series(1, 1000000)"
    )
    assert_false(ends_session(cancelled.text, cancelled.closed))
    assert_true(waited_out(cancelled.text))
    assert_equal(String(cancelled), "ERROR: canceling statement due to user request (SQLSTATE 57014)")

    var holder = dial.connect(StatementCount(), False)
    holder.batch("BEGIN")
    holder.batch("SELECT * FROM lease FOR UPDATE")
    var locked = _fail_of(session, "SELECT * FROM lease FOR UPDATE NOWAIT")
    assert_false(ends_session(locked.text, locked.closed))
    assert_true(waited_out(locked.text))
    assert_equal(String(locked), 'ERROR: could not obtain lock on row in relation "lease" (SQLSTATE 55P03)')
    session.batch("SET lock_timeout = '50ms'")
    var timed_out = _fail_of(session, "SELECT * FROM lease FOR UPDATE")
    assert_false(ends_session(timed_out.text, timed_out.closed))
    assert_true(waited_out(timed_out.text))
    assert_equal(String(timed_out), "ERROR: canceling statement due to lock timeout (SQLSTATE 55P03)")
    session.batch("SELECT 1")
    holder.batch("ROLLBACK")

    var pid = session.backend_pid()
    server.execute("pgs_ends", "SELECT pg_terminate_backend(" + String(pid) + ")")
    var ended = _fail_of(session, "SELECT 1")
    var again = _fail_of(session, "SELECT 1")
    assert_true(ends_session(ended.text, ended.closed), String(ended))
    assert_true(ends_session(again.text, again.closed), String(again))
    assert_false(waited_out(ended.text))
    assert_false(waited_out(again.text))


# Proves: the text of a statement a constraint of the coordinator's tables refuses is the server's: a second row of one
# release (its primary key) and a release index digest that is not one (a check). Such a refusal keeps the session.
# Catches: a refused write told as a lost session, or with nothing to say which constraint refused it.
def test_a_write_a_constraint_refuses_keeps_the_session(server: TestServer) raises:
    var dial = _migrated(server, "pgs_constraint")
    var session = dial.connect(StatementCount(), False)
    var insert = String(
        "INSERT INTO releases (service, version, targets, release_index_digest) VALUES ('web', '1.0', '{}', $1)"
    )
    var params = List[PgValue]()
    params.append(PgValue.null(OID_TEXT))
    assert_equal(session.execute(insert, params), UInt64(1))
    var twice = Optional[Fail]()
    try:
        _ = session.execute(insert, params)
    except e:
        twice = Optional[Fail](e.copy())
    assert_true(Bool(twice))
    assert_false(ends_session(twice.value().text, twice.value().closed))
    assert_equal(
        String(twice.value()),
        'ERROR: duplicate key value violates unique constraint "releases_pkey" (SQLSTATE 23505)',
    )
    var not_a_digest = _fail_of(
        session,
        "INSERT INTO releases (service, version, targets, release_index_digest) VALUES ('web', '2.0', '{}', 'abc')"
        " RETURNING 1",
    )
    assert_false(ends_session(not_a_digest.text, not_a_digest.closed))
    assert_equal(
        String(not_a_digest),
        'ERROR: new row for relation "releases" violates check constraint "releases_index_digest" (SQLSTATE 23514)',
    )
    session.batch("SELECT 1")


# Proves: the calls of a session answer what they ask for: `execute` the rows it changed, `query` its rows by the types
# of the parameters (text, bigint, integer), `query_one` exactly one row and `query_opt` at most one (a count that
# is not that is the client's error, which ends the session), `query_text` every column as text with a NULL as empty,
# and a cell read as the wrong type, or a NULL, or past the row or column, is the store's refusal, not a crash.
# Catches: a parameter sent as the wrong type, a row count that is not checked, and a cell read that aborts.
def test_the_calls_of_a_session_answer_what_they_ask_for(server: TestServer) raises:
    var dial = _migrated(server, "pgs_calls")
    var count = StatementCount()
    var session = dial.connect(count, False)
    var first = List[PgValue]()
    first.append(PgValue.text("a"))
    first.append(PgValue.int8(Int64(5)))
    assert_equal(session.execute("INSERT INTO spent_tokens (jti, until_unix) VALUES ($1, $2)", first), UInt64(1))
    var second = List[PgValue]()
    second.append(PgValue.text("b"))
    second.append(PgValue.int8(Int64(9)))
    assert_equal(session.execute("INSERT INTO spent_tokens (jti, until_unix) VALUES ($1, $2)", second), UInt64(1))

    var floor = List[PgValue]()
    floor.append(PgValue.int8(Int64(6)))
    var rows = session.query("SELECT jti, until_unix FROM spent_tokens WHERE until_unix > $1 ORDER BY jti", floor)
    assert_equal(rows.__len__(), 1)
    assert_equal(text_at(rows, 0, 0), "b")
    assert_equal(int8_at(rows, 0, 1), Int64(9))

    var small = List[PgValue]()
    small.append(PgValue.int4(Int32(41)))
    assert_equal(int4_at(session.query_one("SELECT $1::int + 1", small), 0, 0), Int32(42))
    assert_true(bool_at(session.query_one("SELECT true", _no_params()), 0, 0))
    assert_equal(session.query_opt("SELECT 1 WHERE false", _no_params()).__len__(), 0)
    assert_equal(session.query_opt("SELECT 1", _no_params()).__len__(), 1)

    var none = _fail_of(session, "SELECT 1 WHERE false")
    assert_equal(String(none), "query returned an unexpected number of rows")
    assert_true(ends_session(none.text, none.closed))
    var many = Optional[Fail]()
    try:
        _ = session.query_opt("SELECT generate_series(1, 2)", _no_params())
    except e:
        many = Optional[Fail](e.copy())
    assert_true(Bool(many))
    assert_equal(String(many.value()), "query returned an unexpected number of rows")

    var text = session.query_text("SELECT 1, NULL, 'x' UNION ALL SELECT 2, 'y', NULL ORDER BY 1")
    assert_equal(len(text), 2)
    assert_equal(len(text[0]), 3)
    assert_equal(text[0][0], "1")
    assert_equal(text[0][1], "")
    assert_equal(text[0][2], "x")
    assert_equal(text[1][1], "y")
    assert_equal(text[1][2], "")
    var text_failed = Optional[Fail]()
    try:
        _ = session.query_text("SELECT 1/0")
    except e:
        text_failed = Optional[Fail](e.copy())
    assert_true(Bool(text_failed))
    assert_equal(String(text_failed.value()), "ERROR: division by zero (SQLSTATE 22012)")

    var null_cell = session.query_one("SELECT NULL::text, 'x'::text", _no_params())
    var refused = List[String]()
    try:
        _ = text_at(null_cell, 0, 0)
    except e:
        refused.append(String(e))
    try:
        _ = int8_at(null_cell, 0, 1)
    except e:
        refused.append(String(e))
    try:
        _ = int4_at(null_cell, 0, 1)
    except e:
        refused.append(String(e))
    try:
        _ = bool_at(null_cell, 0, 0)
    except e:
        refused.append(String(e))
    try:
        _ = text_at(null_cell, 1, 0)
    except e:
        refused.append(String(e))
    assert_equal(len(refused), 5)
    assert_equal(refused[0], "the database answered a cell that is not text (row 0, column 0)")
    assert_equal(refused[1], "the database answered a cell that is not a bigint (row 0, column 1)")
    assert_equal(refused[2], "the database answered a cell that is not an integer (row 0, column 1)")
    assert_equal(refused[3], "the database answered a cell that is not a boolean (row 0, column 0)")
    assert_equal(refused[4], "the database answered a cell that is not text (row 1, column 0)")
    assert_true(count.value() > UInt64(10))


# Proves: a port where nothing listens fails the connect as a server that is not up, told from a refusal by the
# connection's error, with a text that holds no password. It runs last: the server is stopped first.
# Catches: a database that is still starting being reported as one that refused the coordinator.
def test_a_database_where_nothing_listens_is_not_up(mut server: TestServer) raises:
    server.create_database("pgs_down")
    var dial = _dial(server, "pgs_down", TIMEOUTS)
    server.stop()
    var fail = _connect_fail(dial)
    assert_true(fail.kind == FailKind.PG)
    assert_true(not_up(fail.text), fail.text)
    assert_equal(String(fail).find(String(PASSWORD)).or_else(-1), -1)


def main() raises:
    var server = TestServer.start()
    test_a_session_is_set_up_as_the_store_needs_it(server)
    test_a_database_with_synchronous_commit_off_is_refused(server)
    test_a_refused_connection_is_not_up_and_names_no_password(server)
    test_a_session_ends_when_the_server_ends_it_and_not_for_a_refusal_or_a_wait_that_ran_out(server)
    test_a_write_a_constraint_refuses_keeps_the_session(server)
    test_the_calls_of_a_session_answer_what_they_ask_for(server)
    test_a_database_where_nothing_listens_is_not_up(server)
    server.stop()
