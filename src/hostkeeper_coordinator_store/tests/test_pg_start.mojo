# =============================================================================
# test_pg_start.mojo -- the start of the Postgres store: what it refuses of a database it cannot read, its clock and its
# spent ids, and what a commit of unknown outcome that landed gives back to memory.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/start.rs:
# `a_database_with_rows_this_build_cannot_read_refuses_the_start`,
# `a_start_reads_its_clock_and_loads_the_spent_ids_still_standing`, `a_desired_state_that_landed_is_laid_over_memory`,
# `an_operations_state_that_landed_is_laid_over_memory_with_its_audit_lines`, `verdicts_that_landed_are_laid_over_memory`
# and `a_landing_without_its_change_gives_memory_nothing`; and from tests/connect.rs and the start's refusals (the pool, a
# server that is not up, a database that is not there).
#
# Differences from the Rust tests:
# - `every_column_type_goes_to_the_server_and_back` is `test_pg_rows.mojo`'s (the rows layer, with no store).
# - `the_stores_take_a_landed_change_and_leave_what_it_had_no_part_in` drives `DesiredStore`, `VerdictFile` and `OpsStore`,
#   which are not part of this package.
# - The renamed-table and retyped-column cases hold the Rust texts where komira's client says what tokio-postgres says
#   (`relation ... does not exist`); a column retyped to a type of the same bytes (text to bytea) is read as before, since
#   komira's cell readers do not check a column's type, so the retyped case is a bigint column made text, which they do.
# - The server a start is refused by when it is not up is this test's own, stopped.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Loaded, SpentId
from hostkeeper_coordinator_store.commit import Commit, Landing, Owned, Pair
from hostkeeper_coordinator_store.conformance_data import desired_at, lines, normal, rich_ops, rich_verdicts, ring
from hostkeeper_coordinator_store.database_error import DatabaseError
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.dsn import Dsn, DsnError, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.landing import desired_over, ops_over, verdicts_over
from hostkeeper_coordinator_store.migrate import Retry
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.postgres import Postgres, open_store, open_store_with
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld
from hostkeeper_wire.version import Version

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime ID = "00000000-0000-0000-0000-000000000001"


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
    return Options(
        4, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", 30_000, Timing.of(30, 30)
    )


def _database(server: TestServer, db: String) raises:
    server.execute("postgres", 'CREATE DATABASE "' + db + '"')


def _refused_after(server: TestServer, db: String, sql: String) raises -> String:
    """The start's error on a database made by one start, then changed by `sql`."""
    _database(server, db)
    var first_dsn = _dsn(server, db)
    var first = open_store(first_dsn, _options(), "first", AT, SettableClock(SPENT_NOW))
    first.store.stop()
    server.execute(db, "SET search_path TO hostkeeper; " + sql)
    var refused = False
    var text = String()
    var dsn = _dsn(server, db)
    try:
        _ = open_store(dsn, _options(), "second", AT, SettableClock(SPENT_NOW))
    except e:
        refused = True
        assert_true(e.kind == DatabaseError.LOAD)
        text = String(e)
    assert_true(refused)
    return text^


# Proves: a start on a database whose rows this build cannot read is refused with the text of the table and key it cannot
# read (a desired state with a version that does not parse, an operations row, a verdict), and a table that is not what the
# load expects is refused with the server's words; nothing is started on it.
# Catches: a start that guesses at a row it cannot read, or that loads part of the state.
def test_a_database_with_rows_this_build_cannot_read_refuses_the_start(server: TestServer) raises:
    var version_error = String("")
    try:
        _ = Version.parse("nope")
    except e:
        version_error = String(e)
    var desired = _refused_after(
        server,
        "start_desired",
        "INSERT INTO desired (service, version, max_updating, min_up) VALUES ('kbf', 'nope', '{}', '{}')",
    )
    assert_true(desired.startswith("database:desired: "))
    assert_equal(
        _refused_after(server, "start_services", "INSERT INTO services (service, last_good) VALUES ('kbf', 'nope')"),
        "database:services: the row kbf: " + version_error,
    )
    var verdict = _refused_after(
        server,
        "start_verdict",
        "INSERT INTO verdict_standing (service, node_id, report) VALUES ('kbf', 's1', '{\"x\": 1}')",
    )
    assert_true(verdict.startswith("database:verdicts: "))
    var tables = List[String]()
    tables.append("audit")
    tables.append("spent_tokens")
    tables.append("host_labels")
    for table in tables:
        var renamed = _refused_after(
            server, "start_rename_" + table, "ALTER TABLE " + table + " RENAME TO " + table + "_away"
        )
        assert_equal(
            renamed, 'database:database: ERROR: relation "' + table + '" does not exist (SQLSTATE 42P01)'
        )
    var retyped = _refused_after(
        server,
        "start_retyped",
        "INSERT INTO spent_tokens (jti, until_unix) VALUES ('x', 5000); "
        "ALTER TABLE spent_tokens ALTER COLUMN until_unix TYPE text",
    )
    assert_true(retyped.startswith("database:database: "))


# Proves: a start whose clock reads above the largest counter the database keeps is refused with the text that names it, and
# a start that is given a bound of its own is the one the coordinator makes, which loads the ids of CI's tokens still
# standing and records the holder and the time of its lease.
# Catches: a lease time written wrapped, and a start that loads ids already past.
def test_a_start_reads_its_clock_and_loads_the_spent_ids_still_standing(server: TestServer) raises:
    _database(server, "start_clock")
    var refused = False
    var clock_dsn = _dsn(server, "start_clock")
    try:
        _ = open_store(clock_dsn, _options(), "far", UInt64.max, SettableClock(SPENT_NOW))
    except e:
        refused = True
        assert_true(e.kind == DatabaseError.LOAD)
        assert_equal(
            String(e), "database:counter: 18446744073709551615 is above the largest counter the database keeps"
        )
    assert_true(refused)

    var near = open_store(clock_dsn, _options(), "near", AT, SettableClock(SPENT_NOW))
    near.store.spend("past", SPENT_NOW, 1)
    near.store.spend("standing", SPENT_NOW + 1, 1)
    near.store.stop()
    var again = open_store(clock_dsn, _options(), "again", AT, SettableClock(SPENT_NOW))
    assert_equal(len(again.loaded.spent), 1)
    assert_true(again.loaded.spent[0] == SpentId("standing", SPENT_NOW + 1))
    assert_equal(server.column("start_clock", "SELECT holder || ',' || since_unix FROM hostkeeper.\"lease\"")[0], "again,1900000000")
    assert_equal(again.store.epoch().value(), near.store.epoch().value() + 1)
    again.store.stop()


# Proves: a pool of no writing session is refused at the start with the flag's name, before any session is opened, and a
# connection string that makes no configuration (a Unix socket) is the string's refusal.
# Catches: a start with no session to write on, and a string's refusal said as the server's.
def test_a_start_refuses_a_pool_of_none_and_a_string_that_makes_no_configuration(server: TestServer) raises:
    _database(server, "start_pool")
    var none = Options(
        0, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", 30_000, Timing.of(30, 30)
    )
    var refused = False
    var pool_dsn = _dsn(server, "start_pool")
    try:
        _ = open_store(pool_dsn, none, "none", AT, SettableClock(SPENT_NOW))
    except e:
        refused = True
        assert_true(e.kind == DatabaseError.REFUSED)
        assert_equal(
            String(e),
            "the database refused the coordinator: --database-pool: the pool holds at least one writing session",
        )
    assert_true(refused)
    var socket = Dsn.parse("host=/var/run/none user=x dbname=y sslmode=disable")
    var dsn_refused = False
    try:
        _ = open_store(socket, _options(), "socket", AT, SettableClock(SPENT_NOW))
    except e:
        dsn_refused = True
        assert_true(e.kind == DatabaseError.DSN)
        assert_true(String(e).startswith("--database-dsn-file: "))
    assert_true(dsn_refused)


# Proves: a database that is not there is refused by the server's own words, and a server that is not up is told from it:
# `NOT_UP`, with the connect's own text.
# Catches: a refusal of a login or a database read as a server not yet up, which a supervisor would start the coordinator
# again for, for ever.
def test_a_database_that_is_not_there_is_refused_and_a_server_not_up_is_told_from_it(server: TestServer) raises:
    var refused = False
    var nowhere = _dsn(server, "start_nowhere")
    try:
        _ = open_store(nowhere, _options(), "nowhere", AT, SettableClock(SPENT_NOW))
    except e:
        refused = True
        assert_true(e.kind == DatabaseError.REFUSED)
        assert_true(String(e).startswith("the database refused the coordinator: "))
        assert_true("start_nowhere" in String(e))
    assert_true(refused)


def _down(dsn: Dsn) raises:
    var down = False
    try:
        _ = open_store(dsn, _options(), "down", AT, SettableClock(SPENT_NOW))
    except e:
        down = True
        assert_true(e.kind == DatabaseError.NOT_UP)
        assert_true(String(e).startswith("the database is not up: "))
    assert_true(down)


def _landed(var change: Commit) -> Landing:
    return Landing(String(ID), True, Optional[Owned](Owned(change)))


def _not_landed(var change: Commit) -> Landing:
    return Landing(String(ID), False, Optional[Owned](Owned(change)))


# Proves: the desired state of a commit that landed is laid over memory row by row: a state it made is taken, and a service that
# memory changed since stays as memory has it; a change that did not land, or
# had no desired state, gives nothing.
# Catches: a landed change that overwrites what memory did since, or a state that does not read.
def test_a_desired_state_that_landed_is_laid_over_memory() raises:
    var before = desired_at("1.0", "a")
    var after = desired_at("2.0", "b")
    var commit = Commit()
    commit.desired = Optional[Pair[DesiredHeld]](Pair[DesiredHeld](before.copy(), after.copy()))
    var landing = _landed(commit.copy())
    var taken = desired_over(landing, before)
    assert_true(Bool(taken))
    assert_true(taken.value() == after)

    var moved = desired_at("1.5", "c")
    var over = desired_over(landing, moved)
    assert_true(Bool(over))
    assert_true(over.value().desired.get("kbf").value() == moved.desired.get("kbf").value())

    assert_false(Bool(desired_over(_landed(Commit()), before)))
    var not_landed = _not_landed(commit^)
    assert_false(Bool(desired_over(not_landed, before)))
    assert_equal(len(not_landed.lines()), 0)


# Proves: the operations state of a commit that landed is laid over memory with its audit lines in the ring, in order and each
# once, the ring cut to its size; a counter memory holds above what the database keeps, or a change without an operations
# state, gives nothing.
# Catches: an audit line twice in the ring, a ring over its size, and a ring out of order.
def test_an_operations_state_that_landed_is_laid_over_memory_with_its_audit_lines() raises:
    var before = OpsState()
    var after = rich_ops()
    var held = lines(55, 70)
    var commit = Commit()
    commit.ops = Optional[Pair[OpsState]](Pair[OpsState](before.copy(), after.copy()))
    commit.audit = held.copy()
    var landing = _landed(commit^)
    var memory = before.copy()
    memory.audit = ring(lines(1, 60))
    var found = ops_over(landing, memory)
    assert_true(Bool(found))
    var over = found.take()
    var seqs = List[UInt64]()
    for entry in over.audit:
        seqs.append(entry.seq)
    assert_equal(len(seqs), 64)
    for i in range(len(seqs)):
        assert_equal(seqs[i], UInt64(7 + i))
    var want = normal(after)
    want.audit = over.audit.copy()
    assert_true(normal(over) == want)

    var huge = before.copy()
    var marks = ServiceOps()
    marks.halt_generation = UInt64.max
    _ = huge.services.insert("x", marks^)
    assert_false(Bool(ops_over(landing, huge)))
    var big_before = Commit()
    big_before.ops = Optional[Pair[OpsState]](Pair[OpsState](huge.copy(), after.copy()))
    assert_false(Bool(ops_over(_landed(big_before^), before)))
    var big_after = Commit()
    big_after.ops = Optional[Pair[OpsState]](Pair[OpsState](before.copy(), huge.copy()))
    assert_false(Bool(ops_over(_landed(big_after^), before)))
    assert_false(Bool(ops_over(_landed(Commit()), before)))
    var unlanded = Landing(landing.id.copy(), False, landing.change.copy())
    assert_false(Bool(ops_over(unlanded, before)))
    assert_equal(len(unlanded.lines()), 0)
    assert_equal(len(landing.lines()), len(held))


# Proves: the verdicts of a commit that landed are laid over memory, and a change that did not land or had none gives nothing.
# Catches: verdicts a landed change made that memory never takes.
def test_verdicts_that_landed_are_laid_over_memory() raises:
    var before = VerdictsHeld()
    var after = rich_verdicts()
    var commit = Commit()
    commit.verdicts = Optional[Pair[VerdictsHeld]](Pair[VerdictsHeld](before.copy(), after.copy()))
    var landing = _landed(commit^)
    var taken = verdicts_over(landing, before)
    assert_true(Bool(taken))
    assert_true(taken.value() == after)
    assert_false(Bool(verdicts_over(_landed(Commit()), before)))
    var unlanded = Landing(landing.id.copy(), False, landing.change.copy())
    assert_false(Bool(verdicts_over(unlanded, before)))


# Proves: a commit that landed with no change handed over (a commit made outside an edit) gives memory nothing: no lines and no
# state laid over.
# Catches: a landing without its change read as an empty change that clears memory.
def test_a_landing_without_its_change_gives_memory_nothing() raises:
    var landing = Landing(String(ID), True, Optional[Owned]())
    assert_equal(len(landing.lines()), 0)
    assert_false(Bool(ops_over(landing, OpsState())))
    assert_false(Bool(desired_over(landing, DesiredHeld())))
    assert_false(Bool(verdicts_over(landing, VerdictsHeld())))


def main() raises:
    test_a_desired_state_that_landed_is_laid_over_memory()
    test_an_operations_state_that_landed_is_laid_over_memory_with_its_audit_lines()
    test_verdicts_that_landed_are_laid_over_memory()
    test_a_landing_without_its_change_gives_memory_nothing()
    var server = TestServer.start()
    test_a_database_with_rows_this_build_cannot_read_refuses_the_start(server)
    test_a_start_reads_its_clock_and_loads_the_spent_ids_still_standing(server)
    test_a_start_refuses_a_pool_of_none_and_a_string_that_makes_no_configuration(server)
    test_a_database_that_is_not_there_is_refused_and_a_server_not_up_is_told_from_it(server)
    var down = _dsn(server, "start_down")
    server.stop()
    _down(down)
