# =============================================================================
# test_sqlite_read.mojo -- the daemon's reader of the SQLite file format, against databases SQLite itself wrote (through komira's
# `db_sqlite`, in a scratch directory): a b-tree of three levels read whole and after a rowid, every serial type, payloads that
# spill to overflow pages, the schema's tables and their columns, a column added later; refused as SQLite would not read them as
# they are: WAL mode, UTF-16, a hot journal, a write during the read; and a database being written, which is read without a
# lock and never holds its writer back.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/sqlite_read.rs, the tests that need a database SQLite wrote (8 of its 12 tests):
# a_deep_table_reads_as_sqlite_holds_it, every_serial_type_reads_back, payloads_spilled_to_overflow_pages_read_whole,
# the_schema_lists_tables_and_their_columns, a_row_before_an_added_column_lacks_it, wal_mode_and_utf16_are_refused,
# a_read_counts_only_when_no_write_crossed_it and a_journal_or_file_that_cannot_be_looked_at_is_an_error. The four tests of files
# built page by page (a_broken_header_is_refused_by_what_is_wrong, a_broken_schema_row_is_refused,
# broken_pages_and_cells_are_refused and a_b_tree_that_loops_or_is_too_deep_ends) are in test_sqlite_read_pages.mojo.
# Not ported: none.
#
# New in the Mojo port: a_database_being_written_is_read_without_a_lock and a_write_that_spilled_its_journal_reads_busy, which
# hold a write transaction open with `db_sqlite` while the reader reads (the step's requirement), and
# a_file_past_its_bound_is_refused (the reader holds the file whole: `sqlite_read`'s first deviation).
#
# Where the Mojo differs from the Rust: the databases are written statement by statement through `SqlWriter` (`testing_ras`),
# with SQL that builds the same rows (a recursive query for the thousands of rows the Rust inserts in a loop); the closures of
# the steady-read test are the modes of `Probe`; `steady` runs an `Attempt` that keeps what it read.
# =============================================================================

from libc.posix_io import RawWriteFd
from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from db import DbValue
from db_sqlite import SqliteDatabase
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import mkdir, read_file, remove_tree, symlink, unlink

from hostkeeper_daemon_health.sqlite_read import (
    ATTEMPTS,
    MAX_FILE,
    Database,
    exists,
    steady,
    steady_max_rowid,
    steady_rows_after,
    steady_tables,
)
from hostkeeper_daemon_health.sqlite_read_format import Row, SqliteError, Value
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
    hot_journal,
    journal_of,
    opened,
    put_bytes,
    refused,
    repeated,
    steady_failure,
    strings,
    table_root,
    written,
)
from hostkeeper_daemon_health.testing_ras_pages import zeros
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


def _text(s: String) -> Value:
    return Value.string(s)


def _values(*items: Value) -> List[Value]:
    var out = List[Value]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


# The row `i` of the deep table: its `id` is the rowid alias (null in the record), its text is `x` written 40 + i % 50 times.
def _deep_row(i: Int) -> Row:
    return Row(Int64(i), _values(Value.null(), _text(repeated("x", 40 + i % 50)), Value.integer(Int64(i))))


def _deep_rows(first: Int, last: Int) -> List[Row]:
    var out = List[Row]()
    for i in range(first, last + 1):
        out.append(_deep_row(i))
    return out^


# Proves every row of a table of three levels of pages reads as SQLite holds it, in rowid order, the rowid alias `id` as null in the
# record and the rowid its key; the rows after a rowid are the ones after it; a limit stops the walk; the largest rowid is SQLite's
# `max(id)`. Catches a child of an interior page skipped or read twice, the right-most child left out, the rows after a rowid starting
# one early or late, a limit not kept.
def test_a_deep_table_reads_as_sqlite_holds_it() raises:
    var dir = Scratch.new("sqlite_deep")
    var path = written[SqlWriter](
        dir,
        "deep.db",
        "PRAGMA page_size = 512; CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b INTEGER); "
        + "INSERT INTO t (a, b) WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000) "
        + "SELECT substr('"
        + repeated("x", 90)
        + "', 1, 40 + i % 50), i FROM n",
    )
    var db = opened(path)
    var root = table_root(db, "t")
    var tables = db.tables()
    assert_strings(tables.get("t").value().columns, strings("id", "a", "b"))
    assert_rows(db.rows_after(root, 0, Int.max), _deep_rows(1, 3000))
    assert_rows(db.rows_after(root, 1500, 10), _deep_rows(1501, 1510))
    var limits = List[Int]()
    limits.append(1)
    limits.append(5)
    limits.append(36)
    limits.append(37)
    limits.append(38)
    limits.append(700)
    for i in range(len(limits)):
        assert_rows(db.rows_after(root, 0, limits[i]), _deep_rows(1, limits[i]))
    assert_equal(len(db.rows_after(root, 2995, 10)), 5)
    assert_equal(len(db.rows_after(root, 3000, 10)), 0)
    assert_equal(db.max_rowid(root).value(), Int64(3000))
    _ = dir^


# Proves each serial type SQLite writes reads back as its value: null, 0 and 1 (no bytes), integers of 1, 2, 3, 4, 6 and 8 bytes, a
# negative one, a real, a text and a blob; a negative rowid (a 9-byte varint) reads in rowid order before the others. Catches an
# integer read unsigned, of the wrong width, or a serial type taken for another.
def test_every_serial_type_reads_back() raises:
    var dir = Scratch.new("sqlite_types")
    var path = written[SqlWriter](
        dir,
        "types.db",
        "CREATE TABLE v (a, b, c, d, e, f, g, h, i, j, k, l, m); "
        + "INSERT INTO v VALUES (0, 1, 100, 1000, 100000, 10000000, 1099511627776, "
        + "-9223372036854775808, 1.5, 'text', X'0102', NULL, -1); "
        + "INSERT INTO v (rowid, a) VALUES (-1, 'negative')",
    )
    var db = opened(path)
    var root = table_root(db, "v")
    var rows = db.rows_after(root, Int64.min, 10)
    assert_equal(len(rows), 2)
    assert_equal(rows[0].rowid, Int64(-1))
    assert_equal(rows[0].get(0), _text("negative"))
    for i in range(1, 13):
        assert_equal(rows[0].get(i), Value.null())
    var blob = List[UInt8]()
    blob.append(1)
    blob.append(2)
    var expect = Row(
        1,
        _values(
            Value.integer(0),
            Value.integer(1),
            Value.integer(100),
            Value.integer(1000),
            Value.integer(100000),
            Value.integer(10000000),
            Value.integer(1099511627776),
            Value.integer(Int64.min),
            Value.real(1.5),
            _text("text"),
            Value.bytes(blob),
            Value.null(),
            Value.integer(-1),
        ),
    )
    assert_equal(rows[1], expect)
    assert_equal(rows[0].get(20), Value.null())
    assert_equal(db.max_rowid(root).value(), Int64(1))
    _ = dir^


# Proves a text that fits its page, one whose local part is the most a cell keeps, and ones that spill to one, two or more overflow
# pages, by either of SQLite's rules of the local part, each reads back whole. Catches the local part of a spilled payload sized by
# the wrong rule, an overflow page's link or its first 4 bytes read as data.
def test_payloads_spilled_to_overflow_pages_read_whole() raises:
    var dir = Scratch.new("sqlite_overflow")
    var lengths = List[Int]()
    lengths.append(10)
    lengths.append(4050)
    lengths.append(4058)
    lengths.append(4059)
    lengths.append(4060)
    lengths.append(4086)
    lengths.append(4087)
    lengths.append(5000)
    lengths.append(9000)
    lengths.append(20000)
    for n in range(4080, 4096):
        lengths.append(n)
    var sql = String("CREATE TABLE o (x TEXT); BEGIN;")
    for i in range(len(lengths)):
        var n = String(lengths[i])
        sql += "INSERT INTO o VALUES (substr(replace(hex(zeroblob(" + n + ")), '0', 'y'), 1, " + n + "));"
    sql += "COMMIT;"
    var path = written[SqlWriter](dir, "overflow.db", sql)
    var db = opened(path)
    var root = table_root(db, "o")
    var rows = db.rows_after(root, 0, Int.max)
    assert_equal(len(rows), len(lengths))
    for i in range(len(lengths)):
        assert_equal(rows[i].values[0], _text(repeated("y", lengths[i])))
    _ = dir^


# Proves the schema lists its tables alone (not an index or a view), by their name lowercased, each with its columns: quoted names
# unquoted, a type with a comma in its parentheses, a default with a comma in its quotes, and the table constraints left out; a
# column it lacks is none. Catches an index taken for a table, a constraint taken for a column, a list split inside parentheses or
# quotes.
def test_the_schema_lists_tables_and_their_columns() raises:
    var dir = Scratch.new("sqlite_schema")
    var path = written[SqlWriter](
        dir,
        "schema.db",
        'CREATE TABLE "q t" ("a b" TEXT, `c` INT, [d e] REAL, f NUMERIC(10, 2), '
        + "g TEXT DEFAULT 'x,y', PRIMARY KEY (f), UNIQUE (g), CHECK (f > 0), "
        + "CONSTRAINT k FOREIGN KEY (c) REFERENCES MixedCase (a)); "
        + "CREATE TABLE MixedCase (A INT); "
        + "CREATE INDEX i ON MixedCase (A); "
        + "CREATE VIEW w AS SELECT * FROM MixedCase",
    )
    var db = opened(path)
    var tables = db.tables()
    assert_strings(tables.names(), strings("mixedcase", "q t"))
    var q = tables.get("q t").value().copy()
    assert_strings(q.columns, strings("a b", "c", "d e", "f", "g"))
    assert_equal(q.column("g").value(), 4)
    assert_false(Bool(q.column("zz")))
    var mixed = tables.get("mixedcase").value().copy()
    assert_strings(mixed.columns, strings("a"))
    assert_false(Bool(db.max_rowid(mixed.root)))
    assert_false(Bool(tables.get("w")))
    assert_false(Bool(tables.get("i")))
    _ = dir^


# Proves a row written before a column was added reads with fewer values, the added one null. Catches a short record taken for a
# malformed one, or its values shifted.
def test_a_row_before_an_added_column_lacks_it() raises:
    var dir = Scratch.new("sqlite_alter")
    var path = written[SqlWriter](
        dir,
        "alter.db",
        "CREATE TABLE t (a TEXT); INSERT INTO t VALUES ('old'); "
        + "ALTER TABLE t ADD COLUMN b TEXT; INSERT INTO t VALUES ('new', 'b')",
    )
    var db = opened(path)
    var t = db.tables().get("t").value().copy()
    assert_strings(t.columns, strings("a", "b"))
    var rows = db.rows_after(t.root, 0, 10)
    assert_equal(len(rows), 2)
    assert_equal(len(rows[0].values), 1)
    assert_equal(rows[0].values[0], _text("old"))
    assert_equal(rows[0].get(1), Value.null())
    assert_equal(len(rows[1].values), 2)
    assert_equal(rows[1].values[0], _text("new"))
    assert_equal(rows[1].values[1], _text("b"))
    _ = dir^


# Proves a database in WAL mode and one whose text is UTF-16 are refused, by name. Catches a WAL database read from its file alone,
# which lacks its newest pages, or UTF-16 text read as UTF-8.
def test_wal_mode_and_utf16_are_refused() raises:
    var dir = Scratch.new("sqlite_modes")
    var wal = written[SqlWriter](dir, "wal.db", "PRAGMA journal_mode = WAL; CREATE TABLE t (a); INSERT INTO t VALUES (1)")
    assert_equal(refused(wal), SqliteError.wal())
    var utf16 = written[SqlWriter](
        dir, "utf16.db", "PRAGMA encoding = 'UTF-16le'; CREATE TABLE t (a); INSERT INTO t VALUES ('x')"
    )
    assert_equal(refused(utf16), SqliteError.encoding())
    assert_equal(String(SqliteError.encoding()), "its text encoding is not UTF-8")
    assert_equal(String(SqliteError.wal()), "the database is in WAL mode")
    _ = dir^


# Proves a read is counted only when no write was in progress around it and the change counter did not move: a hot journal before
# every attempt is refused `Busy` with no read made; a write during the first read is read again, and counted the second time; a hot
# journal found after the read is refused; a write during every read is refused after the attempts; a journal SQLite left with its
# header zeroed, or shorter than its magic, is no write. Catches a read taken while rasdaemon wrote, a torn read counted, or a journal
# left behind read as a write forever.
def test_a_read_counts_only_when_no_write_crossed_it() raises:
    var dir = Scratch.new("sqlite_steady")
    var path = written[SqlWriter](dir, "steady.db", "CREATE TABLE t (a); INSERT INTO t VALUES (1)")
    var db = opened(path)
    var root = table_root(db, "t")
    var count = Probe[SqlWriter](MODE_COUNT, root, path)
    steady(db, count)
    assert_equal(count.rows, 1)
    assert_equal(count.reads, 1)

    put_bytes(journal_of(path), hot_journal())
    count.reads = 0
    assert_equal(steady_failure(db, count), SqliteError.busy())
    assert_equal(count.reads, 0)
    put_bytes(journal_of(path), zeros(12))
    steady(db, count)
    assert_equal(count.rows, 1)
    var short = List[UInt8]()
    short.append(0xD9)
    short.append(0xD5)
    short.append(0x05)
    put_bytes(journal_of(path), short)
    steady(db, count)
    assert_equal(count.rows, 1)
    unlink(journal_of(path))

    var once = Probe[SqlWriter](MODE_ONCE, root, path)
    steady(db, once)
    assert_equal(once.rows, 2)
    assert_equal(once.reads, 2)

    var always = Probe[SqlWriter](MODE_ALWAYS, root, path)
    assert_equal(steady_failure(db, always), SqliteError.busy())
    assert_equal(always.reads, ATTEMPTS)

    var broken = Probe[SqlWriter](MODE_BROKEN, root, path)
    steady(db, broken)
    assert_equal(broken.rows, 6)
    assert_equal(broken.reads, 2)

    var own = Probe[SqlWriter](MODE_OWN, root, path)
    assert_equal(steady_failure(db, own), SqliteError.malformed("a page number past the file"))

    var grow = Probe[SqlWriter](MODE_COUNT, root, path)
    grow.limit = Int.max
    var inserts = (
        "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200) "
        + "INSERT INTO t SELECT replace(hex(zeroblob(150)), '0', 'g') FROM n"
    )
    run_script(grow.writer, inserts)
    steady(db, grow)
    assert_equal(grow.rows, 206)
    assert_equal(len(steady_rows_after(db, root, 0, Int.max)), 206)
    assert_equal(steady_max_rowid(db, root).value(), Int64(206))
    assert_equal(len(steady_tables(db).items), 1)

    var hot_after = Probe[SqlWriter](MODE_HOT_AFTER, root, path)
    assert_equal(steady_failure(db, hot_after), SqliteError.busy())
    assert_equal(hot_after.reads, 1)
    assert_equal(String(SqliteError.busy()), "the database was being written")
    assert_equal(count.failure, "")
    assert_equal(once.failure, "")
    assert_equal(always.failure, "")
    assert_equal(broken.failure, "")
    assert_equal(hot_after.failure, "")
    _ = dir^


# Proves a file that is cut short while it is read is an error of the header's read, not a read that counts, and a database that
# is removed while it is read the same. Catches a header that fails to read taken for an unchanged counter.
def test_a_database_cut_short_or_removed_during_a_read_is_an_error() raises:
    var dir = Scratch.new("sqlite_cut")
    var path = written[SqlWriter](dir, "cut.db", "CREATE TABLE t (a); INSERT INTO t VALUES (1)")
    var db = opened(path)
    var root = table_root(db, "t")
    var shrink = Probe[SqlWriter](MODE_SHRINK, root, path)
    var failed = steady_failure(db, shrink)
    assert_equal(failed.kind, SqliteError.IO)
    assert_equal(String(failed), "cannot be read: failed to fill whole buffer")
    assert_equal(shrink.failure, "")
    unlink(path)
    var gone = Probe[SqlWriter](MODE_COUNT, root, path)
    assert_equal(steady_failure(db, gone).kind, SqliteError.IO)
    _ = dir^


# Proves a journal that cannot be looked at (a directory, a link that loops) is an error of its own, not a write and not a read; and
# that a file is there, is not, or cannot be looked for. Catches a journal that cannot be read taken for no write.
def test_a_journal_or_file_that_cannot_be_looked_at_is_an_error() raises:
    var dir = Scratch.new("sqlite_journal")
    var path = written[SqlWriter](dir, "j.db", "CREATE TABLE t (a)")
    var db = opened(path)
    var rows = Probe[SqlWriter](MODE_COUNT, 2, path)
    mkdir(journal_of(path))
    assert_equal(steady_failure(db, rows).kind, SqliteError.IO)
    remove_tree(journal_of(path))
    symlink(journal_of(path), journal_of(path))
    assert_equal(steady_failure(db, rows).kind, SqliteError.IO)
    assert_equal(rows.reads, 0)

    assert_true(exists(path))
    assert_false(exists(dir.join("none.db")))
    var below = path + "/child"
    var failed = SqliteError.not_sqlite()
    try:
        _ = exists(below)
    except e:
        failed = e^
    assert_equal(failed.kind, SqliteError.IO)
    _ = dir^


# Proves a file past the bound the reader holds whole is refused by name. Catches a database of any size read into memory.
def test_a_file_past_its_bound_is_refused() raises:
    var dir = Scratch.new("sqlite_bound")
    var path = dir.join("big.db")
    var fd = RawWriteFd.open_create_exclusive(path)
    fd.ftruncate_size(MAX_FILE + 1)
    fd.close()
    var refusal = refused(path)
    assert_equal(refusal.kind, SqliteError.IO)
    assert_equal(String(refusal), "cannot be read: its size is past the bound of " + String(MAX_FILE) + " bytes")
    _ = dir^


# Proves a database being written is read with no lock, so its writer is never held back. A write transaction is open on the
# database (`BEGIN IMMEDIATE`, a row inserted, nothing committed), and while it is open the reader reads the file: it returns at
# once with the rows committed before the write (SQLite's rollback journal is there, its header still zeroed because nothing needed
# syncing, so no write that reached the file is in progress), takes no lock, and leaves the transaction as it was. The writer then
# commits, which a reader that held a shared lock would have stopped, and a new read sees the new rows. Catches a reader that takes
# a lock (the writer's commit would fail or wait), a read that sees an uncommitted row, or a read of a transaction in progress
# refused.
def test_a_database_being_written_is_read_without_a_lock() raises:
    var dir = Scratch.new("sqlite_lockfree")
    var path = dir.join("live.db")
    var writer = SqlWriter(path)
    run_script(writer, 
        "PRAGMA page_size = 512; CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT); "
        + "INSERT INTO t (a) VALUES ('one'); INSERT INTO t (a) VALUES ('two')"
    )
    var db = opened(path)
    var root = table_root(db, "t")

    writer.begin()
    writer.exec("INSERT INTO t (a) VALUES ('three')")
    var journal = journal_of(path)
    assert_true(exists(journal), "the write transaction has its rollback journal")
    var header = read_file(journal)
    for i in range(8):
        assert_equal(header[i], UInt8(0), "the journal's magic is not written until the journal is synced")
    var seen = steady_rows_after(db, root, 0, Int.max)
    assert_equal(len(seen), 2)
    assert_equal(seen[0].get(1), _text("one"))
    assert_equal(seen[1].get(1), _text("two"))
    assert_equal(steady_max_rowid(db, root).value(), Int64(2))

    writer.commit()
    assert_false(exists(journal), "the commit ended the journal: it was not held back")
    var after = steady_rows_after(db, root, 0, Int.max)
    assert_equal(len(after), 3)
    assert_equal(after[2].get(1), _text("three"))

    writer.begin()
    writer.exec("INSERT INTO t (a) VALUES ('four')")
    writer.exec("DELETE FROM t WHERE a = 'one'")
    writer.commit()
    var last = steady_rows_after(db, root, 0, Int.max)
    assert_equal(len(last), 3)
    assert_equal(last[0].get(1), _text("two"))
    assert_equal(last[2].get(1), _text("four"))
    _ = dir^


# Proves a write that has gone far enough to put a page of the file in doubt is refused, and still never held back. The write
# transaction is large for a cache of ten pages, so SQLite spills pages of it to the file and syncs its journal (the journal's
# header then holds its magic: a hot journal): the read is refused `Busy` after its attempts, with no row of the half-written
# file read; the writer commits all the same, its journal goes, and a new read sees every row. Catches a read of a file in the
# middle of a write counted, or a reader that stops the commit.
def test_a_write_that_spilled_its_journal_reads_busy() raises:
    var dir = Scratch.new("sqlite_spill")
    var path = dir.join("spill.db")
    var writer = SqlWriter(path)
    run_script(writer, 
        "PRAGMA page_size = 512; CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT); INSERT INTO t (a) VALUES ('first')"
    )
    var db = opened(path)
    var root = table_root(db, "t")
    writer.exec("PRAGMA cache_size = 10")
    writer.begin()
    writer.exec(
        "INSERT INTO t (a) WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000) "
        + "SELECT substr('"
        + repeated("z", 90)
        + "', 1, 40 + i % 50) FROM n"
    )
    var probe = Probe[SqlWriter](MODE_COUNT, root, path)
    assert_equal(steady_failure(db, probe), SqliteError.busy())
    assert_equal(probe.reads, 0)
    writer.commit()
    assert_false(exists(journal_of(path)))
    steady(db, probe)
    assert_equal(probe.reads, 1)
    assert_equal(len(steady_rows_after(db, root, 0, Int.max)), 3001)
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
