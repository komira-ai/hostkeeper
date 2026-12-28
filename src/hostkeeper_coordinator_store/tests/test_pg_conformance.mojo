# =============================================================================
# test_pg_conformance.mojo -- every clause of the Backend's contract, on the Postgres store.
# =============================================================================
#
# Ports the Postgres line of `the_conformance_suite_passes_on_the_files_the_fake_and_postgres`
# (crates/hostkeeper-coordinator/src/store/conformance_tests.rs) with the subject of
# crates/hostkeeper-coordinator/src/store/postgres/tests/store.rs (`OnPostgres`): a database of its own for each clause (a copy
# of the migrated template), the live store opened on it, a restart that stops the old store and opens a new one on the same
# database, and `failing(on)`, which installs a trigger on `tx_ledger` that raises (every commit's first statement) and drops
# it again.
#
# Differences from the Rust test: the suite is run with `run_all` over a factory (`PostgresFactory`) and each clause is also
# run alone, so that a failure names the clause; the clock of CI's spent ids is a `SettableClock` at 150, the second the Rust
# tests judge them by, and the start's lease time is 1_900_000_000.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.conformance import (
    Subject,
    SubjectFactory,
    clause_names,
    run_all,
    run_clause,
)
from hostkeeper_coordinator_store.conformance_data import Found
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.postgres import Postgres, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000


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
    """The database `tpl` with every migration applied, which each clause's database copies."""
    server.create_database("tpl")
    var session = Dial.of(_dsn(server, "tpl"), TIMEOUTS).connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


struct _Live(Movable):
    var store: Optional[Postgres[SettableClock]]

    def __init__(out self):
        self.store = Optional[Postgres[SettableClock]]()


struct OnPostgres(Subject):
    """The conformance suite's subject on a database of its own: the live store, which a restart stops so that the store
    started again takes the lock."""

    comptime Store = Postgres[SettableClock]

    var server: ArcPointer[TestServer]
    var db: String
    var _live: ArcPointer[_Live]

    def __init__(out self, var server: ArcPointer[TestServer], var db: String):
        self.server = server^
        self.db = db^
        self._live = ArcPointer[_Live](_Live())

    def _opened(self) raises Found -> Postgres[SettableClock]:
        if self._live[].store:
            self._live[].store.value().stop()
        var dsn: Dsn
        try:
            dsn = _dsn(self.server[], self.db)
        except e:
            raise Found(String(e))
        try:
            var started = open_store(dsn, _options(), "conformance", AT, SettableClock(SPENT_NOW))
            self._live[].store = Optional[Postgres[SettableClock]](started.store.copy())
            return started.store.copy()
        except e:
            raise Found(String(e))

    def live(self) raises Found -> Self.Store:
        if self._live[].store:
            return self._live[].store.value().copy()
        return self._opened()

    def restarted(self) raises Found -> Self.Store:
        return self._opened()

    def failing(self, on: Bool) raises Found:
        var sql = String("SET search_path TO hostkeeper; DROP TRIGGER test_refuse ON tx_ledger; DROP FUNCTION test_refuse()")
        if on:
            sql = String(
                "SET search_path TO hostkeeper; CREATE FUNCTION test_refuse() RETURNS trigger LANGUAGE plpgsql AS $$ "
                "BEGIN RAISE EXCEPTION 'the test refuses this commit'; END $$; "
                "CREATE TRIGGER test_refuse BEFORE INSERT ON tx_ledger FOR EACH ROW EXECUTE FUNCTION test_refuse()"
            )
        try:
            self.server[].execute(self.db, sql)
        except e:
            raise Found(String(e))


struct _Count(Movable):
    var made: Int

    def __init__(out self):
        self.made = 0


struct PostgresFactory(SubjectFactory):
    """Makes a database of its own, a copy of the template, for each clause."""

    comptime Made = OnPostgres

    var server: ArcPointer[TestServer]
    var _count: ArcPointer[_Count]
    var _tag: String

    def __init__(out self, var server: ArcPointer[TestServer], tag: String):
        self.server = server^
        self._tag = tag
        self._count = ArcPointer[_Count](_Count())

    def make(self, clause: String) raises Found -> OnPostgres:
        self._count[].made += 1
        var db = String("conf_") + self._tag + String(self._count[].made) + "_" + clause
        try:
            self.server[].execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
        except e:
            raise Found(String(e))
        return OnPostgres(self.server.copy(), db^)


def _said(found: Optional[Found]) -> String:
    if found:
        return found.value().text.copy()
    return String("holds")


# Proves: every clause of the Backend's contract holds on the Postgres store, each on a database of its own: a commit of
# several parts is all or nothing, a load gives back what was committed in its order, a failed commit keeps what it named, the
# numbering of the audit continues after a restart, every filter pages as the lines filtered by hand, and a spent id is
# refused until it is past.
# Catches: a store that writes half of a commit it then refuses, loses a part or an order in a load, numbers the audit again
# after a restart, or forgets a spent id.
def test_the_suite_passes_on_the_postgres_store(server: ArcPointer[TestServer]) raises:
    var failed = run_all(PostgresFactory(server.copy(), "s"))
    var text = String()
    for one in failed:
        text += String(one) + "\n"
    assert_equal(text, "")


# Proves: each clause is named, and run alone on a database of its own it holds, so a failure of the whole names its clause.
# Catches: a suite whose clauses depend on one another's databases.
def test_each_clause_holds_alone_on_the_postgres_store(server: ArcPointer[TestServer]) raises:
    var names = clause_names()
    assert_equal(len(names), 6)
    var factory = PostgresFactory(server.copy(), "a")
    for name in names:
        assert_equal(_said(run_clause(factory, name)), "holds")
    assert_equal(_said(run_clause(factory, "no_such_clause")), "there is no clause no_such_clause")


def main() raises:
    var server = ArcPointer[TestServer](TestServer.start())
    _template(server[])
    test_the_suite_passes_on_the_postgres_store(server)
    test_each_clause_holds_alone_on_the_postgres_store(server)
    server[].stop()
