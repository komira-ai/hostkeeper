# =============================================================================
# test_pg_copies.mojo -- each part's copy over the Postgres store: an edit of any part by a coordinator whose copy is older than
# the rows is made on the rows, a copy read again holds the rows and one not behind is left as it is, a copy that cannot be read
# again keeps serving, rows this build cannot read refuse the edit, a stopped store begins no edit and a lock that cannot be
# taken is refused with the server's words.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/copies.rs (`an_edit_of_any_stale_part_is_made_on_the_rows`,
# `a_copy_read_again_holds_the_rows_and_one_not_behind_stays_as_it_is`, `a_part_that_cannot_be_read_again_keeps_its_copy`,
# `an_edit_of_rows_this_build_cannot_read_is_refused_and_writes_nothing`, `a_stopped_store_begins_no_edit`, `an_edit_whose_lock_
# cannot_be_taken_is_refused_and_keeps_the_session`).
#
# Differences from the Rust tests:
# - Two coordinators are two stores opened on one database, as in Rust; the stores of the parts (`DesiredStore`, `OpsStore`,
#   `AccountStore`, `LayoutStore`, `VerdictFile`) are not part of this package, so what a coordinator changes is a commit of the
#   store with the change the test builds, and what a coordinator's copy holds is what an edit takes (`take_desired`, ...) or
#   `reload` answers.
# - `a_copy_being_changed_is_not_waited_for_by_a_request` is about the stores' `refresh` skipping a read while their own change
#   holds the writers' lock (`stage_repositories`, `Holding`): the stores are not part of this package and the reading of a
#   part has no lock of the store's to skip (a read runs on the reading session beside the writers), so it is not ported.
# - reload.rs (`cache_is_never_labelled_newer_than_its_content`, `a_request_reads_again_the_parts_another_instance_changed`,
#   `a_change_pending_in_memory_is_kept_until_it_lands`) rests on the `between_reads` seam of the Rust store, the coordinator's
#   requests and `OpsStore`'s pending change: the read of a part in one snapshot with its version is
#   `test_a_part_is_read_again_in_one_snapshot_with_its_version_first` of test_pg_parts.mojo, and the rest is not part of this
#   package.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.audit import AuditEntry, AuditLine
from hostkeeper_coordinator_store.backend import Health
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.conformance_data import rich_accounts, rich_layout, rich_verdicts
from hostkeeper_coordinator_store.desired import Desired, Held as DesiredHeld
from hostkeeper_coordinator_store.database_error import DatabaseError
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.edit import Edit, PassingCommit, Part, Scope, all_parts
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.migrate import Retry, Shipped, apply, checked, shipped
from hostkeeper_coordinator_store.parts import unwritten
from hostkeeper_coordinator_store.decide import PgTxn
from hostkeeper_coordinator_store.postgres import Postgres, Started, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.registry import Registry as DigestRegistry
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld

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


struct _NeverPass(PassingCommit):
    """The backend's own commit, which an edit that holds a transaction never reaches."""

    def __init__(out self):
        pass

    def commit(mut self, change: Commit) raises BackendError:
        raise unwritten("the backend's own commit was reached")


def _commit(var edit: Edit[PgTxn], change: Commit) raises BackendError:
    var passing = _NeverPass()
    edit^.commit_or(change, passing)


def _end(var edit: Edit[PgTxn]):
    """The edit goes without a commit."""
    _ = edit^


def _line(seq: UInt64, action: String, node: String) -> AuditLine:
    var entry = AuditEntry.new("alice", action)
    entry.seq = seq
    entry.node_id = Optional[String](node.copy())
    return AuditLine.of(entry^, AT)


def _label(store: Postgres[SettableClock], host: String) raises -> UInt64:
    var edit = store.begin(Scope.OPS)
    var number = edit.next_seq().value()
    var change = Commit()
    change.audit.append(_line(number, "set_labels", host))
    _commit(edit^, change)
    return number


def _version_of(server: TestServer, db: String, part: Part) raises -> Int:
    return Int(_one(server, db, "SELECT version::text FROM hostkeeper.state_versions WHERE part = '" + String(part.name()) + "'"))


def _desired_at(version: String, up: Int) raises -> DesiredHeld:
    var held = DesiredHeld()
    held.insert(
        "web",
        Desired.parse(String('{"version":"') + version + '","min_up":{"daemon":' + String(up) + "}}"),
        DigestRegistry(),
    )
    return held^


def _stale_names(store: Postgres[SettableClock]) -> String:
    var out = String()
    for part in store.stale():
        if out.byte_length() > 0:
            out += ","
        out += String(part.name())
    return out^


def _all_names() -> String:
    var out = String()
    for part in all_parts():
        if out.byte_length() > 0:
            out += ","
        out += String(part.name())
    return out^


def _change_every_part(other: Postgres[SettableClock], before: DesiredHeld) raises:
    """`other` changes every part: web's desired version, a label, the accounts, the layout's name and a verdict."""
    var change = Commit()
    change.desired = Optional[Pair[DesiredHeld]](Pair[DesiredHeld](before.copy(), _desired_at("2.0", 1)))
    change.accounts = Optional[Pair[Accounts]](Pair[Accounts](Accounts(), rich_accounts()))
    change.layout = Optional[Pair[Layout]](Pair[Layout](Layout(), rich_layout()))
    change.verdicts = Optional[Pair[VerdictsHeld]](Pair[VerdictsHeld](VerdictsHeld(), rich_verdicts()))
    change.audit.append(_line(1, "set_labels", "host-1"))
    other.commit(change)


# Proves: a coordinator whose copies of every part are older than the rows (another coordinator changed each) makes its next edit
# of each on the rows: its edit takes the other's version of web, the other's accounts, layout and verdicts, and the labels'
# line; its copies then carry the versions they were read at: no part is found behind after.
# Catches: an edit of a part made on a stale copy, whose diff would put back what the other coordinator changed (a desired
# version set back, the accounts or a verdict lost).
def test_an_edit_of_any_stale_part_is_made_on_the_rows(server: TestServer) raises:
    _clone(server, "cop_stale")
    var a = _start(server, "cop_stale", "a")
    var b = _start(server, "cop_stale", "b")
    _change_every_part(b.store, b.loaded.desired)
    assert_equal(_stale_names(a.store), _all_names())

    var edit = a.store.begin(Scope.WHOLE)
    var desired = edit.take_desired()
    assert_true(Bool(desired))
    assert_equal(desired.value().desired.get("web").value().version.as_str(), "2.0")
    var ops = edit.take_ops()
    assert_true(Bool(ops))
    assert_equal(len(ops.value().state.audit), 1)
    var accounts = edit.take_accounts()
    assert_true(accounts.value() == rich_accounts())
    var layout = edit.take_layout()
    assert_true(layout.value() == rich_layout())
    var verdicts = edit.take_verdicts()
    assert_true(verdicts.value() == rich_verdicts())
    _end(edit^)
    assert_equal(_stale_names(a.store), "")
    a.store.stop()
    b.store.stop()


# Proves: a store asked to read a part again after another coordinator changed it holds the rows, and a part read again when its
# version did not move is left as it is (nothing is read, and nothing is found behind after).
# Catches: a read of a part again that replaces a copy that was not behind, which would drop what memory holds beside the rows,
# and one that never takes the rows.
def test_a_copy_read_again_holds_the_rows_and_one_not_behind_stays_as_it_is(server: TestServer) raises:
    _clone(server, "cop_again")
    var a = _start(server, "cop_again", "a")
    var b = _start(server, "cop_again", "b")
    _change_every_part(b.store, b.loaded.desired)
    var desired = a.store.reload(Part.DESIRED)
    assert_equal(desired.desired.value().desired.get("web").value().version.as_str(), "2.0")
    assert_true(a.store.reload(Part.ACCOUNTS).accounts.value() == rich_accounts())
    assert_true(a.store.reload(Part.LAYOUT).layout.value() == rich_layout())
    assert_true(a.store.reload(Part.VERDICTS).verdicts.value() == rich_verdicts())
    assert_equal(len(a.store.reload(Part.OPS).ops.value().state.audit), 1)
    assert_equal(_stale_names(a.store), "")
    for part in all_parts():
        var again = a.store.reload(part)
        assert_false(
            Bool(again.desired) or Bool(again.ops) or Bool(again.accounts) or Bool(again.layout) or Bool(again.verdicts)
        )
    assert_equal(_stale_names(a.store), "")
    a.store.stop()
    b.store.stop()


# Proves: while the parts' versions cannot be read (their table is not there), a coordinator finds no part behind and the store
# stays up when asked to read a part again; once the versions can be read, the parts another coordinator changed meanwhile are
# found behind and read again.
# Catches: a request that fails, or a copy that is emptied, because a read of the versions or of a part failed, and a failure that
# is taken as "nothing changed" for good.
def test_a_part_that_cannot_be_read_again_keeps_its_copy(server: TestServer) raises:
    _clone(server, "cop_keeps")
    var a = _start(server, "cop_keeps", "a")
    var b = _start(server, "cop_keeps", "b")
    _change_every_part(b.store, b.loaded.desired)
    server.execute("cop_keeps", "ALTER TABLE state_versions RENAME TO state_versions_away")
    assert_equal(_stale_names(a.store), "")
    for part in all_parts():
        try:
            _ = a.store.reload(part)
        except:
            pass
    assert_true(a.store.health() == Health.UP)
    server.execute("cop_keeps", "ALTER TABLE state_versions_away RENAME TO state_versions")
    assert_equal(_stale_names(a.store), _all_names())
    a.store.stop()
    b.store.stop()


# Proves: an edit of a part whose rows this build cannot read (a row another writer left that does not convert) is refused,
# naming the row, with nothing written, and the store stays up: the edit read the part afresh because its copy was behind, and
# the rows were not taken into memory.
# Catches: an edit made on a copy whose rows could not be read again, and a refusal that loses the session.
def test_an_edit_of_rows_this_build_cannot_read_is_refused_and_writes_nothing(server: TestServer) raises:
    var one = _fresh(server, "cop_unread", "one")
    var ops_at = _version_of(server, "cop_unread", Part.OPS)
    server.execute(
        "cop_unread",
        "INSERT INTO services (service, last_good) VALUES ('web', 'nope'); "
        "UPDATE state_versions SET version = version + 1 WHERE part = 'ops'",
    )
    var text = String()
    try:
        _ = _label(one.store, "host-1")
    except e:
        text = String(e)
    assert_true("web" in text, text)
    assert_true(one.store.health() == Health.UP)
    assert_equal(_version_of(server, "cop_unread", Part.OPS), ops_at + 1)
    assert_equal(_one(server, "cop_unread", "SELECT count(*)::text FROM audit"), "0")
    one.store.stop()


# Proves: a store whose writing sessions are stopped begins no edit: a change is refused, the store says it takes no writes, the
# next change is refused at once too, and no part is read again for a request.
# Catches: an edit that waits for a writer that is gone, or that reads the versions over a store that is stopped.
def test_a_stopped_store_begins_no_edit(server: TestServer) raises:
    _clone(server, "cop_stopped")
    var one = _start(server, "cop_stopped", "one")
    var other = _start(server, "cop_stopped", "other")
    one.store.stop()
    var first = False
    try:
        _ = _label(one.store, "host-1")
    except e:
        first = True
    assert_true(first)
    assert_true(one.store.health() == Health.LOST)
    var again = False
    try:
        _ = _label(one.store, "host-1")
    except e:
        again = True
    assert_true(again)
    _ = _label(other.store, "host-1")
    assert_equal(_stale_names(one.store), "")
    other.store.stop()


# Proves: an edit whose lock cannot be taken for a reason other than a wait (the counter's table is not there) is refused with
# the server's words, nothing written, and the store keeps its session: once the table is back, the same change is made.
# Catches: a failure of the lock phase taken as a wait that ran out (and its flag named), and one that loses the session.
def test_an_edit_whose_lock_cannot_be_taken_is_refused_and_keeps_the_session(server: TestServer) raises:
    var one = _fresh(server, "cop_lock", "one")
    server.execute("cop_lock", "ALTER TABLE audit_counter RENAME TO audit_counter_away")
    var why = String()
    try:
        _end(one.store.begin(Scope.OPS))
    except e:
        why = String(e)
    assert_true("audit_counter" in why, why)
    assert_false("--operator-gate-wait-ms" in why, why)
    assert_true(one.store.health() == Health.UP)
    server.execute("cop_lock", "ALTER TABLE audit_counter_away RENAME TO audit_counter")
    assert_equal(_label(one.store, "host-1"), 1)
    one.store.stop()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_an_edit_of_any_stale_part_is_made_on_the_rows(server)
    test_a_copy_read_again_holds_the_rows_and_one_not_behind_stays_as_it_is(server)
    test_a_part_that_cannot_be_read_again_keeps_its_copy(server)
    test_an_edit_of_rows_this_build_cannot_read_is_refused_and_writes_nothing(server)
    test_a_stopped_store_begins_no_edit(server)
    test_an_edit_whose_lock_cannot_be_taken_is_refused_and_keeps_the_session(server)
    server.stop()
