# =============================================================================
# test_pg_accounts_layout.mojo -- the operator's users and API tokens and the lab's layout over the Postgres store: the
# rows a commit writes, how a start reads them back, what a start refuses, what a commit of unknown outcome gives back to
# memory, and the release before this one on a database this release migrated.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/accounts.rs (`the_accounts_are_a_row_per_user_and_per_token_
# and_a_restart_reads_them_back`, `a_commit_writes_only_the_rows_that_changed`, `the_tables_refuse_what_the_accounts_cannot_
# hold`, `a_row_that_does_not_read_stops_the_start_naming_the_record`, `an_account_store_takes_a_landed_change_and_leaves_
# what_it_had_no_part_in`, `the_release_before_starts_on_a_database_with_0010_and_this_one_on_its`, `an_account_store_over_
# postgres_commits_through_the_database`) and layout.rs (`a_commit_writes_a_row_for_each_item_and_a_load_reads_them_back`,
# `the_placements_of_the_release_before_become_sleds_when_migration_0017_runs`, `the_tables_refuse_a_bad_key`,
# `a_load_refuses_sled_rows_that_break_a_rule`, `a_layout_store_takes_a_landed_change_and_leaves_what_it_had_no_part_in`).
#
# Differences from the Rust tests:
# - `AccountStore` and `LayoutStore` are not part of this package: what they do with a landing is `accounts_over` and
#   `layout_over` (landing.mojo), which the two landing tests call, and the change a store makes is a commit of the store
#   with the accounts or the layout the test builds (the edits of `with_user_edited`, `without_token`, `without_user`,
#   `without_placement` and `with_name` are made by building the state they give).
# - The Rust `an_account_store_over_postgres_commits_through_the_database` is the commit of the accounts through the Postgres
#   store: a commit the database refuses is refused, and what the database holds is as it was.
# - The load of the release before (`state::desired_of` over the first tables) is `parts.load` over a session.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store._json import JsonError, parse_document
from hostkeeper_coordinator_store.accounts import Accounts, ApiToken, User
from hostkeeper_coordinator_store.commit import Commit, Landing, Owned, Pair
from hostkeeper_coordinator_store.conformance_data import rich_accounts, rich_layout
from hostkeeper_coordinator_store.database_error import DatabaseError
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.landing import accounts_over, layout_over
from hostkeeper_coordinator_store.layout import Layout, Record, Records
from hostkeeper_coordinator_store.layout_device import Device
from hostkeeper_coordinator_store.layout_sled import Sled, SledItem
from hostkeeper_coordinator_store.layout_types import Rack, Row
from hostkeeper_coordinator_store.migrate import Retry, Shipped, apply, checked, shipped
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.parts import load
from hostkeeper_coordinator_store.postgres import Postgres, Started, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount

comptime ID = "00000000-0000-0000-0000-000000000001"

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime NEWEST = 35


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


def _dial(server: TestServer, db: String) raises -> Dial:
    return Dial.of(_dsn(server, db), TIMEOUTS)


def _options() -> Options:
    return Options(
        4, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", 30_000, Timing.of(30, 30)
    )


def _template(server: TestServer) raises:
    """The database `tpl` with every migration applied, which each test copies."""
    server.create_database("tpl")
    var runner = MigrateSession(_dial(server, "tpl").connect(StatementCount(), False))
    _ = apply(runner, checked(shipped()))


def _clone(server: TestServer, db: String) raises:
    """The database `db`, a copy of the migrated template, with the store's schema first on its search path."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _bare(server: TestServer, db: String) raises:
    """The database `db` with nothing in it, as the release before's runner finds a new one."""
    server.create_database(db)
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _start(server: TestServer, db: String, holder: String) raises -> Started[SettableClock]:
    """The store opened on `db`, as a start opens it."""
    return open_store(_dsn(server, db), _options(), holder, AT, SettableClock(SPENT_NOW))


def _fresh(server: TestServer, db: String, holder: String = "coordinator") raises -> Started[SettableClock]:
    """A copy of the template named `db`, and the store opened on it."""
    _clone(server, db)
    return _start(server, db, holder)


def _start_error(server: TestServer, db: String, holder: String) raises -> DatabaseError:
    """The refusal of a start on `db`."""
    var error = Optional[DatabaseError]()
    var dsn = _dsn(server, db)
    try:
        _ = open_store(dsn, _options(), holder, AT, SettableClock(SPENT_NOW))
    except e:
        error = Optional[DatabaseError](e^)
    if not error:
        raise Error("the start of " + holder + " was not refused")
    return error.take()


def _prefix(count: Int) -> List[Shipped]:
    """The first `count` migrations: the set of a release that ships no more."""
    var all = shipped()
    var out = List[Shipped]()
    for i in range(count):
        out.append(all[i].copy())
    return out^


def _joined(values: List[String]) -> String:
    var out = String()
    for i in range(len(values)):
        if i > 0:
            out += ","
        out += values[i]
    return out^


def _col(server: TestServer, db: String, sql: String) raises -> String:
    """The first column of every row `sql` answers, comma separated."""
    return _joined(server.column(db, sql))


def _one(server: TestServer, db: String, sql: String) raises -> String:
    return server.column(db, sql)[0]


def _range(first: Int, last: Int) -> String:
    var out = String()
    for n in range(first, last + 1):
        if n > first:
            out += ","
        out += String(n)
    return out^


def _versions(server: TestServer, db: String) raises -> String:
    return _col(server, db, "SELECT version::text FROM hostkeeper.schema_version ORDER BY schema_version.version")


def _refuses(server: TestServer, db: String, sql: String) raises -> Bool:
    """Whether the server refuses `sql`."""
    try:
        server.execute(db, sql)
    except:
        return True
    return False


def _ran(runner_set: List[Int]) -> String:
    var out = String()
    for i in range(len(runner_set)):
        if i > 0:
            out += ","
        out += String(runner_set[i])
    return out^


def _names(server: TestServer, db: String, table: String, column: String = "name") raises -> String:
    return _col(server, db, "SELECT " + column + " FROM hostkeeper." + table + " ORDER BY " + column)


def _commit_accounts(store: Postgres[SettableClock], before: Accounts, after: Accounts) raises:
    var change = Commit()
    change.accounts = Optional[Pair[Accounts]](Pair[Accounts](before.copy(), after.copy()))
    store.commit(change)


def _rebuilt(
    held: Accounts, edited: String, last_login: UInt64, drop_user: String, drop_token: String
) raises -> Accounts:
    """`held` with the last sign-in of the user `edited` set, the user `drop_user` and the token `drop_token` gone."""
    var users = OrderedMap[User]()
    for user in held.users():
        if user.name == drop_user:
            continue
        var kept = user.copy()
        if kept.name == edited:
            kept.last_login_at = Optional[UInt64](last_login)
        var name = kept.name.copy()
        _ = users.insert(name, kept^)
    var tokens = OrderedMap[ApiToken]()
    for token in held.tokens():
        if token.name == drop_token:
            continue
        _ = tokens.insert(token.name, token.copy())
    return Accounts.new(users^, tokens^)


def _has_member(text: String, name: String) raises -> Bool:
    var doc = parse_document(text)
    for i in range(doc.num_members()):
        if doc.key_at(i) == name:
            return True
    return False


def _landed(var change: Commit, landed: Bool) -> Landing:
    return Landing(String(ID), landed, Optional[Owned](Owned(change^)))


# Proves: the accounts committed are one row of `users` per user and one of `api_tokens` per token, keyed by name, whose
# `record` is the JSON the accounts file holds for it without the name; a database that holds none has neither; and a start on
# the database gives the accounts back whole.
# Catches: a password hash or a digest written anywhere but its own row, a name kept inside the record, or a user that a
# restart forgets.
def test_the_accounts_are_a_row_per_user_and_per_token_and_a_restart_reads_them_back(server: TestServer) raises:
    var started = _fresh(server, "acc_rows", "coordinator")
    assert_true(started.loaded.accounts == Accounts())
    assert_equal(_names(server, "acc_rows", "users"), "")
    var held = rich_accounts()
    _commit_accounts(started.store, Accounts(), held)
    assert_equal(_names(server, "acc_rows", "users"), "alice,zed")
    assert_equal(_names(server, "acc_rows", "api_tokens"), "backup,ci-ops")
    var stored = _one(server, "acc_rows", "SELECT record::text FROM hostkeeper.users WHERE name = 'zed'")
    var read = User.from_json(parse_document(stored))
    read.name = "zed"
    assert_true(read == held.user("zed").value())
    assert_false(_has_member(stored, "name"))
    started.store.stop()
    var again = _start(server, "acc_rows", "again")
    assert_true(again.loaded.accounts == held)
    again.store.stop()


# Proves: a commit writes only the rows that differ: a user changed leaves the other user's row and the tokens' rows as they
# were (a mark put into each by hand is still there), a token revoked deletes its row, and a user deleted deletes its row.
# Catches: a commit that rewrites every credential at every change.
def test_a_commit_writes_only_the_rows_that_changed_in_the_accounts(server: TestServer) raises:
    var started = _fresh(server, "acc_changed", "coordinator")
    var held = rich_accounts()
    _commit_accounts(started.store, Accounts(), held)
    server.execute("acc_changed", "UPDATE users SET record = jsonb_set(record, '{mark}', '1')")
    server.execute("acc_changed", "UPDATE api_tokens SET record = jsonb_set(record, '{mark}', '1')")
    var changed = _rebuilt(held, "zed", 1_800_009_999, "", "")
    _commit_accounts(started.store, held, changed)
    assert_equal(
        _col(
            server,
            "acc_changed",
            "SELECT name || ':' || CASE WHEN record ? 'mark' THEN 't' ELSE 'f' END FROM users ORDER BY name",
        ),
        "alice:t,zed:f",
    )
    assert_equal(
        _col(server, "acc_changed", "SELECT CASE WHEN record ? 'mark' THEN 't' ELSE 'f' END FROM api_tokens"), "t,t"
    )
    var revoked = _rebuilt(changed, "", 0, "", "ci-ops")
    _commit_accounts(started.store, changed, revoked)
    assert_equal(_names(server, "acc_changed", "api_tokens"), "backup")
    var deleted = _rebuilt(revoked, "", 0, "alice", "")
    _commit_accounts(started.store, revoked, deleted)
    assert_equal(_names(server, "acc_changed", "users"), "zed")
    started.store.stop()
    var again = _start(server, "acc_changed", "again")
    var zed = again.loaded.accounts.user("zed")
    assert_true(Bool(zed))
    assert_true(zed.value().last_login_at.value() == 1_800_009_999)
    assert_false(Bool(again.loaded.accounts.user("alice")))
    again.store.stop()


# Proves: the tables refuse a name that is not 1 to 32 bytes of `a-z`, `0-9` and `-`, and a record that is not JSON.
# Catches: a name written by hand that the file's reader would refuse, so the two stores would disagree about who exists.
def test_the_tables_refuse_what_the_accounts_cannot_hold(server: TestServer) raises:
    var started = _fresh(server, "acc_checks", "coordinator")
    var bad = List[String]()
    bad.append("INSERT INTO users (name, record) VALUES ('Alice', '{}')")
    bad.append("INSERT INTO users (name, record) VALUES ('', '{}')")
    bad.append("INSERT INTO api_tokens (name, record) VALUES ('ci_ops', '{}')")
    bad.append("INSERT INTO api_tokens (name, record) VALUES ('a-name-of-more-than-thirty-two-bytes', '{}')")
    bad.append("INSERT INTO users (name, record) VALUES ('alice', NULL)")
    for sql in bad:
        assert_true(_refuses(server, "acc_checks", sql), sql)
    server.execute("acc_checks", "INSERT INTO users (name, record) VALUES ('alice', '{}')")
    started.store.stop()


# Proves: a row whose record does not read, a name the accounts refuse, and a token that shares a user's name each stop the
# start, with the text that names the table and the record.
# Catches: a start that serves accounts it cannot read, or an error that does not say which row.
def test_a_row_that_does_not_read_stops_the_start_naming_the_record(server: TestServer) raises:
    var first = _fresh(server, "acc_unread", "first")
    first.store.stop()
    server.execute("acc_unread", 'INSERT INTO users (name, record) VALUES (\'alice\', \'{"hash": "x"}\')')
    var refused = _start_error(server, "acc_unread", "second")
    assert_true(refused.kind == DatabaseError.LOAD)
    assert_equal(
        String(refused),
        (
            "database:accounts: the record alice: missing field `enabled`; the coordinator does not guess which users and"
            " tokens exist, so fix or remove the file to start"
        ),
    )
    server.execute("acc_unread", "DELETE FROM users")
    var record = (
        '{"hash": "$argon2id$v=19$m=1,t=1,p=1$c2FsdA$aGFzaA", "enabled": true, "created_by": "x", "created_at": 1}'
    )
    var digest = String()
    for _ in range(64):
        digest += "a"
    var token = '{"sha256": "' + digest + '", "created_by": "x", "created_at": 1}'
    server.execute(
        "acc_unread",
        "INSERT INTO users (name, record) VALUES ('alice', '"
        + record
        + "'); INSERT INTO api_tokens (name, record) VALUES ('alice', '"
        + token
        + "')",
    )
    var shared = _start_error(server, "acc_unread", "third")
    assert_equal(
        String(shared),
        (
            "database:accounts: the name alice is already a user's or a token's; the coordinator does not guess which users"
            " and tokens exist, so fix or remove the file to start"
        ),
    )


# Proves: a commit of the accounts whose outcome was not known and that landed is laid over memory, row by row: a user it
# created is taken, one memory changed since stays as memory has it; a landing that did not land, or had no accounts, gives
# nothing.
# Catches: memory kept as it was before a change the database holds, so a user created in a commit that landed could not
# sign in until a restart.
def test_accounts_that_landed_are_laid_over_memory_and_what_memory_did_since_stays() raises:
    var held = rich_accounts()
    var none = Accounts()
    var change = Commit()
    change.accounts = Optional[Pair[Accounts]](Pair[Accounts](none.copy(), held.copy()))
    assert_false(Bool(accounts_over(_landed(Commit(), True), none)))
    assert_false(Bool(accounts_over(_landed(change.copy(), False), none)))
    var taken = accounts_over(_landed(change.copy(), True), none)
    assert_true(Bool(taken))
    assert_true(taken.value() == held)

    var zed = User()
    zed.name = "zed"
    zed.hash = "$argon2id$v=19$m=1,t=1,p=1$bWVt$aGFzaA"
    zed.enabled = True
    zed.created_by = "alice"
    zed.created_at = 1
    var users = OrderedMap[User]()
    _ = users.insert("zed", zed^)
    var memory = Accounts.new(users^, OrderedMap[ApiToken]())
    var over = accounts_over(_landed(change^, True), memory)
    assert_true(Bool(over))
    var user = over.value().user("zed")
    assert_true(Bool(user))
    assert_equal(user.value().hash, "$argon2id$v=19$m=1,t=1,p=1$bWVt$aGFzaA")
    assert_true(Bool(over.value().user("alice")))
    assert_true(Bool(over.value().token("ci-ops")))


# Proves: `0010` does not stop the release before it (the migrations `0001` to `0009`) on a database this release migrated
# and holding accounts: its runner takes the database, because `0010` says `may-run`, and runs nothing, and its load of every
# table it knows reads the state as it did; and this release starts on a database the release before migrated, runs `0010` to
# `0012` and holds no account.
# Catches: accounts that stop the previous coordinator from starting, which backing out of this release would need the
# database restored for, or a migration this release does not run on a database of the release before.
def test_the_release_before_starts_on_a_database_with_0010_and_this_one_on_its(server: TestServer) raises:
    var started = _fresh(server, "acc_before", "this release")
    var held = rich_accounts()
    _commit_accounts(started.store, Accounts(), held)
    started.store.stop()

    var runner = MigrateSession(_dial(server, "acc_before").connect(StatementCount(), False))
    var ran = apply(runner, checked(_prefix(9)))
    assert_equal(len(ran), 0)
    var session = runner^.into_session()
    var before = load(session, SPENT_NOW)
    session.close()
    assert_true(before.loaded.accounts == held)
    assert_equal(_names(server, "acc_before", "users"), "alice,zed")

    _bare(server, "acc_older")
    var older = MigrateSession(_dial(server, "acc_older").connect(StatementCount(), False))
    var first = apply(older, checked(_prefix(9)))
    assert_equal(_ran(first), _range(1, 9))
    var _s_older1 = older^.into_session()
    _s_older1.close()
    var now = _start(server, "acc_older", "this release")
    assert_true(now.loaded.accounts == Accounts())
    now.store.stop()
    assert_equal(_versions(server, "acc_older"), _range(1, NEWEST))


# Proves: the accounts committed through the Postgres store are kept in the database: a user created through it is a row,
# and a commit the database refuses is refused with the database's words and leaves the rows as they were.
# Catches: a change taken as made when the database refused it.
def test_a_commit_of_the_accounts_goes_through_the_database(server: TestServer) raises:
    var started = _fresh(server, "acc_through", "coordinator")
    var held = rich_accounts()
    _commit_accounts(started.store, Accounts(), held)
    assert_equal(_names(server, "acc_through", "users"), "alice,zed")
    server.execute(
        "acc_through",
        "CREATE FUNCTION test_refuse() RETURNS trigger LANGUAGE plpgsql AS $$ "
        "BEGIN RAISE EXCEPTION 'the test refuses this commit'; END $$; "
        "CREATE TRIGGER test_refuse BEFORE INSERT ON tx_ledger FOR EACH ROW "
        "EXECUTE FUNCTION test_refuse()",
    )
    var refused = False
    try:
        _commit_accounts(started.store, held, _rebuilt(held, "", 0, "alice", ""))
    except e:
        refused = True
        assert_true("the test refuses this commit" in String(e))
    assert_true(refused)
    assert_equal(_names(server, "acc_through", "users"), "alice,zed")
    started.store.stop()


# The layout.

def _rec(key: String, text: String) raises -> Record:
    return Record(key, parse_document(text))


def _lab(renamed: Bool, with_node_1: Bool) raises -> Layout:
    """`rich_layout`, or the layout after the host `node-1` was unplaced (its one-slot sled went with it) and the cluster
    renamed `Renamed`."""
    var rows = List[Record]()
    rows.append(_rec("row-1", '{"number":0}'))
    var racks = List[Record]()
    racks.append(_rec("rack-1", '{"row":"row-1","number":0,"height_u":42}'))
    racks.append(_rec("rack-2", '{"row":"row-1","number":1,"height_u":24}'))
    var devices = List[Record]()
    devices.append(
        _rec(
            "net.1",
            (
                '{"name":"bmc-switch","role":"bmc","console_host":"node-1","console_device":"/dev/ttyUSB0",'
                '"management_mac":"aa:bb:cc:dd:ee:ff","notes":"top of the rack"}'
            ),
        )
    )
    var sleds = List[Record]()
    if with_node_1:
        sleds.append(_rec("sled-1", '{"rack":"rack-1","u":39,"height_u":2,"implicit":true}'))
    sleds.append(_rec("sled-2", '{"rack":"rack-1","u":1,"height_u":1,"implicit":true}'))
    sleds.append(_rec("sled-3", '{"rack":"rack-1","u":3,"height_u":1,"implicit":true}'))
    sleds.append(_rec("sled-4", '{"rack":"rack-2","u":5,"height_u":3,"label":"Studios","slots":4}'))
    var items = List[Record]()
    if with_node_1:
        items.append(_rec("host:node-1", '{"sled":"sled-1","slot":0}'))
    items.append(_rec("inventory:rec-7", '{"sled":"sled-2","slot":0}'))
    items.append(_rec("inventory:net.1", '{"sled":"sled-3","slot":0}'))
    items.append(_rec("inventory:rec-8", '{"sled":"sled-4","slot":0}'))
    items.append(_rec("host:node-2", '{"sled":"sled-4","slot":1}'))
    var name = String("Renamed") if renamed else String("Lab")
    return Layout.of_records(String("layout"), name^, rows^, racks^, List[Record](), Records(devices^, sleds^, items^))


def _commit_layout(store: Postgres[SettableClock], before: Layout, after: Layout) raises:
    var change = Commit()
    change.layout = Optional[Pair[Layout]](Pair[Layout](before.copy(), after.copy()))
    store.commit(change)


# Proves: a commit of the layout writes one row to each table for each row, rack, device, sled and placed subject, keyed by id
# (a subject on a sled by its key) and none to `lab_placements` (which the release before reads), a load reads the same
# layout, and a commit that unplaces a subject (and so removes its one-slot sled) and renames the cluster changes those rows
# only.
# Catches: a layout that is committed to memory and not to the tables, which a restart loses.
def test_a_commit_writes_a_row_for_each_item_and_a_load_reads_them_back(server: TestServer) raises:
    var started = _fresh(server, "lay_rows", "coordinator")
    assert_true(started.loaded.layout.is_empty())
    var held = rich_layout()
    _commit_layout(started.store, Layout(), held)
    assert_equal(_names(server, "lay_rows", "lab_rows", "id"), "row-1")
    assert_equal(_names(server, "lay_rows", "lab_racks", "id"), "rack-1,rack-2")
    assert_equal(_names(server, "lay_rows", "lab_placements", "subject"), "")
    assert_equal(_names(server, "lay_rows", "lab_devices", "id"), "net.1")
    assert_equal(_names(server, "lay_rows", "lab_sleds", "id"), "sled-1,sled-2,sled-3,sled-4")
    assert_equal(
        _names(server, "lay_rows", "lab_sled_items", "subject"),
        "host:node-1,host:node-2,inventory:net.1,inventory:rec-7,inventory:rec-8",
    )
    started.store.stop()
    var again = _start(server, "lay_rows", "again")
    assert_true(again.loaded.layout == held)

    var after = _lab(True, False)
    _commit_layout(again.store, held, after)
    assert_equal(
        _names(server, "lay_rows", "lab_sled_items", "subject"),
        "host:node-2,inventory:net.1,inventory:rec-7,inventory:rec-8",
    )
    assert_equal(
        _names(server, "lay_rows", "lab_sleds", "id"),
        "sled-2,sled-3,sled-4",
        "the one-slot sled of the unplaced host went with it",
    )
    assert_equal(_one(server, "lay_rows", "SELECT record #>> '{}' FROM lab_cluster"), "Renamed")
    again.store.stop()


# Proves: migration `0017` turns the rows of `lab_placements` (rack, U, height) of a database of the release before into one
# one-slot implicit sled and one subject on its slot 0 for each, numbered in the order of rack, U and key; a load reads them as
# sleds, `lab_placements` is left as it was for a rollback and is never read again (a commit does not write it), and a restart
# reads the same layout.
# Catches: servers that vanish from the lab view after an update, or rows read twice (as old placements and as the sleds they
# became).
def test_the_placements_of_the_release_before_become_sleds_when_migration_0017_runs(server: TestServer) raises:
    var started = _fresh(server, "lay_0017", "coordinator")
    started.store.stop()
    # The database as the release before left it: no sled table, the placements in their table.
    server.execute("lay_0017", "DROP TABLE lab_sled_items; DROP TABLE lab_sleds")
    server.execute("lay_0017", 'INSERT INTO lab_rows (id, record) VALUES (\'row-1\', \'{"number":1}\')')
    server.execute(
        "lay_0017",
        "INSERT INTO lab_racks (id, record) VALUES "
        '(\'rack-1\', \'{"row":"row-1","number":1,"height_u":20}\')',
    )
    server.execute(
        "lay_0017",
        "INSERT INTO lab_placements (subject, record) VALUES "
        '(\'host:n2\', \'{"rack":"rack-1","u":8,"height_u":4}\'), '
        '(\'host:n1\', \'{"rack":"rack-1","u":2,"height_u":1}\')',
    )
    server.execute("lay_0017", shipped()[16].sql)
    var again = _start(server, "lay_0017", "again")
    var seen = String()
    for sled in again.loaded.layout.sled_list():
        if seen.byte_length() > 0:
            seen += ";"
        seen += sled.id + "," + String(sled.u) + "," + String(sled.height_u) + "," + String(sled.implicit)
    assert_equal(seen, "sled-1,2,1,True;sled-2,8,4,True")
    assert_equal(_names(server, "lay_0017", "lab_placements", "subject"), "host:n1,host:n2")
    # The layout the load read, named `Lab`, is a different layout: the commit is of the load's own and a rename of it.
    var loaded = again.loaded.layout.copy()
    var after = Layout(
        String("Lab"),
        loaded.rows.copy(),
        loaded.racks.copy(),
        loaded.devices.copy(),
        loaded.sleds.copy(),
        loaded.sled_items.copy(),
    )
    _commit_layout(again.store, loaded, after)
    assert_equal(
        _names(server, "lay_0017", "lab_placements", "subject"),
        "host:n1,host:n2",
        "the table of the release before is left as it was",
    )
    assert_equal(_names(server, "lay_0017", "lab_sleds", "id"), "sled-1,sled-2")
    assert_equal(_names(server, "lay_0017", "lab_sled_items", "subject"), "host:n1,host:n2")
    again.store.stop()
    var third = _start(server, "lay_0017", "third")
    assert_true(third.loaded.layout == after)
    third.store.stop()


# Proves: the tables refuse a key that is no id of theirs.
# Catches: a row no reader could name.
def test_the_layout_tables_refuse_a_bad_key(server: TestServer) raises:
    var started = _fresh(server, "lay_keys", "coordinator")
    started.store.stop()
    var bad = List[String]()
    bad.append("INSERT INTO lab_rows (id, record) VALUES ('x', '{}')")
    bad.append("INSERT INTO lab_racks (id, record) VALUES ('x', '{}')")
    bad.append("INSERT INTO lab_placements (subject, record) VALUES ('vm:x', '{}')")
    bad.append("INSERT INTO lab_devices (id, record) VALUES ('switch-1', '{}')")
    bad.append("INSERT INTO lab_sleds (id, record) VALUES ('rack-1', '{}')")
    bad.append("INSERT INTO lab_sled_items (subject, record) VALUES ('vm:x', '{}')")
    for sql in bad:
        assert_true(_refuses(server, "lay_keys", sql), sql)


# Proves: a database whose sled rows break a rule (a server on a sled that is not there) is refused at load, naming the table,
# as the file is.
# Catches: an occupied server whose sled is gone, loaded as if it were fine.
def test_a_load_refuses_sled_rows_that_break_a_rule(server: TestServer) raises:
    var started = _fresh(server, "lay_rule", "coordinator")
    started.store.stop()
    server.execute(
        "lay_rule",
        "INSERT INTO lab_sled_items (subject, record) VALUES ('host:n1', '{\"sled\":\"sled-4\",\"slot\":1}')",
    )
    var refused = _start_error(server, "lay_rule", "again")
    assert_true(String(refused).startswith("database:"))
    assert_true("sled-4" in String(refused))


# Proves: a commit of the layout whose outcome was not known and that landed is laid over memory, row by row: a row it made is
# taken, one memory changed since stays as memory has it; a landing that did not land, or had no layout, gives nothing.
# Catches: memory kept as it was before a change the database holds, so a placement made in a commit that landed would not
# show until a restart.
def test_a_layout_that_landed_is_laid_over_memory_and_what_memory_did_since_stays() raises:
    var held = rich_layout()
    var none = Layout()
    var change = Commit()
    change.layout = Optional[Pair[Layout]](Pair[Layout](none.copy(), held.copy()))
    assert_false(Bool(layout_over(_landed(Commit(), True), none)))
    assert_false(Bool(layout_over(_landed(change.copy(), False), none)))
    var taken = layout_over(_landed(change.copy(), True), none)
    assert_true(Bool(taken))
    assert_true(taken.value() == held)

    var memory = Layout(
        String("Mine"), OrderedMap[Row](), OrderedMap[Rack](), OrderedMap[Device](), OrderedMap[Sled](), OrderedMap[SledItem]()
    )
    var over = layout_over(_landed(change^, True), memory)
    assert_true(Bool(over))
    assert_equal(over.value().name, "Mine", "what memory made since stays")
    assert_equal(len(over.value().racks), 2, "the racks of the landed change are taken")


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_the_accounts_are_a_row_per_user_and_per_token_and_a_restart_reads_them_back(server)
    test_a_commit_writes_only_the_rows_that_changed_in_the_accounts(server)
    test_the_tables_refuse_what_the_accounts_cannot_hold(server)
    test_a_row_that_does_not_read_stops_the_start_naming_the_record(server)
    test_accounts_that_landed_are_laid_over_memory_and_what_memory_did_since_stays()
    test_the_release_before_starts_on_a_database_with_0010_and_this_one_on_its(server)
    test_a_commit_of_the_accounts_goes_through_the_database(server)
    test_a_commit_writes_a_row_for_each_item_and_a_load_reads_them_back(server)
    test_the_placements_of_the_release_before_become_sleds_when_migration_0017_runs(server)
    test_the_layout_tables_refuse_a_bad_key(server)
    test_a_load_refuses_sled_rows_that_break_a_rule(server)
    test_a_layout_that_landed_is_laid_over_memory_and_what_memory_did_since_stays()
    server.stop()
