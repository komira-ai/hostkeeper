# =============================================================================
# test_pg_golden.mojo -- the rows the Rust store wrote are read back by this store, and the reverse.
# =============================================================================
#
# The Mojo side of crates/hostkeeper-coordinator/tests/fixtures/postgres_rows/rows.sql (the golden) and of the Rust tests
# `the_golden_rows_are_what_the_rust_store_writes` and `the_golden_rows_load_into_the_rust_store`
# (crates/hostkeeper-coordinator/src/store/postgres/tests/golden_rows.rs), after jobscheduler's golden rows fixture.
#
# The golden is the SQL that puts the state tables' rows back after one fixed commit sequence: the desired state of
# `desired_with_release("2.0", "c")`; the operations state of `rich_ops()` with the audit lines 1 to 3; the verdicts of
# `rich_verdicts()`; the accounts of `rich_accounts()`; the layout of `rich_layout()`; then one spend of the id `j1` until 200
# at 100. A list of `format()` queries, one for each table, makes the server write it: the same texts as the Rust test's
# `DUMP`, one statement for each row, the tables in the order of the list (a table a foreign key points at first), the rows of
# a table in the byte order of their statements, a jsonb as its text.
#
# Left out of the golden, because the rows hold a random value, a clock reading or nothing the sequence wrote: `lease` (the
# epoch and the holder), `instances` (a uuid and times), `tx_ledger` (a uuid and the commit time), `schema_version` (the
# migrations' time), the column `set_seq` of `desired` (a database sequence, which a start numbers again), `lab_placements`
# (the layout places every subject on a sled, so the table stays empty), and the tables the migrations seed and the sequence
# does not touch (`cluster_quiet`, `enrollment_serial`, `login_gate`, `rollout_gate`).
#
# Differences from the Rust tests: a mismatch raises an error that holds the whole dump (no regeneration by environment); the
# database of each test is a copy of one migrated template.
# =============================================================================

from std.pathlib import Path
from std.testing import assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.audit import AuditLine, Logged
from hostkeeper_coordinator_store.backend import Backend, LoggedVisitor, SpentId
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.conformance_data import (
    desired_with_release,
    lines,
    normal,
    rich_accounts,
    rich_layout,
    rich_ops,
    rich_verdicts,
    ring,
)
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.postgres import Postgres, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000


def dump_queries() -> List[String]:
    """The dump, one query for each table, each row one statement: the texts of the Rust test's `DUMP`."""
    var out = List[String]()
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO api_tokens (name, record) VALUES (%L, %L);', name, record) "
            "AS s FROM api_tokens) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO assignments (service, scope, target, entry) VALUES (%L, "
            "%L, %L, %L);', service, scope, target, entry) AS s FROM assignments) AS q ORDER BY s COLLATE "
            "ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO audit (seq, at_unix, by_name, action, service, node_id, "
            "reason, host_group, api_token) VALUES (%L, %L, %L, %L, %L, %L, %L, %L, %L);', seq, at_unix, by_name, "
            "action, service, node_id, reason, host_group, api_token) AS s FROM audit) AS q ORDER BY s COLLATE "
            "ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('UPDATE audit_counter SET next = %L WHERE id = 1;', next) AS s FROM "
            "audit_counter) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO bad_versions (service, version, by_force, position) VALUES "
            "(%L, %L, %L, %L);', service, version, by_force, position) AS s FROM bad_versions) AS q ORDER BY s "
            "COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO desired (service, version, max_updating, min_up, "
            "release_digest, release_index, generation, write_id, replaced_version, replaced_min_up, set_for) "
            "VALUES (%L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L);', service, version, max_updating, min_up, "
            "release_digest, release_index, generation, write_id, replaced_version, replaced_min_up, set_for) AS "
            "s FROM desired) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO desired_digests (service, version, release) VALUES (%L, "
            "%L, %L);', service, version, release) AS s FROM desired_digests) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO exclusions (service, node_id, reason, position) VALUES "
            "(%L, %L, %L, %L);', service, node_id, reason, position) AS s FROM exclusions) AS q ORDER BY s "
            "COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO failure_acks (service, node_id, report, position) VALUES "
            "(%L, %L, %L, %L);', service, node_id, report, position) AS s FROM failure_acks) AS q ORDER BY s "
            "COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO halt_reports (service, node_id, kind, target, report, "
            "position) VALUES (%L, %L, %L, %L, %L, %L);', service, node_id, kind, target, report, position) AS s "
            "FROM halt_reports) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO halts (service, node_id, check_name, target, origin, "
            "report) VALUES (%L, %L, %L, %L, %L, %L);', service, node_id, check_name, target, origin, report) AS "
            "s FROM halts) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO holds (service, scope, target, reason, by_name, at_unix, "
            "position) VALUES (%L, %L, %L, %L, %L, %L, %L);', service, scope, target, reason, by_name, at_unix, "
            "position) AS s FROM holds) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO host_labels (node_id, key, value) VALUES (%L, %L, %L);', "
            "node_id, key, value) AS s FROM host_labels) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO inventory (host_id, role, data_macs, bmc_mac, serial, "
            "notes, platform, by_name, at_unix, position, approve_until_unix, used_request_id, used_unix, "
            "host_group) VALUES (%L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L);', host_id, role, "
            "data_macs, bmc_mac, serial, notes, platform, by_name, at_unix, position, approve_until_unix, "
            "used_request_id, used_unix, host_group) AS s FROM inventory) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO lab_cluster (id, record) VALUES (%L, %L);', id, record) AS "
            "s FROM lab_cluster) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO lab_devices (id, record) VALUES (%L, %L);', id, record) AS "
            "s FROM lab_devices) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO lab_racks (id, record) VALUES (%L, %L);', id, record) AS s "
            "FROM lab_racks) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO lab_rows (id, record) VALUES (%L, %L);', id, record) AS s "
            "FROM lab_rows) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO lab_sled_items (subject, record) VALUES (%L, %L);', "
            "subject, record) AS s FROM lab_sled_items) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO lab_sleds (id, record) VALUES (%L, %L);', id, record) AS s "
            "FROM lab_sleds) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO maintenance_runs (run_id, kinds, host_ids, host_group, "
            "window_start_unix, window_end_unix, batch, drain_deadline_secs, take_last_host, reason, by_name, "
            "scheduled_unix, cancelled_unix, position, xcode_sha256) VALUES (%L, %L, %L, %L, %L, %L, %L, %L, %L, "
            "%L, %L, %L, %L, %L, %L);', run_id, kinds, host_ids, host_group, window_start_unix, window_end_unix, "
            "batch, drain_deadline_secs, take_last_host, reason, by_name, scheduled_unix, cancelled_unix, "
            "position, xcode_sha256) AS s FROM maintenance_runs) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO maintenance_hosts (run_id, host_id, host_group, step, "
            "since_unix, kinds, applied, skipped_because, reason, position, offered_again, baked_beats, queued, "
            "order_try) VALUES (%L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L);', run_id, host_id, "
            "host_group, step, since_unix, kinds, applied, skipped_because, reason, position, offered_again, "
            "baked_beats, queued, order_try) AS s FROM maintenance_hosts) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO min_versions (service, scope, target, version) VALUES (%L, "
            "%L, %L, %L);', service, scope, target, version) AS s FROM min_versions) AS q ORDER BY s COLLATE "
            "ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO releases (service, version, targets, release_index_digest) "
            "VALUES (%L, %L, %L, %L);', service, version, targets, release_index_digest) AS s FROM releases) AS q "
            "ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO rollouts (service, version, entered, paused_by, "
            "paused_reason) VALUES (%L, %L, %L, %L, %L);', service, version, entered, paused_by, paused_reason) "
            "AS s FROM rollouts) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO rollout_done (service, node_id) VALUES (%L, %L);', "
            "service, node_id) AS s FROM rollout_done) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO services (service, last_good, halt_generation, "
            "force_generation, uninstall_generation, force, repository, trusted_publishers) VALUES (%L, %L, %L, "
            "%L, %L, %L, %L, %L);', service, last_good, halt_generation, force_generation, uninstall_generation, "
            "force, repository, trusted_publishers) AS s FROM services) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO spent_tokens (jti, until_unix) VALUES (%L, %L);', jti, "
            "until_unix) AS s FROM spent_tokens) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('UPDATE state_versions SET version = %L WHERE part = %L;', version, "
            "part) AS s FROM state_versions) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO uninstall_intents (service, node_id, generation) VALUES "
            "(%L, %L, %L);', service, node_id, generation) AS s FROM uninstall_intents) AS q ORDER BY s COLLATE "
            "ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO users (name, record) VALUES (%L, %L);', name, record) AS s "
            "FROM users) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO verdict_counted (service, position, node_id, report) "
            "VALUES (%L, %L, %L, %L);', service, position, node_id, report) AS s FROM verdict_counted) AS q ORDER "
            "BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO verdict_standing (service, node_id, report) VALUES (%L, "
            "%L, %L);', service, node_id, report) AS s FROM verdict_standing) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    return out^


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


def _template(server: TestServer) raises:
    """The database `tpl` with every migration applied, which each test's database copies."""
    server.create_database("tpl")
    var session = Dial.of(_dsn(server, "tpl"), TIMEOUTS).connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


def _copy(server: TestServer, db: String) raises:
    """A database `db` of its own, a copy of the template, whose search path is the store's schema."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _pair[T: Copyable & Deinitable](before: T, after: T) -> Optional[Pair[T]]:
    return Optional[Pair[T]](Pair[T](before.copy(), after.copy()))


def _dump(server: TestServer, db: String) raises -> String:
    """What the tables hold, as the SQL that puts it back."""
    var text = String()
    for query in dump_queries():
        for row in server.column(db, query):
            text += row + "\n"
    return text^


def _golden() raises -> String:
    return Path("rows.sql").read_text()


struct _Held(Movable):
    """What the sequence commits: the states the builders give."""

    var desired: DesiredHeld
    var ops: OpsState
    var verdicts: VerdictsHeld
    var accounts: Accounts
    var layout: Layout
    var audit: List[AuditLine]

    def __init__(out self) raises:
        self.desired = desired_with_release("2.0", "c")
        self.audit = lines(1, 3)
        self.ops = rich_ops()
        self.ops.audit = ring(self.audit)
        self.verdicts = rich_verdicts()
        self.accounts = rich_accounts()
        self.layout = rich_layout()


def _write[B: Backend](store: B, held: _Held) raises:
    """The fixed sequence: the desired state, the operations state with its audit lines, the verdicts, the accounts, the
    layout, and one spend."""
    var first = Commit()
    first.desired = _pair(DesiredHeld(), held.desired)
    store.commit(first)
    var second = Commit()
    second.ops = _pair(OpsState(), held.ops)
    second.audit = held.audit.copy()
    store.commit(second)
    var third = Commit()
    third.verdicts = _pair(VerdictsHeld(), held.verdicts)
    store.commit(third)
    var fourth = Commit()
    fourth.accounts = _pair(Accounts(), held.accounts)
    store.commit(fourth)
    var fifth = Commit()
    fifth.layout = _pair(Layout(), held.layout)
    store.commit(fifth)
    store.spend("j1", 200, 100)


struct _Lines(LoggedVisitor):
    var seen: List[Logged]

    def __init__(out self):
        self.seen = List[Logged]()

    def visit(mut self, var line: Logged):
        self.seen.append(line^)


def _store(server: TestServer, db: String) raises -> Postgres[SettableClock]:
    var started = open_store(_dsn(server, db), _options(), "golden", AT, SettableClock(SPENT_NOW))
    return started.store.copy()


# Proves: the rows this store leaves after the fixed commit sequence, dumped by the queries of `dump_queries`, are the bytes of
# the golden file the Rust store's test holds its own rows to.
# Catches: a change of the rows this store writes (a column's text, a part's version, the audit lines, the spent id) that the
# Rust store does not make, which a round trip through this store alone would never show.
def test_the_golden_rows_are_what_the_mojo_store_writes(server: TestServer) raises:
    _copy(server, "golden_write")
    var store = _store(server, "golden_write")
    _write(store, _Held())
    store.stop()
    var got = _dump(server, "golden_write")
    var golden = _golden()
    if got != golden:
        raise Error("rows.sql is not what the Mojo store writes.\nwritten (replace the golden with this):\n" + got)


# Proves: the golden rows, which the Rust store wrote, load into this store as the states, the audit lines and the spent id the
# builders give, and dump again as the golden.
# Catches: a reader of this store that misreads a row the Rust store wrote (a column read as another type, a list in another
# order, a default taken for a value), which only rows written by the Rust store can show.
def test_the_golden_rows_load_into_the_mojo_store(server: TestServer) raises:
    _copy(server, "golden_load")
    var golden = _golden()
    server.execute("golden_load", golden)
    assert_true(_dump(server, "golden_load") == golden, "the loaded rows dump as the golden")
    var store = _store(server, "golden_load")
    var held = _Held()
    var back = store.load().alike()
    assert_true(back.desired == held.desired, "the desired state came back changed")
    assert_true(normal(back.ops) == normal(held.ops), "the operations state came back changed")
    assert_true(back.verdicts == held.verdicts, "the verdicts came back changed")
    assert_true(back.accounts == held.accounts, "the accounts came back changed")
    assert_true(back.layout == held.layout, "the layout came back changed")
    var spent = List[SpentId]()
    spent.append(SpentId("j1", 200))
    assert_true(back.spent == spent, "the spent id came back changed")
    var seen = _Lines()
    store.audit_each(seen)
    var want = List[Logged]()
    for line in held.audit:
        want.append(line.copy().into_logged())
    assert_true(seen.seen == want, "the audit lines came back changed")
    store.stop()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_the_golden_rows_are_what_the_mojo_store_writes(server)
    test_the_golden_rows_load_into_the_mojo_store(server)
    server.stop()
