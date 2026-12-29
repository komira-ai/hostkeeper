# =============================================================================
# test_pg_records.mojo -- the enrollment store's records on Postgres, under the `Records` contract.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/records.rs (`the_records_conformance_suite_passes_on_postgres`)
# with the subject of the same file (`OnPostgres`): a database of its own for each clause (a copy of the migrated template), the
# one store opened on it at the first open, a `PgRecords` made again over that store at each further open (as a restart makes
# the records again, reading the tables anew), and `fail_next_commit`, which installs a trigger on `tx_ledger` that refuses
# one transaction, the next, and no other.
#
# Differences from the Rust test:
# - The suite is run by `run_all` over a factory (`PostgresFactory`), and each clause is also run alone, so that a failure of
#   the whole names its clause. The factory makes the subject of one clause with `fresh()`.
# - The subject is a trait value (`Subject`: `open`, `fail_next_commit`) where Rust has a `dyn Subject`; the records it opens
#   are the typed `PgRecords[SettableClock]`.
#
# Every Rust test of records.rs is ported.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_enrollment.conformance import (
    Failure,
    Subject,
    SubjectFactory,
    clause_names,
    run_all,
    run_clause,
)
from hostkeeper_enrollment.store_errors import StoreError as EnrollStoreError

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.pg_records import PgRecords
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
    """The records' suite's subject on a database of its own: each open makes the records again over the one store."""

    comptime R = PgRecords[SettableClock]

    var server: ArcPointer[TestServer]
    var db: String
    var _live: ArcPointer[_Live]

    def __init__(out self, var server: ArcPointer[TestServer], var db: String):
        self.server = server^
        self.db = db^
        self._live = ArcPointer[_Live](_Live())

    def open(self) raises EnrollStoreError -> PgRecords[SettableClock]:
        if not self._live[].store:
            try:
                var started = open_store(
                    _dsn(self.server[], self.db), _options(), "records", AT, SettableClock(SPENT_NOW)
                )
                self._live[].store = Optional[Postgres[SettableClock]](started.store.copy())
            except e:
                raise EnrollStoreError.io("test:" + self.db, String(e))
        return PgRecords[SettableClock].over(self._live[].store.value())

    def fail_next_commit(self) raises EnrollStoreError:
        # A sequence moves on whatever the transaction does, so the trigger refuses one transaction, the next, and no
        # other.
        try:
            self.server[].execute(
                self.db,
                "SET search_path TO hostkeeper; DROP TRIGGER IF EXISTS test_once ON tx_ledger; "
                "DROP SEQUENCE IF EXISTS test_once; CREATE SEQUENCE test_once; "
                "CREATE OR REPLACE FUNCTION test_once() RETURNS trigger LANGUAGE plpgsql AS $$ "
                "BEGIN IF nextval('test_once') = 1 THEN "
                "RAISE EXCEPTION 'the test refuses this commit'; END IF; RETURN NEW; END $$; "
                "CREATE TRIGGER test_once BEFORE INSERT ON tx_ledger FOR EACH ROW "
                "EXECUTE FUNCTION test_once()",
            )
        except e:
            raise EnrollStoreError.io("test:" + self.db, String(e))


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

    def fresh(self) raises EnrollStoreError -> OnPostgres:
        self._count[].made += 1
        var db = String("rec_") + self._tag + String(self._count[].made)
        try:
            self.server[].execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
        except e:
            raise EnrollStoreError.io("test:" + db, String(e))
        return OnPostgres(self.server.copy(), db^)


def _said(found: Optional[Failure]) -> String:
    if found:
        return String(found.value())
    return String("holds")


# Proves: the enrollment store's records on Postgres keep the whole `Records` contract: empty records, a round trip of every
# kind, overwrites, the order of the lists, the serial, the heartbeat's marks, a failed commit, an unkeyed record and the lock.
# Catches: a column that drops or garbles a field of a message, a commit that writes half, a list out of order, or a serial
# taken twice.
def test_the_records_conformance_suite_passes_on_postgres(server: ArcPointer[TestServer]) raises:
    var failure = run_all(PostgresFactory(server.copy(), "s"))
    assert_equal(_said(failure), "holds")


# Proves: every clause is named, and run alone on a database of its own it holds, so a failure of the whole names its clause.
# Catches: a suite whose clauses depend on one another's databases, and a clause list that lost a clause.
def test_each_clause_holds_alone_on_postgres(server: ArcPointer[TestServer]) raises:
    var names = clause_names()
    assert_equal(len(names), 11)
    var factory = PostgresFactory(server.copy(), "a")
    for name in names:
        assert_equal(_said(run_clause(name, factory)), "holds")


def main() raises:
    var server = ArcPointer[TestServer](TestServer.start())
    _template(server[])
    test_the_records_conformance_suite_passes_on_postgres(server)
    test_each_clause_holds_alone_on_postgres(server)
    server[].stop()
