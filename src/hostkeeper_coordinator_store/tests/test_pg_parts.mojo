# =============================================================================
# test_pg_parts.mojo -- the parts of the state as rows: read whole, with their versions, in one snapshot.
# =============================================================================
#
# Ports the parts reads of crates/hostkeeper-coordinator/src/store/postgres/ (parts.rs) that need only the layers under them: a
# database filled with the rows of `rows.mojo` after `migrate.apply`, then `parts.load`, `reread` and `reload_part`; and, from
# tests/reload.rs and tests/schema.rs, what a load leaves out (the spent ids past, the audit lines that are audit-only). The
# Rust tests of the coordinator's reads (tests/reads.rs) go through the store (its audit pages, its retention mark and its
# start) and are the store's, which this layer does not hold; they are not ported here.
#
# Differences from the Rust tests (which have no test of `parts.rs` of its own: the store tests read it through the store):
# - Each part is filled with the statements of `rows.mojo` (`changes`) and `queue_seq.stamps`, the audit lines, the facts
#   generations, the spent ids and the versions with SQL, and read back with `load`.
# - The statement a `Between` runs between the two reads of `reread` is another session's commit, which the Rust tests make
#   with `Between` too (a boxed closure): here a struct that shares its session.
# - A copy of the migrated database (`CREATE DATABASE ... TEMPLATE`) is each test's database; one server serves the file.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from db_postgres.wire.pg_types import PgValue

from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.accounts import Accounts, ApiToken, User
from hostkeeper_coordinator_store.backend import SpentId
from hostkeeper_coordinator_store.desired import Desired, Held
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.edit import Part, all_parts
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.host_groups import GroupDesired, HostGroup, HostGroups
from hostkeeper_coordinator_store.layout import Layout, Record, Records
from hostkeeper_coordinator_store.migrate import apply, checked, shipped
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.parts import (
    AUDIT_ONLY,
    Between,
    Known,
    Loading,
    NoBetween,
    Raw,
    SnapshotRead,
    Versions,
    in_snapshot,
    load,
    load_here,
    logged_of,
    raw,
    reload_part,
    reread,
    stale_parts,
    tables_of,
    unwritten,
    versions,
)
from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.policy import Policy
from hostkeeper_coordinator_store.queue_seq import stamps
from hostkeeper_coordinator_store.registry import Digest, Registry
from hostkeeper_coordinator_store.role_limits import RoleLimits
from hostkeeper_coordinator_store.rows import Table, Tables, changes
from hostkeeper_coordinator_store.rows_small import ACCOUNTS_TABLES, LAYOUT_TABLES, accounts_rows, layout_rows
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount, int8_at, text_at
from hostkeeper_coordinator_store.state_desired import DESIRED_TABLES, VERDICTS_TABLES, desired_rows, verdicts_rows
from hostkeeper_coordinator_store.state_ops_rows import ops_rows, ops_tables
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld
from hostkeeper_coordinator_store.write_record import Replaced, WriteId, WriteRecord
from hostkeeper_wire.version import Version

comptime HASH = "$argon2id$v=19$m=19456,t=2,p=1$c2FsdHNhbHQ$aGFzaA"


def _dial(server: TestServer, db: String) raises -> Dial:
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
        TIMEOUTS,
    )


def _template(server: TestServer) raises:
    server.create_database("tpl")
    var session = _dial(server, "tpl").connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


def _session(server: TestServer, db: String) raises -> Session:
    """A session on a copy of the migrated database named `db`."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')
    return _dial(server, db).connect(StatementCount(), False)


def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _write(mut session: Session, tables: List[Table], before: Tables, after: Tables) raises:
    """Runs the statements that take the rows of `tables` from `before` to `after`."""
    for statement in changes(tables, before, after):
        _ = session.execute(statement.sql, statement.params)


def _held() raises -> Held:
    """A desired state with two services (one with a registry of digests), a write record and a host group."""
    var held = Held()
    held.insert(
        "kbf",
        Desired.parse('{"version":"1.0","min_up":{"storage":1,"frontend":0}}'),
        Registry.read(parse_document('{"1.0":"' + _rep("a", 64) + '"}')),
    )
    held.insert("web", Desired.parse('{"version":"2.0","min_up":{"storage":0,"frontend":0}}'), Registry())
    _ = held.records.insert(
        "kbf",
        WriteRecord(4, Optional[Replaced](Replaced(Version.parse("0.9"), RoleLimits())), Optional[WriteId](WriteId.parse("ci-run-9"))),
    )
    var desired = OrderedMap[GroupDesired]()
    _ = desired.insert(
        "tierstore",
        GroupDesired(Version.parse("2.4.0"), 2, Optional[String]("ci-run-7"), Optional[Version](Version.parse("2.3.0"))),
    )
    var packages = List[String]()
    packages.append("tierstore")
    packages.append("hostkeeper")
    var groups = OrderedMap[HostGroup]()
    _ = groups.insert("web", HostGroup(packages^, Policy(), 3, "alice", 1800000000, desired^))
    held.host_groups = HostGroups(groups^)
    return held^


def _ops() raises -> OpsState:
    return OpsState.from_json(
        parse_document(
            '{"schema":1,"hosts":{"s1":{"labels":{"rack":"r1"}}},'
            '"excluded":[{"service":"kbf","node_id":"s2","reason":"bad disk"}],'
            '"services":{"kbf":{"last_good":"1.0","halt_generation":2}},'
            '"holds":[{"service":"kbf","scope":"fleet","reason":"a","by":"op","at_unix":4}]}'
        ),
        False,
    )


def _accounts() raises -> Accounts:
    var user = User()
    user.hash = String(HASH)
    user.enabled = True
    user.created_by = "coordinator"
    user.created_at = 1800000000
    user.name = "ana"
    var users = OrderedMap[User]()
    _ = users.insert("ana", user^)
    var token = ApiToken()
    token.name = "ci-ops"
    token.sha256 = _rep("a", 64)
    token.owner = "ana"
    token.created_by = "ana"
    token.created_at = 1800000100
    var tokens = OrderedMap[ApiToken]()
    _ = tokens.insert("ci-ops", token^)
    return Accounts.new(users^, tokens^)


def _layout() raises -> Layout:
    var rows = List[Record]()
    rows.append(Record("row-1", parse_document('{"number":1}')))
    var racks = List[Record]()
    racks.append(Record("rack-1", parse_document('{"row":"row-1","number":1,"height_u":10}')))
    return Layout.of_records(
        "layout", "Lab", rows^, racks^, List[Record](), Records(List[Record](), List[Record](), List[Record]())
    )


def _verdicts() raises -> VerdictsHeld:
    var report = '{"target":"2.0","outcome":"failed","phase":"boot","reason":"x"}'
    return VerdictsHeld.from_json(
        parse_document(
            '{"services":{"kbf":{"standing":{"s1":' + report + '},"counted":[{"node_id":"s2","report":' + report + "}]}}}"
        )
    )


struct _Fixture(Movable):
    """What a filled database holds, as values."""

    var held: Held
    var ops: OpsState
    var accounts: Accounts
    var layout: Layout
    var verdicts: VerdictsHeld

    def __init__(out self) raises:
        self.held = _held()
        self.ops = _ops()
        self.accounts = _accounts()
        self.layout = _layout()
        self.verdicts = _verdicts()


def _fill(server: TestServer, db: String, mut session: Session) raises -> _Fixture:
    """Fills the part's tables with `_Fixture`'s values, numbers the desired versions, and sets the versions of the parts
    to 7 (desired), 8 (ops), 9 (accounts), 10 (layout) and 11 (verdicts)."""
    var fixture = _Fixture()
    _write(session, DESIRED_TABLES(), Tables(), desired_rows(fixture.held))
    for statement in stamps(Held(), fixture.held):
        _ = session.execute(statement.sql, statement.params)
    _write(session, ops_tables(), Tables(), ops_rows(fixture.ops))
    _write(session, ACCOUNTS_TABLES(), Tables(), accounts_rows(fixture.accounts))
    _write(session, LAYOUT_TABLES(), Tables(), layout_rows(fixture.layout))
    _write(session, VERDICTS_TABLES(), Tables(), verdicts_rows(fixture.verdicts))
    server.execute(
        db,
        "UPDATE state_versions SET version = 7 WHERE part = 'desired'; "
        "UPDATE state_versions SET version = 8 WHERE part = 'ops'; "
        "UPDATE state_versions SET version = 9 WHERE part = 'accounts'; "
        "UPDATE state_versions SET version = 10 WHERE part = 'layout'; "
        "UPDATE state_versions SET version = 11 WHERE part = 'verdicts'",
    )
    return fixture^


def _end_session(server: TestServer, db: String, mut session: Session) raises:
    """Ends the server's process of `session`."""
    server.execute(db, "SELECT pg_terminate_backend(" + String(session.backend_pid()) + ")")


# Proves: each part names its tables: the desired state's three, the operations state's twenty with the groups' marks and the
# maintenance runs after the rest, the accounts' two, the layout's six and the verdicts' two; the six audit-only actions are
# the console's; a version table holds a version or none for each part, and a `Known` shares its versions between its
# copies, remembers a part's version, and forgets it.
# Catches: a part read from the wrong tables, an audit-only action left in the ring, and a copy of the known versions that
# does not see another's update.
def test_each_part_names_its_tables_and_the_known_versions_are_shared() raises:
    assert_equal(len(tables_of(Part.DESIRED)), len(DESIRED_TABLES()))
    assert_equal(tables_of(Part.DESIRED)[0].name, "desired")
    assert_equal(len(tables_of(Part.OPS)), 20)
    assert_equal(len(tables_of(Part.ACCOUNTS)), 2)
    assert_equal(len(tables_of(Part.LAYOUT)), 6)
    assert_equal(len(tables_of(Part.VERDICTS)), 2)
    assert_true(
        AUDIT_ONLY()
        == [
            "console_open",
            "console_close",
            "console_denied",
            "power_action",
            "boot_device_set",
            "console_coordinator_start",
        ]
    )

    var empty = Versions()
    for part in all_parts():
        assert_false(Bool(empty.get(part)))
    assert_equal(String(empty), "{}")
    empty.set(Part.OPS, 4)
    empty.set(Part.VERDICTS, 9)
    assert_equal(String(empty), "{Part::ops: 4, Part::verdicts: 9}")
    assert_equal(empty.get(Part.OPS).value(), 4)
    var other = empty.copy()
    assert_true(other == empty)
    other.forget(Part.OPS)
    assert_true(other != empty)
    assert_false(Bool(other.get(Part.OPS)))

    var known = Known.of(empty^)
    var shared = known.copy()
    assert_equal(known.get(Part.OPS).value(), 4)
    shared.set(Part.OPS, 5)
    assert_equal(known.get(Part.OPS).value(), 5)
    known.forget(Part.OPS)
    assert_false(Bool(shared.get(Part.OPS)))
    assert_equal(shared.get(Part.VERDICTS).value(), 9)
    assert_false(Bool(Known().get(Part.DESIRED)))


# Proves: a load reads every part's rows and their versions, the facts generations of the hosts that have one, the ring (the
# newest 64 audit lines that are not audit-only, oldest first, every column of a line read) and the spent ids still in force
# at `now` (one that ends exactly at `now` is not), and the state it gives back is what was written: the desired state with
# its numbers, the operations state with its ring, the accounts, the layout and the verdicts.
# Catches: a part read at another version than its rows, a console line in the ring, a spent id past that comes back, and a
# column of the audit read as another.
def test_a_load_reads_every_part_with_its_version(server: TestServer) raises:
    var session = _session(server, "pt_load")
    var fixture = _fill(server, "pt_load", session)
    server.execute(
        "pt_load",
        "INSERT INTO audit (seq, at_unix, by_name, action) SELECT n, 1000 + n, 'alice', "
        "CASE WHEN n % 10 = 0 THEN 'console_open' ELSE 'exclude' END FROM generate_series(1, 80) n; "
        "INSERT INTO audit (seq, at_unix, by_name, action, service, node_id, reason, host_group, api_token) VALUES "
        "(81, 2000, 'coordinator', 'halt', 'kbf', 's1', 'bad', 'web', 'ci-ops'); "
        "INSERT INTO enrollment_hosts (host_id, key_hash, machine_id, role, services, duplicate, facts_generation) VALUES "
        "('h1', '\\x00', 'm1', 'web', '{}', false, 5), ('h0', '\\x00', 'm0', 'web', '{}', false, 3), "
        "('h2', '\\x00', 'm2', 'web', '{}', false, NULL); "
        "INSERT INTO spent_tokens (jti, until_unix) VALUES ('j1', 100), ('j2', 5000), ('j3', 1000), ('j4', 1001)",
    )
    var loading = load(session, 1000)
    assert_true(loading.loaded.copy().alike().desired == fixture.held)
    assert_equal(len(loading.loaded.desired.seqs), 3)
    assert_equal(loading.loaded.desired.seqs.get(Optional[String](), "kbf").value(), 1)
    assert_equal(loading.loaded.desired.seqs.get(Optional[String](), "web").value(), 2)
    assert_equal(loading.loaded.desired.seqs.get(Optional[String]("web"), "tierstore").value(), 3)

    var ring = loading.loaded.ops.audit.copy()
    assert_equal(len(ring), 64)
    assert_equal(ring[0].seq, 11)
    assert_equal(ring[62].seq, 79)
    assert_equal(ring[63].seq, 81)
    for i in range(1, len(ring)):
        assert_true(ring[i - 1].seq < ring[i].seq)
        assert_true(ring[i].action != "console_open")
    assert_equal(ring[0].by, "alice")
    assert_false(Bool(ring[0].service))
    assert_equal(ring[63].by, "coordinator")
    assert_equal(ring[63].action, "halt")
    assert_equal(ring[63].service.value(), "kbf")
    assert_equal(ring[63].node_id.value(), "s1")
    assert_equal(ring[63].reason.value(), "bad")
    assert_equal(ring[63].host_group.value(), "web")
    assert_equal(ring[63].api_token.value(), "ci-ops")
    assert_false(Bool(ring[63].subject))
    assert_false(Bool(ring[63].source))
    var expected = fixture.ops.copy()
    expected.audit = ring^
    assert_true(loading.loaded.ops == expected)
    assert_true(loading.loaded.facts.value().keys() == ["h0", "h1"])
    assert_equal(loading.loaded.facts.value().get("h0").value(), 3)
    assert_equal(loading.loaded.facts.value().get("h1").value(), 5)
    assert_true(loading.loaded.accounts == fixture.accounts)
    assert_true(loading.loaded.layout == fixture.layout)
    assert_true(loading.loaded.verdicts == fixture.verdicts)
    assert_true(loading.loaded.spent == [SpentId("j2", 5000), SpentId("j4", 1001)])
    assert_equal(loading.versions.get(Part.DESIRED).value(), 7)
    assert_equal(loading.versions.get(Part.OPS).value(), 8)
    assert_equal(loading.versions.get(Part.ACCOUNTS).value(), 9)
    assert_equal(loading.versions.get(Part.LAYOUT).value(), 10)
    assert_equal(loading.versions.get(Part.VERDICTS).value(), 11)

    # The transaction is over: another statement runs on the session as any.
    assert_equal(int8_at(session.query_one("SELECT 1::bigint", List[PgValue]()), 0, 0), 1)
    # A load of an empty database is the empty state.
    var empty = _session(server, "pt_empty")
    var nothing = load(empty, 0)
    assert_true(nothing.loaded.desired == Held())
    assert_true(nothing.loaded.ops == OpsState())
    assert_equal(len(nothing.loaded.ops.audit), 0)
    assert_equal(len(nothing.loaded.facts.value()), 0)
    assert_equal(len(nothing.loaded.spent), 0)
    assert_equal(nothing.versions.get(Part.DESIRED).value(), 0)
    empty.close()
    session.close()


# Proves: the ring takes the lines that are not audit-only newest first up to its size and gives them oldest first, a line
# whose number is below zero reads as 0 (the number a database that cannot hold it would), a null column is none, and the facts
# generations are the hosts' that have one, by host.
# Catches: a ring in the order the SQL reads it, and a negative number read as a huge unsigned one.
def test_the_ring_leaves_the_console_out_and_reads_a_line_whole(server: TestServer) raises:
    var session = _session(server, "pt_ring")
    server.execute(
        "pt_ring",
        "INSERT INTO audit (seq, at_unix, by_name, action, service) VALUES (-3, -5, 'op', 'exclude', NULL), "
        "(1, 10, 'op', 'exclude', 'kbf'), (2, 11, 'op', 'power_action', NULL), (3, 12, 'op', 'console_denied', NULL), "
        "(4, 13, 'op', 'halt', 'web')",
    )
    var read = raw(session, Part.OPS)
    assert_equal(len(read.ring), 3)
    assert_equal(read.ring[0].seq, 0)
    assert_equal(read.ring[1].seq, 1)
    assert_equal(read.ring[2].seq, 4)
    assert_equal(read.ring[1].service.value(), "kbf")
    assert_false(Bool(read.ring[0].service))
    assert_equal(len(read.facts), 0)
    var rows = session.query("SELECT seq, at_unix, by_name, action, service, node_id, reason, host_group, api_token FROM audit WHERE seq = -3", List[PgValue]())
    var line = logged_of(rows, 0)
    assert_equal(line.entry.seq, 0)
    assert_equal(line.at_unix.value(), 0)
    assert_equal(line.entry.by, "op")
    var bad = List[PgValue]()
    var wrong = session.query("SELECT 'x'::text, 1::bigint, 'op'::text, 'a'::text, NULL::text, NULL::text, NULL::text, NULL::text, NULL::text", bad^)
    var refused = False
    try:
        _ = logged_of(wrong, 0)
    except fail:
        refused = True
    assert_true(refused)
    session.close()


# Proves: the version of each part is read as a map, a part with no row of `state_versions` has none, and `stale_parts` names
# the parts whose version is not the copy's: one that moved on, and one the copy has forgotten; a session that cannot read the
# versions says none are stale.
# Catches: a stale part missed after another coordinator's commit, and a read that fails turned into a refusal.
def test_the_parts_whose_versions_moved_on_are_stale(server: TestServer) raises:
    var session = _session(server, "pt_stale")
    _ = _fill(server, "pt_stale", session)
    var held = versions(session)
    assert_equal(held.get(Part.DESIRED).value(), 7)
    assert_equal(String(held), "{Part::desired: 7, Part::ops: 8, Part::accounts: 9, Part::layout: 10, Part::verdicts: 11}")
    var known = Known.of(held^)
    assert_equal(len(stale_parts(session, known)), 0)
    server.execute("pt_stale", "UPDATE state_versions SET version = version + 1 WHERE part = 'ops'")
    var stale = stale_parts(session, known)
    assert_equal(len(stale), 1)
    assert_true(stale[0] == Part.OPS)
    known.forget(Part.LAYOUT)
    assert_equal(len(stale_parts(session, known)), 2)
    server.execute("pt_stale", "DELETE FROM state_versions WHERE part = 'verdicts'")
    var without = versions(session)
    assert_false(Bool(without.get(Part.VERDICTS)))
    assert_equal(len(stale_parts(session, known)), 3)
    _end_session(server, "pt_stale", session)
    assert_equal(len(stale_parts(session, known)), 0)
    session.close()


struct _Cell(Movable):
    """The session of another coordinator, the statement it commits when a reload reaches the point between the reads, and
    how many times it did."""

    var other: Session
    var sql: String
    var ran: Int
    var failed: Bool

    def __init__(out self, var other: Session, sql: String):
        self.other = other^
        self.sql = sql.copy()
        self.ran = 0
        self.failed = False


struct _Commit(Between, Movable):
    """What a reload runs between the read of a part's version and the read of its rows: another session's commit."""

    var cell: ArcPointer[_Cell]

    def __init__(out self, var cell: ArcPointer[_Cell]):
        self.cell = cell^

    def run(mut self):
        self.cell[].ran += 1
        try:
            self.cell[].other.batch(self.cell[].sql)
        except:
            self.cell[].failed = True


# Proves: a part is read again with its version in one snapshot, the version first: a commit of another session between the two
# reads changes neither the rows nor the version the copy is labelled with (the rows are the older version's, and so is the
# label), so the copy is found older than the database at its next read; a part whose version is the copy's is not read and
# nothing runs between.
# Catches: rows read after a commit and labelled with the version before it (or the other way round), which would leave a copy
# that never reads the part again until the next change of it.
def test_a_part_is_read_again_in_one_snapshot_with_its_version_first(server: TestServer) raises:
    var session = _session(server, "pt_snap")
    var fixture = _fill(server, "pt_snap", session)
    var other = _dial(server, "pt_snap").connect(StatementCount(), False)
    var cell = ArcPointer[_Cell](
        _Cell(
            other^,
            "UPDATE state_versions SET version = version + 1 WHERE part = 'accounts'; DELETE FROM api_tokens",
        )
    )
    var first = reread(session, Part.ACCOUNTS, Optional[Int64](), _Commit(cell.copy()))
    assert_equal(cell[].ran, 1)
    assert_false(cell[].failed)
    var read = first.take()
    assert_equal(read.version, 9)
    assert_true(read.raw.fresh().accounts.value() == fixture.accounts)

    # The copy is labelled 9; the database holds 10 and no token.
    var next = reread(session, Part.ACCOUNTS, Optional[Int64](9), NoBetween())
    var again = next.take()
    assert_equal(again.version, 10)
    assert_equal(len(again.raw.fresh().accounts.value().tokens()), 0)
    # A copy at 10 reads nothing, and nothing runs between.
    var none = reread(session, Part.ACCOUNTS, Optional[Int64](10), _Commit(cell.copy()))
    assert_false(Bool(none))
    assert_equal(cell[].ran, 1)
    session.close()


struct _Killer(Between, Movable):
    """What a reload runs between its reads: the end of the reading session's server process."""

    var cell: ArcPointer[_Cell]

    def __init__(out self, var cell: ArcPointer[_Cell]):
        self.cell = cell^

    def run(mut self):
        try:
            self.cell[].other.batch(self.cell[].sql)
        except:
            self.cell[].failed = True


struct _Twice(SnapshotRead, Movable):
    """A read that runs a statement the server refuses."""

    var sql: String

    def __init__(out self, sql: String):
        self.sql = sql.copy()

    def run(mut self, mut session: Session) raises Fail:
        _ = session.query(self.sql, List[PgValue]())


# Proves: a read that fails in its snapshot is rolled back and the session stays (the next read of the same session works), and
# one whose session the server ends in the middle fails with the statement's error, not the rollback's, with the session closed.
# Catches: a failed read that leaves a transaction open on a session the store keeps, and a rollback's failure that hides the
# read's.
def test_a_read_that_fails_is_rolled_back(server: TestServer) raises:
    var session = _session(server, "pt_roll")
    var failed = String()
    var closed = True
    var body = _Twice("SELECT * FROM no_such_table")
    try:
        in_snapshot(session, body)
    except fail:
        failed = String(fail)
        closed = fail.closed
    assert_true(failed.startswith("ERROR: relation \"no_such_table\" does not exist"))
    assert_false(closed)
    assert_equal(int8_at(session.query_one("SELECT 1::bigint", List[PgValue]()), 0, 0), 1)

    var other = _dial(server, "pt_roll").connect(StatementCount(), False)
    var cell = ArcPointer[_Cell](_Cell(other^, "SELECT pg_terminate_backend(" + String(session.backend_pid()) + ")"))
    var ended = String()
    try:
        _ = reread(session, Part.ACCOUNTS, Optional[Int64](), _Killer(cell.copy()))
    except fail:
        ended = String(fail)
    assert_true(ended.byte_length() > 0)
    var usable = True
    try:
        _ = session.query_one("SELECT 1::bigint", List[PgValue]())
    except again:
        usable = False
    assert_false(usable)
    assert_false(cell[].failed)


# Proves: a row a part's reader refuses fails the load with the part's own error (the desired state's, the operations state's,
# the accounts', the layout's, the verdicts'), and the error is not kept as a read: the version of the copy is not recorded by a
# reload that fails.
# Catches: a part that reads what this build refuses, and a reload that records the version of a part it could not read.
def test_a_row_a_reader_refuses_fails_the_part_that_holds_it(server: TestServer) raises:
    var session = _session(server, "pt_bad")
    var bad = List[String]()
    bad.append(
        "INSERT INTO desired (service, version, max_updating, min_up) VALUES ('kbf', 'not a version', "
        '\'{"frontend":1,"storage":1,"daemon":2,"mac-daemon":2}\', \'{"storage":0,"frontend":0}\')'
    )
    bad.append("INSERT INTO rollouts (service, version, entered) VALUES ('kbf', 'not a version', 1)")
    bad.append("INSERT INTO users (name, record) VALUES ('bob', '{}')")
    bad.append("INSERT INTO lab_racks (id, record) VALUES ('rack-1', '{\"row\": 5}')")
    bad.append("INSERT INTO verdict_standing (service, node_id, report) VALUES ('kbf', 's1', '{}')")
    var kinds = List[UInt8]()
    kinds.append(BackendError.DESIRED)
    kinds.append(BackendError.OPS)
    kinds.append(BackendError.ACCOUNTS)
    kinds.append(BackendError.LAYOUT)
    kinds.append(BackendError.VERDICTS)
    var known = Known()
    for i in range(5):
        server.execute("pt_bad", bad[i])
        var part = Part(i)
        var refused = False
        try:
            _ = reload_part(session, known, part, NoBetween())
        except e:
            refused = True
            assert_equal(e.kind, kinds[i])
            assert_true(String(e).byte_length() > 0)
            if i == 2:
                assert_true(String(e).startswith("database:accounts: the record bob: "))
            if i == 3:
                assert_true(
                    String(e).startswith(
                        "database:lab_layout: the record rack-1: invalid type: integer `5`, expected a string"
                    )
                )
        assert_true(refused)
        assert_false(Bool(known.get(part)))
        var loading_refused = False
        try:
            _ = load(session, 0)
        except e:
            loading_refused = True
        assert_true(loading_refused)
    session.close()


# Proves: a reload of a part answers the part and records its version when the copy's is not the database's, and answers
# nothing when it is; a reload the database cannot answer is refused as a store failure naming the place `database:database`
# with the client's words, and a copy left as it was.
# Catches: a reload that answers a part the copy already holds, and one that records a version it did not read.
def test_a_reload_answers_the_part_and_remembers_its_version(server: TestServer) raises:
    var session = _session(server, "pt_reload")
    var fixture = _fill(server, "pt_reload", session)
    var known = Known()
    var fresh = reload_part(session, known, Part.VERDICTS, NoBetween())
    assert_true(fresh.verdicts.value() == fixture.verdicts)
    assert_false(Bool(fresh.desired))
    assert_equal(known.get(Part.VERDICTS).value(), 11)
    var held = reload_part(session, known, Part.VERDICTS, NoBetween())
    assert_false(Bool(held.verdicts))
    var ops = reload_part(session, known, Part.OPS, NoBetween())
    assert_true(ops.ops.value().state == fixture.ops)
    assert_equal(len(ops.ops.value().facts), 0)
    var desired = reload_part(session, known, Part.DESIRED, NoBetween())
    assert_equal(len(desired.desired.value().seqs), 3)
    var layout = reload_part(session, known, Part.LAYOUT, NoBetween())
    assert_true(layout.layout.value() == fixture.layout)

    _end_session(server, "pt_reload", session)
    var why = String()
    known.forget(Part.ACCOUNTS)
    try:
        _ = reload_part(session, known, Part.ACCOUNTS, NoBetween())
    except e:
        why = String(e)
        assert_true(e.kind == BackendError.OPS)
    assert_true(why.startswith("database:database: "))
    assert_false(Bool(known.get(Part.ACCOUNTS)))
    assert_equal(String(unwritten("the wire is gone")), "database:database: the wire is gone")


# Proves: a load in the snapshot of a transaction the session is already in (an export's) reads the same state as a load; a
# load whose time is more than the database holds is refused as the desired state's store failure; a load the database cannot
# answer is refused as a store failure naming `database:database`, in either form, and leaves the session usable after a
# rollback.
# Catches: a load that opens its own transaction inside another's, and a time wrapped to a negative one.
def test_a_load_in_the_open_snapshot_reads_the_same_state(server: TestServer) raises:
    var session = _session(server, "pt_here")
    var fixture = _fill(server, "pt_here", session)
    session.batch("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
    var here = load_here(session, 1000)
    session.batch("COMMIT")
    var there = load(session, 1000)
    assert_true(here == there.loaded)
    assert_true(here.accounts == fixture.accounts)

    var huge = String()
    try:
        _ = load(session, UInt64.MAX)
    except e:
        huge = String(e)
        assert_true(e.kind == BackendError.DESIRED)
    assert_equal(huge, "database:counter: 18446744073709551615 is above the largest counter the database keeps")
    var huge_here = String()
    try:
        _ = load_here(session, UInt64.MAX)
    except e:
        huge_here = String(e)
    assert_equal(huge_here, huge)

    server.execute("pt_here", "ALTER TABLE spent_tokens RENAME TO spent_gone")
    var missing = String()
    try:
        _ = load(session, 0)
    except e:
        missing = String(e)
    assert_true(missing.startswith("database:database: ERROR: relation \"spent_tokens\" does not exist"))
    session.batch("BEGIN")
    var missing_here = String()
    try:
        _ = load_here(session, 0)
    except e:
        missing_here = String(e)
    session.batch("ROLLBACK")
    assert_equal(missing_here, missing)
    server.execute("pt_here", "ALTER TABLE spent_gone RENAME TO spent_tokens")
    assert_true(load(session, 0).loaded == there.loaded)
    session.close()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_each_part_names_its_tables_and_the_known_versions_are_shared()
    test_a_load_reads_every_part_with_its_version(server)
    test_the_ring_leaves_the_console_out_and_reads_a_line_whole(server)
    test_the_parts_whose_versions_moved_on_are_stale(server)
    test_a_part_is_read_again_in_one_snapshot_with_its_version_first(server)
    test_a_read_that_fails_is_rolled_back(server)
    test_a_row_a_reader_refuses_fails_the_part_that_holds_it(server)
    test_a_reload_answers_the_part_and_remembers_its_version(server)
    test_a_load_in_the_open_snapshot_reads_the_same_state(server)
    server.stop()
