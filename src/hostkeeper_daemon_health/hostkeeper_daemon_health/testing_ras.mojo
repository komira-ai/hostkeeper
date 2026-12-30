# =============================================================================
# testing_ras.mojo -- what the tests of `sqlite_read` and `rasdaemon` stand on: databases SQLite itself writes, a writer that
# stays open while the reader reads, and the reads that count how they were judged.
# =============================================================================
#
# The Rust tests write their databases with `rusqlite` (`Connection::open`, `execute_batch`). These write them with komira's
# `db_sqlite` (`SqliteDatabase`), one statement at a time (`run_script` splits a script at its semicolons outside quotes and
# `--` comments with `split_statements`), through a `Writer`: the package cannot import the driver, so each test file holds its own
# `SqlWriter` of it. A connection stays open where a test needs a writer to write between the reads (`Probe`). No production
# module imports this one.
#
# Deviations from the Rust: the closures `count`, `once`, `always`, `broken` and `hot_after` of the test
# `a_read_counts_only_when_no_write_crossed_it` are the modes of `Probe`, an `Attempt` that keeps what it read.
# =============================================================================

from std.testing import assert_equal

from hostkeeper_proto.host_health import HardwareEvent
from hostkeeper_steps._sys import read_text, write_private

from hostkeeper_daemon_health.sqlite_read import Attempt, Database, journal_magic, steady
from hostkeeper_daemon_health.sqlite_read_format import Row, SqliteError
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime SCHEMA = "fixtures/rasdaemon/schema.sql"
"""The rasdaemon tables, staged from the Rust crate's fixture."""


def split_statements(script: String) -> List[String]:
    """`script` split at the semicolons outside single quotes and `--` comments; a part with nothing but white space is left out."""
    var parts = List[String]()
    var bytes = script.as_bytes()
    var start = 0
    var quoted = False
    var comment = False
    for at in range(len(bytes)):
        var c = bytes[at]
        if comment:
            comment = c != UInt8(10)
        elif quoted:
            quoted = c != UInt8(ord("'"))
        elif c == UInt8(ord("'")):
            quoted = True
        elif c == UInt8(ord("-")) and at + 1 < len(bytes) and bytes[at + 1] == UInt8(ord("-")):
            comment = True
        elif c == UInt8(ord(";")):
            parts.append(String(script[byte=start:at]))
            start = at + 1
    parts.append(String(script[byte=start:]))
    var out = List[String]()
    for i in range(len(parts)):
        if parts[i].strip().byte_length() > 0:
            out.append(parts[i].copy())
    return out^


trait Writer(Deinitable, Movable):
    """A connection of SQLite to a database file, which writes it. The package cannot import the driver (`db_sqlite` is a
    dependency of the tests alone, BUCK `_TEST_DEPS`), so each test file that writes a database holds its own `SqlWriter` of it, and
    the helpers here are generic over it."""

    def __init__(out self, path: String) raises:
        ...

    def try_exec(mut self, sql: String) -> String:
        """Runs one statement; the driver's error text when it failed, empty when it ran."""
        ...


def run_script[W: Writer](mut writer: W, sql: String) raises:
    """Runs each statement of `sql`, in order; the first that fails is raised with the driver's text."""
    var statements = split_statements(sql)
    for i in range(len(statements)):
        var failure = writer.try_exec(statements[i])
        if failure.byte_length() > 0:
            raise Error(failure)


def written[W: Writer](dir: Scratch, name: String, sql: String) raises -> String:
    """A database of `sql`, written by SQLite at `dir/<name>`, closed again; its path."""
    var path = dir.join(name)
    var writer = W(path)
    run_script(writer, sql)
    return path^


def ras_database[W: Writer](dir: Scratch, sql: String) raises -> String:
    """The rasdaemon database at `dir`, its tables made (the fixture `SCHEMA`), then `sql` run; its path."""
    var path = dir.join("ras-mc_event.db")
    var writer = W(path)
    run_script(writer, read_text(SCHEMA))
    run_script(writer, sql)
    return path^


def more[W: Writer](path: String, sql: String) raises:
    """Runs `sql` on the database at `path`, over a connection of its own that closes after."""
    var writer = W(path)
    run_script(writer, sql)


def journal_of(path: String) -> String:
    """The path of the rollback journal beside the database at `path`."""
    return path + "-journal"


def hot_journal() -> List[UInt8]:
    """A rollback journal's header as SQLite writes it once it holds a transaction: its magic and a count of one page."""
    var out = journal_magic()
    out.append(0)
    out.append(0)
    out.append(0)
    out.append(1)
    return out^


def put_bytes(path: String, bytes: List[UInt8]) raises:
    """Writes `bytes` to the file at `path`, whole."""
    write_private(path, Span(bytes))


def table_root(db: Database, name: String) raises -> UInt32:
    """The root page of the table `name` of the schema."""
    var tables = db.tables()
    var found = tables.get(name)
    if not found:
        raise Error("no table " + name)
    return found.value().root


def repeated(text: String, count: Int) -> String:
    """`text` written `count` times."""
    var out = String()
    for _ in range(count):
        out += text
    return out^


def strings(*items: String) -> List[String]:
    """The strings given, as a list."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def assert_strings(got: List[String], expect: List[String]) raises:
    """Asserts the strings are the strings, one by one."""
    assert_equal(len(got), len(expect))
    for i in range(len(got)):
        assert_equal(got[i], expect[i])


def opened(path: String) raises -> Database:
    """The database at `path`, which opens."""
    return Database.open(path)


def refused(path: String) raises -> SqliteError:
    """The error the database at `path` is refused with."""
    try:
        _ = Database.open(path)
    except e:
        return e^
    raise Error(path + " opened")


def steady_failure[R: Attempt](mut db: Database, mut read: R) raises -> SqliteError:
    """The error a `steady` read of `db` is refused with."""
    try:
        steady(db, read)
    except e:
        return e^
    raise Error("the read was steady")


def assert_rows(got: List[Row], expect: List[Row]) raises:
    """Asserts the rows are the rows, one by one."""
    assert_equal(len(got), len(expect))
    for i in range(len(got)):
        assert_equal(got[i], expect[i])


def render(e: HardwareEvent) -> String:
    """A record as one line of every field, for a test to compare whole."""
    return (
        e.event_id
        + " | "
        + String(e.time_unix)
        + " | "
        + String(e.of_previous_boot)
        + " | "
        + String(e.component.value)
        + " | "
        + e.subject
        + " | "
        + String(e.severity.value)
        + " | "
        + String(e.state.value)
        + " | "
        + e.source
        + " | "
        + e.code
        + " | "
        + e.message
        + " | "
        + e.raw
        + " | "
        + e.about
    )


comptime MODE_COUNT: Int = 0
"""A `Probe` mode: reads the rows."""
comptime MODE_ONCE: Int = 1
"""A `Probe` mode: writes a row (autocommit) at its first attempt, then reads."""
comptime MODE_ALWAYS: Int = 2
"""A `Probe` mode: writes a row at every attempt, then reads."""
comptime MODE_BROKEN: Int = 3
"""A `Probe` mode: at its first attempt writes a row and reads a page that is not there; then reads."""
comptime MODE_HOT_AFTER: Int = 4
"""A `Probe` mode: leaves a hot journal at every attempt, then reads."""
comptime MODE_OWN: Int = 5
"""A `Probe` mode: reads a page that is not there."""
comptime MODE_SHRINK: Int = 6
"""A `Probe` mode: cuts the file short at its first attempt, then reads."""


struct Probe[W: Writer](Attempt, Movable):
    """A read of the rows of a table that counts its attempts, and, by its mode, writes the way rasdaemon would: the closures
    of `a_read_counts_only_when_no_write_crossed_it`."""


    var mode: Int
    """What it does besides reading."""
    var root: UInt32
    """The table's root page."""
    var path: String
    """The database."""
    var writer: Self.W
    """The writer's connection."""
    var reads: Int
    """The attempts made."""
    var rows: Int
    """The rows the last attempt read."""
    var failure: String
    """The error text of a write that failed; empty when none did."""
    var limit: Int
    """The most rows an attempt reads."""

    def __init__(out self, mode: Int, root: UInt32, path: String) raises:
        self.mode = mode
        self.root = root
        self.path = path.copy()
        self.writer = Self.W(path)
        self.reads = 0
        self.rows = 0
        self.failure = String()
        self.limit = 100

    def _write(mut self, sql: String):
        var failed = self.writer.try_exec(sql)
        if failed.byte_length() > 0:
            self.failure = failed^

    def _put(mut self, var path: String, bytes: List[UInt8]):
        try:
            put_bytes(path, bytes)
        except e:
            self.failure = String(e)

    def attempt(mut self, db: Database) raises SqliteError:
        self.reads += 1
        if self.mode == MODE_ONCE and self.reads == 1:
            self._write("INSERT INTO t VALUES (2)")
        elif self.mode == MODE_ALWAYS:
            self._write("INSERT INTO t VALUES (3)")
        elif self.mode == MODE_BROKEN and self.reads == 1:
            self._write("INSERT INTO t VALUES (4)")
            _ = db.rows_after(99, 0, 1)
        elif self.mode == MODE_HOT_AFTER:
            self._put(journal_of(self.path.copy()), hot_journal())
        elif self.mode == MODE_OWN:
            _ = db.rows_after(99, 0, 1)
        elif self.mode == MODE_SHRINK and self.reads == 1:
            self._put(self.path.copy(), List[UInt8](String("short").as_bytes()))
        self.rows = len(db.rows_after(self.root, 0, self.limit))
