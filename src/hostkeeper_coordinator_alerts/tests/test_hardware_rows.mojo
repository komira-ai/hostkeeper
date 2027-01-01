# =============================================================================
# test_hardware_rows.mojo -- the hardware event log as rows of `hardware_events` on Postgres (pg_hardware_log.mojo): the contract every
# store of the log keeps, a row another coordinator wrote left as it is, the table append-only, a lost store, a time past the table, and
# the release before beside it.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/hardware_rows.rs: `the_table_keeps_the_contract`,
# `a_row_another_coordinator_wrote_is_left_as_it_is`, `the_table_is_append_only`, `a_lost_store_writes_and_reads_nothing`,
# `the_release_before_runs_on_a_database_with_0033_and_this_one_on_its` and `a_time_past_the_table_is_refused_whole`, run on a database
# the way the store's own test_pg_*.mojo tests run: a server of their own (hostkeeper_testdb), a template with every migration applied,
# a copy of it for each test, and the store opened on the copy. Nothing here reads a clock (the store's clock is a settable one).
#
# Not ported as it is: `the_file_and_the_table_give_the_same_pages` compares the table with the file store, which is not ported
# (Decision D5); `the_table_and_the_memory_give_the_same_pages` makes the same comparison with the in-memory log, the reference the
# contract holds every store to.
#
# Differences: the Mojo store makes its reading session again when a read needs it (store_core.read_on), so a read after the store is
# stopped answers where the Rust's refuses with "the reading session stopped": `a_stopped_store_refuses_a_write_and_reads_again` asserts
# the write's refusal and the read's answer, and `a_read_that_cannot_reach_the_database_is_the_stores_error` the read of a database that
# cannot be dialed.
#
# New: `a_record_keeps_every_field_through_the_table` (the operator's name, the about and the non-ASCII texts; the contract's records
# set neither `by` nor `about`), `a_read_the_database_refuses_is_its_error`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, Shipped, apply, checked, shipped
from hostkeeper_coordinator_store.postgres import Postgres, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount

from hostkeeper_coordinator_alerts.hardware_log import LogFailure, MemoryLog
from hostkeeper_coordinator_alerts.hardware_record import Place, Query, Record
from hostkeeper_coordinator_alerts.pg_hardware_log import PgHardwareLog
from hostkeeper_coordinator_alerts.testing_hardware import Subject, conformance, contract_records, every, record

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime WRITE_LOST = "the writing session stopped"
comptime U64_MAX: UInt64 = 18446744073709551615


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
    """The options the tests open a store with: the flags' default pool, migration retry and wait for the gate."""
    return Options(
        4, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", 30_000, Timing.of(30, 30)
    )


def _template(server: TestServer) raises:
    """The database `tpl` with every migration applied, which each test copies."""
    server.create_database("tpl")
    var runner = MigrateSession(Dial.of(_dsn(server, "tpl"), TIMEOUTS).connect(StatementCount(), False))
    _ = apply(runner, checked(shipped()))


def _clone(server: TestServer, db: String) raises:
    """The database `db`, a copy of the migrated template, with the store's schema first on its search path."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _bare(server: TestServer, db: String) raises:
    """The database `db` with nothing in it, as the release before's runner finds a new one."""
    server.create_database(db)
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _prefix(count: Int) -> List[Shipped]:
    """The first `count` migrations: the set of a release that ships no more."""
    var all = shipped()
    var out = List[Shipped]()
    for i in range(count):
        out.append(all[i].copy())
    return out^


def _open(server: TestServer, db: String) raises -> Postgres[SettableClock]:
    """The store opened on `db`, as a start opens it."""
    return open_store(_dsn(server, db), _options(), "hardware-rows", AT, SettableClock(SPENT_NOW)).store.copy()


def _rows(server: TestServer, db: String) raises -> List[String]:
    """The number of rows of the table."""
    return server.column(db, "SELECT count(*)::text FROM hardware_events")


def _refuses(server: TestServer, db: String, sql: String) -> Bool:
    """Whether the server refuses `sql`."""
    try:
        server.execute(db, sql)
    except:
        return True
    return False


def _failed_write(log: PgHardwareLog[SettableClock], records: List[Record]) -> String:
    """Why a write of `records` failed; empty when it did not."""
    try:
        log.write(records)
    except why:
        return String(why)
    return String()


def _failed_page(log: PgHardwareLog[SettableClock], query: Query) -> String:
    """Why a read of `query` failed; empty when it did not."""
    try:
        _ = log.page(query)
    except why:
        return String(why)
    return String()


def _one(record: Record) -> List[Record]:
    var out = List[Record]()
    out.append(record.copy())
    return out^


struct _Live(Movable):
    var store: Optional[Postgres[SettableClock]]

    def __init__(out self):
        self.store = Optional[Postgres[SettableClock]]()


struct OnPostgres(Subject):
    """The database: started again by stopping the live store and opening another, which takes the lock."""

    comptime Log = PgHardwareLog[SettableClock]

    var dsn: Dsn
    var _live: ArcPointer[_Live]

    def __init__(out self, var dsn: Dsn):
        self.dsn = dsn^
        self._live = ArcPointer[_Live](_Live())

    def _opened(mut self) raises LogFailure -> Postgres[SettableClock]:
        if self._live[].store:
            self._live[].store.value().stop()
            self._live[].store = Optional[Postgres[SettableClock]]()
        try:
            var started = open_store(self.dsn, _options(), "hardware-rows", AT, SettableClock(SPENT_NOW))
            self._live[].store = Optional[Postgres[SettableClock]](started.store.copy())
        except e:
            raise LogFailure(String(e))
        return self._live[].store.value().copy()

    def live(mut self) raises LogFailure -> PgHardwareLog[SettableClock]:
        if self._live[].store:
            return PgHardwareLog[SettableClock].over(self._live[].store.value())
        return PgHardwareLog[SettableClock].over(self._opened())

    def restarted(mut self) raises LogFailure -> PgHardwareLog[SettableClock]:
        return PgHardwareLog[SettableClock].over(self._opened())

    def stop(self):
        """Stops the live store, if there is one."""
        if self._live[].store:
            self._live[].store.value().stop()


# Proves: the table keeps the contract every store of the log keeps, a store started again on the database included: the same order (keys
# compared byte by byte), filters and pages as the memory, and a record written once.
# Catches: a database that orders the keys by a language's collation, so that a page token skips or repeats records, a filter compared on
# another column, and a repeat that fails the write or replaces the row.
def test_the_table_keeps_the_contract(server: TestServer) raises:
    _clone(server, "hw_contract")
    var subject = OnPostgres(_dsn(server, "hw_contract"))
    conformance(subject)
    subject.stop()


# Proves: the table and the log in memory, given the same writes, answer the same pages, record for record, for every filter and for a walk
# of pages of 2 after each page's last record.
# Catches: the two stores of the log parting, so that a coordinator moved from one to the other lists the log otherwise.
def test_the_table_and_the_memory_give_the_same_pages(server: TestServer) raises:
    _clone(server, "hw_alike")
    var store = _open(server, "hw_alike")
    var table = PgHardwareLog[SettableClock].over(store)
    var memory = MemoryLog()
    var records = contract_records()
    var head = List[Record]()
    for i in range(5):
        head.append(records[i].copy())
    table.write(head)
    memory.write(head)
    table.write(records)
    memory.write(records)
    var after = Optional[Place]()
    while True:
        var query = Query.of_limit(2)
        query.after = after.copy()
        var page = table.page(query)
        var reference = memory.page(query)
        assert_equal(len(page), len(reference))
        for i in range(len(page)):
            assert_equal(page[i], reference[i])
        if len(page) == 0:
            break
        after = Optional[Place](page[len(page) - 1].place())
    var hosts: List[String] = ["host-a", "host-b", "host-c"]
    for i in range(len(hosts)):
        var query = Query.of_limit(100)
        query.host_id = Optional[String](hosts[i].copy())
        var page = table.page(query)
        var reference = memory.page(query)
        assert_equal(len(page), len(reference))
        for j in range(len(page)):
            assert_equal(page[j], reference[j])
    assert_equal(len(every(table)), len(every(memory)))
    store.stop()


# Proves: a record whose row another coordinator wrote first (the same host and `event_id`) is left as that one wrote it, and the write that
# repeats it, with a new record beside it, writes the new one and succeeds.
# Catches: a write that fails on a key another coordinator holds, which would make the daemon send its records for ever, and one that
# overwrites the first coordinator's row.
def test_a_row_another_coordinator_wrote_is_left_as_it_is(server: TestServer) raises:
    _clone(server, "hw_other")
    var store = _open(server, "hw_other")
    var log = PgHardwareLog[SettableClock].over(store)
    var first = record("host-a", "sel:01", 100, "memory", "critical")
    PgHardwareLog[SettableClock].over(store).write(_one(first))
    var repeat = first.copy()
    repeat.observed_unix += 30
    var beside = record("host-a", "sel:02", 101, "memory", "critical")
    var write = List[Record]()
    write.append(repeat^)
    write.append(beside.copy())
    log.write(write)
    var held = every(log)
    assert_equal(len(held), 2)
    assert_equal(held[0], beside)
    assert_equal(held[1], first)
    assert_equal(_rows(server, "hw_other"), ["2"])
    store.stop()


# Proves: the table refuses to change or remove a row (`UPDATE`, `DELETE`, `TRUNCATE`), and an `event_id` that is empty or over 64 bytes.
# Catches: a `0033` without its append-only trigger or its bound on the key, so that the log a person reads as the host's history could be
# rewritten.
def test_the_table_is_append_only(server: TestServer) raises:
    _clone(server, "hw_append")
    var store = _open(server, "hw_append")
    var log = PgHardwareLog[SettableClock].over(store)
    log.write(_one(record("host-a", "sel:01", 100, "memory", "critical")))
    assert_true(_refuses(server, "hw_append", "UPDATE hardware_events SET message = 'other'"))
    assert_true(_refuses(server, "hw_append", "DELETE FROM hardware_events"))
    assert_true(_refuses(server, "hw_append", "TRUNCATE hardware_events"))
    var head = (
        "INSERT INTO hardware_events (host_id, event_id, time_unix, observed_unix, component, severity, state, source, code,"
        " message) VALUES ('host-b', '"
    )
    var tail = "', 1, 1, 'disk', 'info', 'event', 'smart', 'c', 'm')"
    assert_true(_refuses(server, "hw_append", head + "" + tail))
    assert_true(_refuses(server, "hw_append", head + String("e") * 65 + tail))
    server.execute("hw_append", head + String("e") * 64 + tail)
    assert_equal(len(every(log)), 2)
    store.stop()


# Proves: over a store that is stopped, a write returns the store's error and the rows written before stand; a read is made on a session
# the store makes again and answers what the table holds.
# Catches: a write answered as written that the table does not hold (the daemon would drop the records).
def test_a_stopped_store_refuses_a_write_and_reads_again(server: TestServer) raises:
    _clone(server, "hw_stopped")
    var store = _open(server, "hw_stopped")
    var log = PgHardwareLog[SettableClock].over(store)
    log.write(_one(record("host-a", "sel:01", 100, "memory", "critical")))
    store.stop()
    assert_equal(_failed_write(log, _one(record("host-a", "sel:02", 101, "memory", "critical"))), WRITE_LOST)
    assert_equal(len(every(log)), 1)
    assert_equal(_rows(server, "hw_stopped"), ["1"])


# Proves: a read the database refuses (the table gone) is the database's error, not an empty log.
# Catches: a read that answers an empty log for a database it could not read.
def test_a_read_the_database_refuses_is_its_error(server: TestServer) raises:
    _clone(server, "hw_refused")
    var store = _open(server, "hw_refused")
    var log = PgHardwareLog[SettableClock].over(store)
    log.write(_one(record("host-a", "sel:01", 100, "memory", "critical")))
    server.execute("hw_refused", "ALTER TABLE hardware_events RENAME TO hardware_events_gone")
    assert_true(_failed_page(log, Query.of_limit(10)).byte_length() > 0)
    store.stop()


# Proves (B8, both ways, for `0033`): the release before (migrations `0001` to `0032`) runs on a database this release migrated and holds
# records, running nothing and leaving them; this release, started on a database the release before migrated, runs `0033` and then every
# later migration, and makes the table empty.
# Catches: a `0033` that is not `may-run`, which would turn a rollback into a restore, and a table the start does not make.
def test_the_release_before_runs_on_a_database_with_0033_and_this_one_on_its(server: TestServer) raises:
    _clone(server, "hw_before")
    var store = _open(server, "hw_before")
    var log = PgHardwareLog[SettableClock].over(store)
    log.write(_one(record("host-a", "sel:01", 100, "memory", "critical")))
    store.stop()
    var runner = MigrateSession(Dial.of(_dsn(server, "hw_before"), TIMEOUTS).connect(StatementCount(), False))
    var ran = apply(runner, checked(_prefix(32)))
    assert_equal(len(ran), 0)
    var session = runner^.into_session()
    session.close()
    assert_equal(_rows(server, "hw_before"), ["1"])

    _bare(server, "hw_older")
    var older = MigrateSession(Dial.of(_dsn(server, "hw_older"), TIMEOUTS).connect(StatementCount(), False))
    _ = apply(older, checked(_prefix(32)))
    var held = older^.into_session()
    held.close()
    assert_equal(
        server.column("hw_older", "SELECT count(*)::text FROM pg_class WHERE relkind = 'r' AND relname = 'hardware_events'"),
        ["0"],
    )
    var now = _open(server, "hw_older")
    assert_equal(len(every(PgHardwareLog[SettableClock].over(now))), 0)
    now.stop()
    var expected = List[String]()
    for version in range(33, len(shipped()) + 1):
        expected.append(String(version))
    assert_equal(
        server.column("hw_older", "SELECT version::text FROM schema_version WHERE version > 32 ORDER BY version"), expected
    )


# Proves: a record whose time is past what the table's `bigint` holds is refused whole, naming the time, and so is a page asked from such
# a time; nothing is written; and the log's debug form shows no connection detail.
# Catches: a time wrapped into a negative number, which would put the record at the start of the log, and a write that lands the records
# before the one refused.
def test_a_time_past_the_table_is_refused_whole(server: TestServer) raises:
    _clone(server, "hw_past")
    var store = _open(server, "hw_past")
    var log = PgHardwareLog[SettableClock].over(store)
    var past = record("host-a", "sel:09", U64_MAX, "memory", "critical")
    var fine = record("host-a", "sel:08", 1, "memory", "critical")
    var why = String(U64_MAX) + " is above the largest time the database keeps"
    var both = List[Record]()
    both.append(fine^)
    both.append(past^)
    assert_equal(_failed_write(log, both), why)
    var since = Query()
    since.since_unix = U64_MAX
    since.limit = 10
    assert_equal(_failed_page(log, since), why)
    assert_equal(len(every(log)), 0)
    assert_equal(String(log), "PgHardwareLog { .. }")
    store.stop()


# Proves: a record with every field set, the operator's name, the record it is about and texts past ASCII, comes back from the table as it
# was written, and the row holds the operator in its `by_name` column.
# Catches: a column read in another order than it is written, and a text the table changes.
def test_a_record_keeps_every_field_through_the_table(server: TestServer) raises:
    _clone(server, "hw_whole")
    var store = _open(server, "hw_whole")
    var log = PgHardwareLog[SettableClock].over(store)
    var one = record("host-a", "note:1", 5_000_000_000, "host", "info")
    one.by = "alice"
    one.about = "sel:01"
    one.of_previous_boot = False
    one.message = "température à 40 °C"
    one.state = "deasserted"
    log.write(_one(one))
    var held = every(log)
    assert_equal(len(held), 1)
    assert_equal(held[0], one)
    assert_equal(server.column("hw_whole", "SELECT by_name FROM hardware_events"), ["alice"])
    store.stop()


# Proves: a read of a database that cannot be reached is the store's error, naming why, and not an empty log.
# Catches: a failed read answered as an empty log, which would show a host no history.
def test_a_read_that_cannot_reach_the_database_is_the_stores_error(mut server: TestServer) raises:
    _clone(server, "hw_gone")
    var store = _open(server, "hw_gone")
    var log = PgHardwareLog[SettableClock].over(store)
    log.write(_one(record("host-a", "sel:01", 100, "memory", "critical")))
    store.stop()
    server.stop()
    assert_true(_failed_page(log, Query.of_limit(10)).byte_length() > 0)


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_the_table_keeps_the_contract(server)
    test_the_table_and_the_memory_give_the_same_pages(server)
    test_a_row_another_coordinator_wrote_is_left_as_it_is(server)
    test_the_table_is_append_only(server)
    test_a_stopped_store_refuses_a_write_and_reads_again(server)
    test_a_read_the_database_refuses_is_its_error(server)
    test_the_release_before_runs_on_a_database_with_0033_and_this_one_on_its(server)
    test_a_time_past_the_table_is_refused_whole(server)
    test_a_record_keeps_every_field_through_the_table(server)
    test_a_read_that_cannot_reach_the_database_is_the_stores_error(server)
    server.stop()
