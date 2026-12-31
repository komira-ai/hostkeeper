# =============================================================================
# test_testing_ras.mojo -- the helpers the tests of `sqlite_read` and `rasdaemon` stand on: the script splitter, the writer over
# SQLite, the probe that writes while the reader reads, and the two helpers that say a read did not fail when it should have.
# =============================================================================
#
# New in the Mojo port (the Rust tests have `rusqlite` for this). The helpers are in the package, so each line of them is run by
# a test: a statement that fails is the driver's text, not a crash of the test; a probe whose write fails says so in its field.
# Not ported: none (there is no Rust test of this file).
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from db import DbValue
from db_sqlite import SqliteDatabase
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_health.sqlite_read import Database, steady
from hostkeeper_daemon_health.testing_ras import (
    MODE_ALWAYS,
    MODE_BROKEN,
    MODE_COUNT,
    MODE_HOT_AFTER,
    MODE_ONCE,
    MODE_OWN,
    MODE_SHRINK,
    Writer,
    run_script,
    Probe,
    assert_rows,
    assert_strings,
    opened,
    refused,
    repeated,
    split_statements,
    steady_failure,
    strings,
    table_root,
    written,
)
from hostkeeper_daemon_health.sqlite_read_format import Row, Value
from hostkeeper_daemon_health.testing_scratch import Scratch


comptime RT = BlockingRuntime[NoopSink]
"""The runtime the driver's calls are made on: synchronous, it parks on nothing."""


struct SqlWriter(Writer):
    """One connection of SQLite (komira's `db_sqlite`) to a database file, which writes it; it closes when the writer is dropped.
    Held by the test file because the package cannot import the driver (BUCK `_TEST_DEPS`)."""

    var db: SqliteDatabase

    def __init__(out self, path: String) raises:
        self.db = SqliteDatabase(path)

    def try_exec(mut self, sql: String) -> String:
        """Runs one statement; the driver's error text when it failed, empty when it ran."""
        try:
            var rt = RT.new(NoopSink(_placeholder=UInt8(0)))
            ref reactor = rt.reactor()
            _ = self.db.execute[RT](reactor, sql, List[DbValue]())
        except e:
            return String(e)
        return String()

    def exec(mut self, sql: String) raises:
        """Runs one statement."""
        var failure = self.try_exec(sql)
        if failure.byte_length() > 0:
            raise Error(failure)

    def begin(mut self) raises:
        """Opens a write transaction (`BEGIN IMMEDIATE`)."""
        var rt = RT.new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()
        self.db.begin[RT](reactor)

    def commit(mut self) raises:
        """Commits the open transaction."""
        var rt = RT.new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()
        self.db.commit[RT](reactor)


def _failed(text: String) -> Bool:
    return text.byte_length() > 0


# Proves a script is split at its semicolons outside single quotes, and nothing but white space is a statement of its own. Catches a
# statement cut inside a quoted text, or an empty statement run.
def test_a_script_is_split_at_the_semicolons_outside_quotes() raises:
    assert_strings(split_statements(""), List[String]())
    assert_strings(split_statements(" ; ;\n"), List[String]())
    assert_strings(
        split_statements("CREATE TABLE t (a); INSERT INTO t VALUES ('x;y');\n INSERT INTO t VALUES ('')"),
        strings("CREATE TABLE t (a)", " INSERT INTO t VALUES ('x;y')", "\n INSERT INTO t VALUES ('')"),
    )


# Proves the writer runs what is valid and says what is not: a statement that fails gives the driver's text and runs nothing, `exec`
# raises it, a script stops at its first failure, a transaction commits what it holds; and a database that is not a table is refused.
# Catches a write that fails unnoticed.
def test_the_writer_runs_a_statement_and_says_why_one_fails() raises:
    var dir = Scratch.new("testing_ras_writer")
    var path = dir.join("w.db")
    var writer = SqlWriter(path)
    assert_false(_failed(writer.try_exec("CREATE TABLE t (a)")))
    assert_true(_failed(writer.try_exec("INSERT INTO nothing VALUES (1)")))
    assert_true("INSERT INTO nothing VALUES (1)" in writer.try_exec("INSERT INTO nothing VALUES (1)"))
    var raised = False
    try:
        writer.exec("NOT SQL")
    except e:
        raised = True
    assert_true(raised)
    raised = False
    try:
        run_script(writer, "INSERT INTO t VALUES (1); INSERT INTO nothing VALUES (2); INSERT INTO t VALUES (3)")
    except e:
        raised = True
    assert_true(raised)
    writer.begin()
    writer.exec("INSERT INTO t VALUES (4)")
    writer.commit()
    var db = opened(path)
    var rows = db.rows_after(table_root(db, "t"), 0, 10)
    assert_equal(len(rows), 2)
    assert_equal(rows[0].get(0), Value.integer(1))
    assert_equal(rows[1].get(0), Value.integer(4))
    raised = False
    try:
        _ = table_root(db, "none")
    except e:
        raised = True
    assert_true(raised)
    assert_equal(repeated("ab", 3).byte_length(), 6)
    _ = dir^


# Proves the probe says what failed beside its read: a write that fails (a table that is not there) and a file it cannot write (a
# directory that is not there) are in its `failure`; the rows it reads are its `rows`. Catches a probe whose own failure would be read
# as the reader's.
def test_a_probe_says_when_its_own_write_failed() raises:
    var dir = Scratch.new("testing_ras_probe")
    var path = written[SqlWriter](dir, "p.db", "CREATE TABLE x (a); INSERT INTO x VALUES (1)")
    var db = opened(path)
    var root = table_root(db, "x")
    var write = Probe[SqlWriter](MODE_ONCE, root, path)
    write.attempt(db)
    assert_true(_failed(write.failure))
    assert_equal(write.rows, 1)
    var put = Probe[SqlWriter](MODE_HOT_AFTER, root, path)
    put.path = dir.join("missing/p.db")
    put.attempt(db)
    assert_true(_failed(put.failure))
    var shrink = Probe[SqlWriter](MODE_SHRINK, root, path)
    shrink.path = dir.join("missing/p.db")
    shrink.attempt(db)
    assert_true(_failed(shrink.failure))
    _ = dir^


# Proves the two helpers that expect a failure raise when there is none: a database that opens is not refused, a read that is steady
# has no failure. Catches a test that passes because nothing failed.
def test_a_helper_that_expects_a_failure_raises_when_there_is_none() raises:
    var dir = Scratch.new("testing_ras_expect")
    var path = written[SqlWriter](dir, "e.db", "CREATE TABLE t (a); INSERT INTO t VALUES (1)")
    var raised = False
    try:
        _ = refused(path)
    except e:
        raised = True
    assert_true(raised)
    var db = opened(path)
    var probe = Probe[SqlWriter](MODE_COUNT, table_root(db, "t"), path)
    raised = False
    try:
        _ = steady_failure(db, probe)
    except e:
        raised = True
    assert_true(raised)
    steady(db, probe)
    assert_equal(probe.rows, 1)
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
