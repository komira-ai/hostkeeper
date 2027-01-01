# =============================================================================
# test_baseline_rows.mojo -- the capacity baselines as rows of `host_baselines` on Postgres (pg_baselines.mojo): the contract every
# store of the baselines keeps, a row another coordinator wrote, a row that is not a baseline, a lost store, and the release before
# beside it.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/baseline_rows.rs: `the_table_keeps_the_contract`,
# `a_row_another_coordinator_wrote_is_replaced_by_a_put`, `a_row_that_is_not_a_baseline_is_refused_naming_its_host`,
# `a_lost_store_writes_and_reads_nothing`, `the_debug_form_shows_no_connection_detail` and
# `the_release_before_runs_on_a_database_with_0034_and_this_one_on_its`, run on a database the way test_hardware_rows.mojo runs: a
# server of their own (hostkeeper_testdb), a template with every migration applied, a copy of it for each test. Nothing reads a clock.
#
# New: `a_statement_the_database_refuses_is_its_error`, `a_read_that_cannot_reach_the_database_is_the_stores_error`.
#
# Not ported as it is: `the_file_and_the_table_give_the_same_answers` compares the table with the file store, which is not ported
# (Decision D5); `the_table_and_the_memory_give_the_same_answers` makes the same comparison with the in-memory store.
#
# Differences: the Mojo store makes its reading session again when a read needs it, so a read after the store is stopped answers
# where the Rust's refuses with "the reading session stopped": `a_lost_store_writes_nothing_and_reads_again` asserts the write's
# refusal and the reads' answers.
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

from hostkeeper_coordinator_alerts.baseline import HostBaseline
from hostkeeper_coordinator_alerts.baseline_store import BaselineFailure, MemoryBaselines
from hostkeeper_coordinator_alerts.pg_baselines import PgBaselines
from hostkeeper_coordinator_alerts.testing_baseline import Subject, baseline, conformance

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime WRITE_LOST = "the writing session stopped"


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


def _options() raises -> Options:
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


def _prefix(count: Int) raises -> List[Shipped]:
    """The first `count` migrations: the set of a release that ships no more."""
    var all = shipped()
    var out = List[Shipped]()
    for i in range(count):
        out.append(all[i].copy())
    return out^


def _open(server: TestServer, db: String) raises -> Postgres[SettableClock]:
    """The store opened on `db`, as a start opens it."""
    return open_store(_dsn(server, db), _options(), "baseline-rows", AT, SettableClock(SPENT_NOW)).store.copy()


def _rows(server: TestServer, db: String) raises -> List[String]:
    """The number of rows of the table."""
    return server.column(db, "SELECT count(*)::text FROM host_baselines")


def _put_why(table: PgBaselines[SettableClock], host: String, value: HostBaseline) raises -> String:
    """Why a put fails; empty when it does not."""
    try:
        table.put(host, value)
    except why:
        return String(why)
    return String()


def _get_why(table: PgBaselines[SettableClock], host: String) raises -> String:
    """Why a get fails; empty when it does not."""
    try:
        _ = table.get(host)
    except why:
        return String(why)
    return String()


def _all_why(table: PgBaselines[SettableClock]) raises -> String:
    """Why an all fails; empty when it does not."""
    try:
        _ = table.all()
    except why:
        return String(why)
    return String()


struct _Live(Movable):
    var store: Optional[Postgres[SettableClock]]

    def __init__(out self):
        self.store = Optional[Postgres[SettableClock]]()


struct OnPostgres(Subject):
    """The database: started again by stopping the live store and opening another, which takes the lock."""

    comptime Store = PgBaselines[SettableClock]

    var dsn: Dsn
    var _live: ArcPointer[_Live]

    def __init__(out self, var dsn: Dsn):
        self.dsn = dsn^
        self._live = ArcPointer[_Live](_Live())

    def _opened(mut self) raises BaselineFailure -> Postgres[SettableClock]:
        if self._live[].store:
            self._live[].store.value().stop()
            self._live[].store = Optional[Postgres[SettableClock]]()
        try:
            var started = open_store(self.dsn, _options(), "baseline-rows", AT, SettableClock(SPENT_NOW))
            self._live[].store = Optional[Postgres[SettableClock]](started.store.copy())
        except e:
            raise BaselineFailure(String(e))
        return self._live[].store.value().copy()

    def live(mut self) raises BaselineFailure -> PgBaselines[SettableClock]:
        if self._live[].store:
            return PgBaselines[SettableClock].over(self._live[].store.value())
        return PgBaselines[SettableClock].over(self._opened())

    def restarted(mut self) raises BaselineFailure -> PgBaselines[SettableClock]:
        return PgBaselines[SettableClock].over(self._opened())

    def stop(self):
        """Stops the live store, if there is one."""
        if self._live[].store:
            self._live[].store.value().stop()


# Proves: the table keeps the contract every store of the baselines keeps, a store started again on the database included: a baseline
# read back field for field, keys compared byte by byte, `all` in that order, a put replacing the row of its host alone.
# Catches: a database that orders the keys by a language's collation, a document that loses a field, and a put that fails on a row held.
def test_the_table_keeps_the_contract(server: TestServer) raises:
    _clone(server, "bl_contract")
    var subject = OnPostgres(_dsn(server, "bl_contract"))
    conformance(subject)
    subject.stop()


# Proves: the table and the in-memory store, given the same puts, answer the same `get` for each host (held or not) and the same `all`.
# Catches: the two stores of the baselines parting, so that a coordinator moved from one to the other judges a host against another
# baseline.
def test_the_table_and_the_memory_give_the_same_answers(server: TestServer) raises:
    _clone(server, "bl_alike")
    var store = _open(server, "bl_alike")
    var table = PgBaselines[SettableClock].over(store)
    var memory = MemoryBaselines()
    table.put("host-a", baseline(1))
    memory.put("host-a", baseline(1))
    table.put("host-b", HostBaseline())
    memory.put("host-b", HostBaseline())
    table.put("host-a", baseline(2))
    memory.put("host-a", baseline(2))
    var hosts: List[String] = ["host-a", "host-b", "host-c"]
    for i in range(len(hosts)):
        var from_table = table.get(hosts[i])
        var from_memory = memory.get(hosts[i])
        assert_equal(Bool(from_table), Bool(from_memory))
        if from_table:
            assert_true(from_table.value() == from_memory.value(), hosts[i])
    var all_table = table.all()
    var all_memory = memory.all()
    assert_equal(len(all_table), 2)
    assert_equal(len(all_table), len(all_memory))
    for i in range(len(all_table)):
        assert_equal(all_table.key_at(i), all_memory.key_at(i))
        assert_true(all_table.value_at(i) == all_memory.value_at(i))
    store.stop()


# Proves: a row another coordinator wrote is read, and a put of this one replaces it whole: the table holds one row per host, holding
# the last document written.
# Catches: an insert that fails on the host's row another coordinator made, which would stop a second coordinator's judging, and one
# that keeps the first document.
def test_a_row_another_coordinator_wrote_is_replaced_by_a_put(server: TestServer) raises:
    _clone(server, "bl_other")
    var store = _open(server, "bl_other")
    var baselines = PgBaselines[SettableClock].over(store)
    PgBaselines[SettableClock].over(store).put("host-a", baseline(1))
    assert_true(baselines.get("host-a").value() == baseline(1))
    baselines.put("host-a", baseline(2))
    assert_true(baselines.get("host-a").value() == baseline(2))
    assert_equal(server.column("bl_other", "SELECT host_id FROM host_baselines"), ["host-a"])
    store.stop()


# Proves: a row whose document is not a baseline, written by hand, fails `get` and `all` with a message naming the host, and `get` of
# another host is not affected; a document with only some of the fields is read with the rest at their defaults.
# Catches: a damaged row read as no baseline, which the next judging would write over, and a document with a missing field that is
# refused, which a later release's rows would meet.
def test_a_row_that_is_not_a_baseline_is_refused_naming_its_host(server: TestServer) raises:
    _clone(server, "bl_bad")
    var store = _open(server, "bl_bad")
    var baselines = PgBaselines[SettableClock].over(store)
    server.execute("bl_bad", "INSERT INTO host_baselines (host_id, doc) VALUES ('host-x', 'not json')")
    var start = "the baseline of host-x in the database is not a baseline: "
    assert_true(_get_why(baselines, "host-x").startswith(start), _get_why(baselines, "host-x"))
    assert_true(_all_why(baselines).startswith(start), _all_why(baselines))
    assert_true(not baselines.get("host-y"))

    server.execute("bl_bad", 'UPDATE host_baselines SET doc = \'{"boot_id": "b1", "later": 1}\'')
    var want = HostBaseline()
    want.boot_id = "b1"
    assert_true(baselines.get("host-x").value() == want)
    store.stop()


# Proves: over a store that is stopped, a put returns the store's error and the row written before stands; a get and an all are
# made on a session the store makes again and answer what the table holds.
# Catches: a put answered as written that the table does not hold (the host would be judged against the old baseline for ever).
def test_a_lost_store_writes_nothing_and_reads_again(server: TestServer) raises:
    _clone(server, "bl_lost")
    var store = _open(server, "bl_lost")
    var baselines = PgBaselines[SettableClock].over(store)
    baselines.put("host-a", baseline(1))
    store.stop()
    assert_equal(_put_why(baselines, "host-a", baseline(2)), WRITE_LOST)
    assert_true(baselines.get("host-a").value() == baseline(1))
    assert_equal(len(baselines.all()), 1)
    assert_equal(_rows(server, "bl_lost"), ["1"])


# Proves: the baselines' debug form shows no connection detail.
# Catches: a debug print of the store that leaks the database's connection string.
def test_the_debug_form_shows_no_connection_detail(server: TestServer) raises:
    _clone(server, "bl_debug")
    var store = _open(server, "bl_debug")
    assert_equal(String(PgBaselines[SettableClock].over(store)), "PgBaselines { .. }")
    store.stop()


# Proves (B8, both ways, for `0034`): the release before (migrations `0001` to `0033`) runs on a database this release migrated and
# holds baselines, running nothing and leaving them; this release, started on a database the release before migrated, runs `0034` and
# every later migration, and makes the table empty.
# Catches: a `0034` that is not `may-run`, which would turn a rollback into a restore, and a table the start does not make.
def test_the_release_before_runs_on_a_database_with_0034_and_this_one_on_its(server: TestServer) raises:
    _clone(server, "bl_before")
    var store = _open(server, "bl_before")
    PgBaselines[SettableClock].over(store).put("host-a", baseline(1))
    store.stop()
    var runner = MigrateSession(Dial.of(_dsn(server, "bl_before"), TIMEOUTS).connect(StatementCount(), False))
    var ran = apply(runner, checked(_prefix(33)))
    assert_equal(len(ran), 0)
    var session = runner^.into_session()
    session.close()
    assert_equal(_rows(server, "bl_before"), ["1"])

    _bare(server, "bl_older")
    var older = MigrateSession(Dial.of(_dsn(server, "bl_older"), TIMEOUTS).connect(StatementCount(), False))
    _ = apply(older, checked(_prefix(33)))
    var held = older^.into_session()
    held.close()
    assert_equal(
        server.column("bl_older", "SELECT count(*)::text FROM pg_class WHERE relkind = 'r' AND relname = 'host_baselines'"),
        ["0"],
    )
    var now = _open(server, "bl_older")
    assert_equal(len(PgBaselines[SettableClock].over(now).all()), 0)
    now.stop()
    var expected = List[String]()
    for version in range(34, len(shipped()) + 1):
        expected.append(String(version))
    assert_equal(
        server.column("bl_older", "SELECT version::text FROM schema_version WHERE version > 33 ORDER BY version"), expected
    )


# Proves: a put and a get and an all the database refuses (the table gone) are the database's error, not an empty answer and not a
# written put.
# Catches: a refused write answered as written, and a refused read answered as no baseline, which the next judging would write over.
def test_a_statement_the_database_refuses_is_its_error(server: TestServer) raises:
    _clone(server, "bl_refused")
    var store = _open(server, "bl_refused")
    var baselines = PgBaselines[SettableClock].over(store)
    baselines.put("host-a", baseline(1))
    server.execute("bl_refused", "ALTER TABLE host_baselines RENAME TO host_baselines_gone")
    assert_true(_put_why(baselines, "host-a", baseline(2)).byte_length() > 0)
    assert_true(_get_why(baselines, "host-a").byte_length() > 0)
    assert_true(_all_why(baselines).byte_length() > 0)
    store.stop()


# Proves: a read of a database that cannot be reached is the store's error, naming why, and not an empty answer.
# Catches: a failed read answered as no baseline, which the next judging would write over.
def test_a_read_that_cannot_reach_the_database_is_the_stores_error(mut server: TestServer) raises:
    _clone(server, "bl_gone")
    var store = _open(server, "bl_gone")
    var baselines = PgBaselines[SettableClock].over(store)
    baselines.put("host-a", baseline(1))
    store.stop()
    server.stop()
    assert_true(_get_why(baselines, "host-a").byte_length() > 0)
    assert_true(_all_why(baselines).byte_length() > 0)


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_the_table_keeps_the_contract(server)
    test_the_table_and_the_memory_give_the_same_answers(server)
    test_a_row_another_coordinator_wrote_is_replaced_by_a_put(server)
    test_a_row_that_is_not_a_baseline_is_refused_naming_its_host(server)
    test_a_lost_store_writes_nothing_and_reads_again(server)
    test_the_debug_form_shows_no_connection_detail(server)
    test_the_release_before_runs_on_a_database_with_0034_and_this_one_on_its(server)
    test_a_statement_the_database_refuses_is_its_error(server)
    test_a_read_that_cannot_reach_the_database_is_the_stores_error(server)
    server.stop()
