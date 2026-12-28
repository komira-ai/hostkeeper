# =============================================================================
# test_pg_rows_desired.mojo -- the rows of the desired state and its parts written to the migrated tables and read back.
# =============================================================================
#
# Not in the Rust tests of state.rs, groups.rs, accounts.rs, layout.rs, releases.rs and repositories.rs (which cut and read
# rows without a server); the Rust conformance suite runs the same state through a real server. This is the part of it that
# needs rows and a session alone: each part's rows are written with the statements of `rows.mojo` (`changes`, whose order
# keeps a row a later table refers to after it) into a copy of the database the shipped migrations make, read back with
# `Table.rows_of`, and read as the part. It checks what test_state_desired.mojo and its neighbours cannot: that every
# table's columns, types and constraints (the foreign keys between the desired state's tables, a group's marks and the
# group) accept what the row modules write and give it back unchanged, and that a state taken away leaves no row.
# One server serves the file; each test has a database of its own, a copy of the migrated one.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from db_postgres.wire.pg_types import PgValue

from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.accounts import Accounts, ApiToken, User
from hostkeeper_coordinator_store.desired import Desired, Held
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.groups_marks import GroupMarks, GroupsMarks
from hostkeeper_coordinator_store.host_groups import GroupDesired, HostGroup, HostGroups
from hostkeeper_coordinator_store.layout import Layout, Record, Records
from hostkeeper_coordinator_store.migrate import apply, checked, shipped
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy
from hostkeeper_coordinator_store.registry import Digest, Registry
from hostkeeper_coordinator_store.releases import Release
from hostkeeper_coordinator_store.repositories import Kept, Registry as RepositoryRegistry
from hostkeeper_coordinator_store.role_limits import RoleLimits
from hostkeeper_coordinator_store.rows import Rows, Table, Tables, Val, changes, rows_in
from hostkeeper_coordinator_store.rows_groups_ops import MARKS_TABLES, insert_marks, marks_of
from hostkeeper_coordinator_store.rows_small import (
    ACCOUNTS_TABLES,
    LAYOUT_TABLES,
    accounts_of,
    accounts_rows,
    layout_of,
    layout_rows,
)
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount
from hostkeeper_coordinator_store.state_desired import (
    DESIRED_TABLES,
    VERDICTS_TABLES,
    desired_of,
    desired_rows,
    verdicts_of,
    verdicts_rows,
)
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld
from hostkeeper_coordinator_store.write_record import Replaced, WriteId, WriteRecord
from hostkeeper_release.keyring import keyring_keys
from hostkeeper_proto.release import Repository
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


def _read(mut session: Session, tables: List[Table]) raises -> Tables:
    """The rows of every table of `tables`, as a load reads them."""
    var out = Tables()
    for table in tables:
        var answer = session.query(table.select(), List[PgValue]())
        _ = out.insert(table.name, table.rows_of(answer))
    return out^


def _keyring(seed: UInt8) -> List[UInt8]:
    var out = List[UInt8]()
    out.append(0xC6)
    out.append(14)
    out.append(4)
    out.append(0)
    out.append(0)
    out.append(0)
    out.append(1)
    out.append(22)
    for _ in range(8):
        out.append(seed)
    return out^


def _repositories() raises -> RepositoryRegistry:
    """The registry at generation 2 holding `komira`, put at generation 2."""
    var keyring = _keyring(1)
    var fingerprints = List[String]()
    fingerprints.append(keyring_keys(keyring)[0].fingerprint)
    var suites = List[String]()
    suites.append("testing")
    suites.append("stable")
    var components = List[String]()
    components.append("main")
    var repository = Repository(
        "komira",
        "apt",
        "https://packages.example.com/apt",
        suites^,
        components^,
        fingerprints^,
        keyring^,
        "",
        "",
        List[UInt8](),
        "",
    )
    var entries = OrderedMap[Kept]()
    _ = entries.insert("komira", Kept(repository^, 2))
    return RepositoryRegistry.new(2, entries^)


def _groups() raises -> HostGroups:
    var desired = OrderedMap[GroupDesired]()
    _ = desired.insert(
        "tierstore",
        GroupDesired(Version.parse("2.4.0"), 2, Optional[String]("ci-run-7"), Optional[Version](Version.parse("2.3.0"))),
    )
    var packages = List[String]()
    packages.append("tierstore")
    packages.append("hostkeeper")
    var policy = Policy()
    policy.bake_beats = 3
    var groups = OrderedMap[HostGroup]()
    _ = groups.insert("web", HostGroup(packages^, policy^, 3, "alice", 1800000000, desired^))
    return HostGroups(groups^)


def _targets() raises -> String:
    return '{"linux-x86_64":{"entries":[{"installer":"deb","locations":[{"store":"github","locator":"o/kbf/v1/kbf.deb"}]}]}}'


def _state() raises -> Held:
    """A desired state with every part: two services (one with a release index), a write record, a release, a registry of
    repositories and a host group."""
    var held = Held()
    held.insert(
        "kbf",
        Desired.parse('{"version":"1.0","min_up":{"storage":1,"frontend":0}}'),
        Registry.read(parse_document('{"1.0":"' + _rep("a", 64) + '"}')),
    )
    held.insert(
        "indexed",
        Desired.parse(
            '{"version":"2.0","min_up":{"storage":0,"frontend":0},"release_index":{"digest":"' + _rep("ab", 32)
            + '","packages":{"linux-x86_64":"' + _rep("cd", 32) + '"}}}'
        ),
        Registry(),
    )
    _ = held.records.insert(
        "kbf",
        WriteRecord(4, Optional[Replaced](Replaced(Version.parse("0.9"), RoleLimits())), Optional[WriteId](WriteId.parse("ci-run-9"))),
    )
    var book = OrderedMap[Release]()
    _ = book.insert("1.0", Release.new(parse_document(_targets()), Optional[Digest](Digest.parse(_rep("9", 64)))))
    _ = held.releases.insert("kbf", book^)
    held.repositories = _repositories()
    held.host_groups = _groups()
    return held^


# Proves the rows of a desired state with every part are written to the tables of migrations 0001 to 0008 by the statements
# of `rows.mojo` and read back as the same rows and the same state, a row rewritten changes, and the state taken away leaves
# no row in any of its tables.
# Catches a column a table does not take as written, a foreign key the write order breaks, and a delete that leaves a row.
def test_a_desired_state_is_written_to_its_tables_and_read_back(server: TestServer) raises:
    var session = _session(server, "pgd_state")
    var held = _state()
    var tables = desired_rows(held)
    _write(session, DESIRED_TABLES(), Tables(), tables)
    var read = _read(session, DESIRED_TABLES())
    assert_true(read == tables)
    assert_true(desired_of(read) == held)

    var changed = _state()
    _ = changed.records.insert("kbf", WriteRecord(5, Optional[Replaced](), Optional[WriteId]()))
    var after = desired_rows(changed)
    _write(session, DESIRED_TABLES(), tables, after)
    var read_again = _read(session, DESIRED_TABLES())
    assert_true(read_again == after)
    assert_true(desired_of(read_again) == changed)

    var none = desired_rows(Held())
    _write(session, DESIRED_TABLES(), after, none)
    var read_none = _read(session, DESIRED_TABLES())
    for table in DESIRED_TABLES():
        assert_equal(len(rows_in(read_none, table.name)), 0)
    session.close()


# Proves the verdicts' rows are written to `verdict_standing` and `verdict_counted` and read back as the same rows and the
# same verdicts, the counted ones in their order.
# Catches a report the table does not keep as written, and counted verdicts that come back reordered.
def test_the_verdicts_are_written_to_their_tables_and_read_back(server: TestServer) raises:
    var session = _session(server, "pgd_verdicts")
    var report = '{"target":"2.0","outcome":"failed","phase":"boot","reason":"x"}'
    var held = VerdictsHeld.from_json(
        parse_document(
            '{"services":{"kbf":{"standing":{"s1":' + report + '},"counted":[{"node_id":"s2","report":' + report
            + '},{"node_id":"s1","report":' + report + '}]},"only-counted":{"counted":[{"node_id":"s3","report":'
            + report + "}]}}}"
        )
    )
    var tables = verdicts_rows(held)
    _write(session, VERDICTS_TABLES(), Tables(), tables)
    var read = _read(session, VERDICTS_TABLES())
    assert_true(read == tables)
    assert_true(verdicts_of(read) == held)
    _write(session, VERDICTS_TABLES(), tables, verdicts_rows(VerdictsHeld()))
    var read_none = _read(session, VERDICTS_TABLES())
    for table in VERDICTS_TABLES():
        assert_equal(len(rows_in(read_none, table.name)), 0)
    session.close()


def _user(name: String) -> User:
    var u = User()
    u.hash = String(HASH)
    u.enabled = True
    u.created_by = "coordinator"
    u.created_at = 1800000000
    u.name = name.copy()
    return u^


def _accounts() raises -> Accounts:
    var users = OrderedMap[User]()
    _ = users.insert("zed", _user("zed"))
    _ = users.insert("ana", _user("ana"))
    var token = ApiToken()
    token.name = "ci-ops"
    token.sha256 = _rep("a", 64)
    token.owner = "zed"
    token.created_by = "zed"
    token.created_at = 1800000100
    var tokens = OrderedMap[ApiToken]()
    _ = tokens.insert("ci-ops", token^)
    return Accounts.new(users^, tokens^)


def _record(key: String, text: String) raises -> Record:
    return Record(key, parse_document(text))


def _layout() raises -> Layout:
    var devices = List[Record]()
    devices.append(_record("net.1", '{"name":"bmc-switch","role":"bmc"}'))
    var sleds = List[Record]()
    sleds.append(_record("sled-1", '{"rack":"rack-1","u":5,"height_u":3,"label":"Studios","slots":4}'))
    var items = List[Record]()
    items.append(_record("host:node-1", '{"sled":"sled-1","slot":1}'))
    var rows = List[Record]()
    rows.append(_record("row-1", '{"number":1}'))
    var racks = List[Record]()
    racks.append(_record("rack-1", '{"row":"row-1","number":1,"height_u":10}'))
    return Layout.of_records("layout", "Lab", rows^, racks^, List[Record](), Records(devices^, sleds^, items^))


# Proves the accounts' rows (a user and a token per row, by name) and the layout's (the cluster's name, a row, a rack, a
# device, a sled and a subject on it) are written to their tables and read back as the same rows and the same values.
# Catches a record the `jsonb` column changes on the way, and a layout table written before the one it refers to.
def test_the_accounts_and_the_layout_are_written_to_their_tables_and_read_back(server: TestServer) raises:
    var session = _session(server, "pgd_small")
    var accounts = _accounts()
    var account_rows = accounts_rows(accounts)
    _write(session, ACCOUNTS_TABLES(), Tables(), account_rows)
    var read = _read(session, ACCOUNTS_TABLES())
    assert_true(read == account_rows)
    assert_true(accounts_of(read) == accounts)
    var layout = _layout()
    var lab = layout_rows(layout)
    _write(session, LAYOUT_TABLES(), Tables(), lab)
    var read_lab = _read(session, LAYOUT_TABLES())
    assert_true(read_lab == lab)
    assert_true(layout_of(read_lab) == layout)
    _write(session, LAYOUT_TABLES(), lab, layout_rows(Layout()))
    var gone = _read(session, LAYOUT_TABLES())
    for table in LAYOUT_TABLES():
        assert_equal(len(rows_in(gone, table.name)), 0)
    session.close()


# Proves the marks of a group's packages are written to the four tables of migration 0008 beside the group they hang from
# and read back as the same rows and the same marks, a pair at its default having no row.
# Catches a halt, a force or a plan position the tables do not keep as written, and a row that refers to a group not written.
def test_the_marks_of_a_group_are_written_to_their_tables_and_read_back(server: TestServer) raises:
    var session = _session(server, "pgd_marks")
    var held = Held()
    held.host_groups = _groups()
    _write(session, DESIRED_TABLES(), Tables(), desired_rows(held))
    var marks = GroupsMarks()
    var web = OrderedMap[GroupMarks]()
    var one = GroupMarks()
    one.min_version = Optional[Version](Version.parse("2.0.0"))
    one.last_good = Optional[Version](Version.parse("2.3.0"))
    one.halt_generation = 2
    one.force_generation = 1
    one.rollout.version = Optional[Version](Version.parse("2.4.0"))
    one.rollout.entered = 2
    _ = one.rollout.done.insert("web-01")
    _ = web.insert("tierstore", one^)
    _ = web.insert("hostkeeper", GroupMarks())
    _ = marks.groups.insert("web", web^)
    var tables = Tables()
    insert_marks(marks, tables)
    _write(session, MARKS_TABLES(), Tables(), tables)
    var read = _read(session, MARKS_TABLES())
    assert_true(read == tables)
    assert_true(marks_of(read) == marks.without_defaults())
    session.close()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_a_desired_state_is_written_to_its_tables_and_read_back(server)
    test_the_verdicts_are_written_to_their_tables_and_read_back(server)
    test_the_accounts_and_the_layout_are_written_to_their_tables_and_read_back(server)
    test_the_marks_of_a_group_are_written_to_their_tables_and_read_back(server)
    server.stop()
