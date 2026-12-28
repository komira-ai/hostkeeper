# =============================================================================
# test_pg_host_groups.mojo -- the host groups in the database (migration 0008): the release before is refused on a database
# that holds them, this release reads the rows the release before wrote as naming no group, the tables' checks refuse what the
# reader refuses, a group's rows and a group package's mark rows follow its commits, and migration 0018.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/host_groups.rs: `the_release_before_is_refused_on_a_database_
# with_0008`, `this_release_reads_the_rows_of_the_release_before_as_naming_no_group`, `the_tables_refuse_what_the_reader_
# refuses`, `a_groups_rows_follow_its_commits`, `a_group_packages_mark_rows_follow_its_commits` and `migration_0018_removes_
# the_group_all_and_makes_every_group_list_hostkeeper`.
#
# Differences from the Rust tests:
# - The hosts of the enrollment records are read by SQL (`records::read_all` is the enrollment store's, not part of this
#   package): the host row of the release before is a row with no group, no move and no facts' generation.
# - A table's check is named by the message of the server's refusal, which holds the constraint's name.
# - The groups and the marks are built from the JSON the files hold for them (the Rust tests' `web()` and `every_mark()`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.database_error import DatabaseError
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.groups_marks import GroupMarks, GroupsMarks
from hostkeeper_coordinator_store.host_groups import GroupDesired, HostGroup, HostGroups
from hostkeeper_coordinator_store.migrate import ApplyError, Retry, Shipped, apply, checked, shipped
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy
from hostkeeper_coordinator_store.postgres import Postgres, Started, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount
from hostkeeper_wire.version import Version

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


def _refusal(server: TestServer, db: String, sql: String) raises -> String:
    """The text of the server's refusal of `sql`, or empty when it is taken."""
    try:
        server.execute(db, sql)
    except e:
        return String(e)
    return String()


def _count(server: TestServer, db: String, table: String) raises -> Int:
    return Int(_one(server, db, "SELECT count(*)::text FROM " + table))


def _web(packages: List[String], generation: UInt64, with_desired: Bool) raises -> HostGroup:
    """The group `web`: its packages in the order given, with a desired version of `tierstore` when asked."""
    var wanted = OrderedMap[GroupDesired]()
    if with_desired:
        _ = wanted.insert(
            "tierstore",
            GroupDesired(Version.parse("2.4.0"), 2, Optional[String]("ci-run-7"), Optional[Version](Version.parse("2.3.0"))),
        )
    return HostGroup(packages.copy(), Policy(), generation, String("alice"), 1800000000, wanted^)


def _packages(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first.copy())
    out.append(second.copy())
    return out^


def _held_groups(var group: HostGroup, var base: DesiredHeld) -> DesiredHeld:
    var groups = OrderedMap[HostGroup]()
    _ = groups.insert("web", group^)
    base.host_groups = HostGroups(groups^)
    return base^


def _commit_desired(store: Postgres[SettableClock], before: DesiredHeld, after: DesiredHeld) raises:
    var change = Commit()
    change.desired = Optional[Pair[DesiredHeld]](Pair[DesiredHeld](before.copy(), after.copy()))
    store.commit(change)


def _commit_ops(store: Postgres[SettableClock], before: OpsState, after: OpsState) raises:
    var change = Commit()
    change.ops = Optional[Pair[OpsState]](Pair[OpsState](before.copy(), after.copy()))
    store.commit(change)


# Proves: the release before this one (migrations `0001` to `0007`) is refused on a database this release migrated, its runner
# answering `the database's schema is newer than this coordinator (migration 8, host_groups)` and running nothing, because `0008`
# says older releases must not run on it; the database keeps every migration it had.
# Catches: an older coordinator that starts on a database whose placement is its groups and places services by roles, or writes
# host rows that name fewer columns than the table has.
def test_the_release_before_is_refused_on_a_database_with_0008(server: TestServer) raises:
    var started = _fresh(server, "hg_refused", "this release")
    started.store.stop()
    var runner = MigrateSession(_dial(server, "hg_refused").connect(StatementCount(), False))
    var refused = False
    var set3 = checked(_prefix(7))
    try:
        _ = apply(runner, set3)
    except error:
        refused = True
        assert_true(error.kind == ApplyError.NEWER)
        assert_equal(error.version, 8)
        assert_equal(String(error), "the database's schema is newer than this coordinator (migration 8, host_groups)")
    assert_true(refused)
    var _s_runner1 = runner^.into_session()
    _s_runner1.close()
    assert_equal(_versions(server, "hg_refused"), _range(1, NEWEST))


# Proves: this release starts on a database the release before migrated (`0001` to `0007`) and wrote a host, an inventory record
# and an audit line into, as that release writes them (naming the columns it knows); it runs `0008` and the migrations after
# it, and reads the host with no group, no move and no facts' generation, the record with no group, and the line concerning no
# group.
# Catches: a row written before the groups read as naming a group (or refused), or a migration this release does not run on the
# database of the release before.
def test_this_release_reads_the_rows_of_the_release_before_as_naming_no_group(server: TestServer) raises:
    _bare(server, "hg_before")
    var runner = MigrateSession(_dial(server, "hg_before").connect(StatementCount(), False))
    var ran = apply(runner, checked(_prefix(7)))
    assert_equal(_ran(ran), _range(1, 7))
    var _s_runner2 = runner^.into_session()
    _s_runner2.close()
    server.execute(
        "hg_before",
        "INSERT INTO enrollment_hosts (host_id, key_hash, machine_id, role, services, duplicate, "
        "first_heartbeat_unix, first_serving_unix) "
        "VALUES ('web-1', '\\x07', 'm-1', 'web', '{}', false, NULL, NULL); "
        "INSERT INTO inventory (host_id, role, data_macs, bmc_mac, serial, notes, by_name, "
        "at_unix, position) VALUES ('web-2', 'web', '{}', '', 'SN2', '', 'op', 9, 0); "
        "INSERT INTO audit (seq, at_unix, by_name, action, service, node_id, reason) "
        "VALUES (1, 1800000000, 'op', 'exclude', 'web', 'web-1', 'disk')",
    )
    var started = _start(server, "hg_before", "this release")
    assert_equal(len(started.loaded.ops.inventory), 1)
    assert_equal(started.loaded.ops.inventory[0].host_group, "")
    assert_equal(len(started.loaded.ops.audit), 1)
    assert_false(Bool(started.loaded.ops.audit[0].host_group))
    assert_true(started.loaded.desired.host_groups == HostGroups())
    started.store.stop()
    assert_equal(
        _one(
            server,
            "hg_before",
            "SELECT (host_group IS NULL)::text || ',' || (moving_from IS NULL)::text || ',' ||"
            " (facts_generation IS NULL)::text FROM enrollment_hosts WHERE host_id = 'web-1'",
        ),
        "true,true,true",
    )
    assert_equal(_versions(server, "hg_before"), _range(1, NEWEST))


# Proves: the tables refuse what the state file's reader refuses, by their checks: a group name that is not a role name (a
# capital, a digit first, `--`, a trailing `-`, 33 bytes), a group's generation 0, a desired version's generation 0 or a write
# id with a space, and a facts' generation below 0; a name the reader takes is taken.
# Catches: a row written by hand (or by a bug) that a start would then refuse, found only at the next restart rather than at the
# write.
def test_the_tables_refuse_what_the_reader_refuses(server: TestServer) raises:
    var started = _fresh(server, "hg_checks", "this release")
    started.store.stop()
    var longest = String("a")
    var too_long = String("a")
    for _ in range(31):
        longest += "b"
        too_long += "b"
    too_long += "b"
    var good = List[String]()
    good.append("web")
    good.append("a")
    good.append("web-canary-2")
    good.append(longest)
    for name in good:
        var taken = _refusal(
            server,
            "hg_checks",
            "INSERT INTO host_groups (name, generation, policy, by_name, at_unix) VALUES ('"
            + name
            + "', 1, '{}', 'op', 0)",
        )
        assert_equal(taken, "", name)
    var bad = List[String]()
    bad.append("Web")
    bad.append("1web")
    bad.append("we--b")
    bad.append("web-")
    bad.append("-web")
    bad.append(too_long)
    for name in bad:
        var refusal = _refusal(
            server,
            "hg_checks",
            "INSERT INTO host_groups (name, generation, policy, by_name, at_unix) VALUES ('"
            + name
            + "', 1, '{}', 'op', 0)",
        )
        assert_true('"host_groups_name"' in refusal, name)
    var zero = _refusal(
        server,
        "hg_checks",
        "INSERT INTO host_groups (name, generation, policy, by_name, at_unix) VALUES ('db', 0, '{}', 'op', 0)",
    )
    assert_true('"host_groups_generation"' in zero)
    var zero_desired = _refusal(
        server,
        "hg_checks",
        "INSERT INTO group_desired (host_group, service, version, generation, write_id) VALUES ('web', 'tierstore',"
        " '1.0', 0, 'w-1')",
    )
    assert_true('"group_desired_generation"' in zero_desired)
    var spaced = _refusal(
        server,
        "hg_checks",
        "INSERT INTO group_desired (host_group, service, version, generation, write_id) VALUES ('web', 'tierstore',"
        " '1.0', 1, 'has space')",
    )
    assert_true('"group_desired_write_id"' in spaced)
    assert_equal(
        _refusal(
            server,
            "hg_checks",
            "INSERT INTO group_desired (host_group, service, version, generation, write_id) VALUES ('web',"
            " 'tierstore', '1.0', 1, 'w-1')",
        ),
        "",
    )
    var negative = _refusal(
        server,
        "hg_checks",
        "INSERT INTO enrollment_hosts (host_id, key_hash, machine_id, role, services, duplicate, facts_generation)"
        " VALUES ('h', '\\x07', 'm', 'web', '{}', false, -1)",
    )
    assert_true('"enrollment_hosts_facts_generation"' in negative)


# Proves: a commit that puts a group writes its row, one row per package with its position and one per desired version; a
# commit that reorders its packages and drops its desired version rewrites the positions and deletes the version's row, which a
# restart reads back as committed; a commit that removes the group leaves none of its rows.
# Catches: a removed group whose packages or desired versions stay behind (a later group of the same name would inherit them),
# or a reorder that a restart reads in the old order.
def test_a_groups_rows_follow_its_commits(server: TestServer) raises:
    var started = _fresh(server, "hg_rows", "this release")
    var first = _held_groups(_web(_packages("tierstore", "hostkeeper"), 3, True), started.loaded.desired.copy())
    _commit_desired(started.store, started.loaded.desired, first)
    assert_equal(_count(server, "hg_rows", "host_groups"), 1)
    assert_equal(_count(server, "hg_rows", "host_group_packages"), 2)
    assert_equal(_count(server, "hg_rows", "group_desired"), 1)
    var second = _held_groups(_web(_packages("hostkeeper", "tierstore"), 4, False), first.copy())
    _commit_desired(started.store, first, second)
    assert_equal(
        _col(server, "hg_rows", "SELECT service || ':' || position FROM host_group_packages ORDER BY position"),
        "hostkeeper:0,tierstore:1",
    )
    assert_equal(_count(server, "hg_rows", "group_desired"), 0)
    started.store.stop()

    var again = _start(server, "hg_rows", "this release")
    assert_true(again.loaded.desired.host_groups == second.host_groups)
    var none = second.copy()
    none.host_groups = HostGroups()
    _commit_desired(again.store, second, none)
    assert_equal(_count(server, "hg_rows", "host_groups"), 0)
    assert_equal(_count(server, "hg_rows", "host_group_packages"), 0)
    assert_equal(_count(server, "hg_rows", "group_desired"), 0)
    again.store.stop()
    var last = _start(server, "hg_rows", "this release")
    assert_true(last.loaded.desired.host_groups == HostGroups())
    last.store.stop()


def _marks(text: String) raises -> GroupMarks:
    return GroupMarks.from_json(parse_document(text))


def _ops_with(base: OpsState, marks: GroupMarks) -> OpsState:
    var ops = base.copy()
    var package = OrderedMap[GroupMarks]()
    _ = package.insert("tierstore", marks.copy())
    var groups = OrderedMap[OrderedMap[GroupMarks]]()
    _ = groups.insert("web", package^)
    ops.host_groups = GroupsMarks(groups^)
    return ops^


def _mark_counts(server: TestServer, db: String) raises -> String:
    return (
        String(_count(server, db, "group_min_versions"))
        + ","
        + String(_count(server, db, "group_services"))
        + ","
        + String(_count(server, db, "group_rollouts"))
        + ","
        + String(_count(server, db, "group_rollout_done"))
    )


# Proves: a commit of a (group, package)'s every mark writes its rows of `group_min_versions`, `group_services`,
# `group_rollouts` and `group_rollout_done`, which a restart reads back; a commit that puts the plan back to its default but
# for its pause keeps the plan's row and deletes its done hosts; a commit that puts every mark back to its default deletes every
# row, and a restart reads none.
# Catches: a mark cleared in memory (a halt lifted, a pause resumed, a minimum version taken away) that comes back after a
# restart because its row was left behind.
def test_a_group_packages_mark_rows_follow_its_commits(server: TestServer) raises:
    var started = _fresh(server, "hg_marks", "this release")
    var every = _marks(
        '{"min_version":"2.0.0","last_good":"2.3.0","halt":{"node_id":"web-01","check":"health","target":"2.4.0",'
        '"origin":"operator"},"halt_acked":[{"node_id":"web-02","target":"2.4.0"}],"halt_seen":[{"node_id":"web-03",'
        '"target":"2.4.0"}],"halt_generation":2,"force":{"version":"2.3.1","generation":1,"reason":"fix forward",'
        '"by":"alice","digest":"abababababababababababababababababababababababababababababababab","halt_generation":2,'
        '"targets":{"hosts":["web-01","web-02"]},"include_held":true,"hosts":["web-01"]},"force_generation":1,'
        '"rollout":{"version":"2.4.0","entered":2,"done":["web-01"],"paused":{"by":"alice","reason":"looking"}}}'
    )
    var marked = _ops_with(started.loaded.ops, every)
    _commit_ops(started.store, started.loaded.ops, marked)
    assert_equal(_mark_counts(server, "hg_marks"), "1,1,1,1")
    var loaded = started.loaded.ops.copy()
    started.store.stop()
    var again = _start(server, "hg_marks", "this release")
    assert_true(again.loaded.ops.host_groups == marked.host_groups)
    var force = again.loaded.ops.host_groups.groups.get("web").value().get("tierstore").value().force.copy()
    assert_true(force.value() == every.force.value(), "the standing force, whole")
    var paused_marks = _marks('{"rollout":{"paused":{"by":"alice","reason":"looking"}}}')
    var paused = _ops_with(loaded, paused_marks)
    _commit_ops(again.store, marked, paused)
    assert_equal(_mark_counts(server, "hg_marks"), "0,0,1,0")
    again.store.stop()
    var third = _start(server, "hg_marks", "this release")
    assert_true(third.loaded.ops.host_groups == paused.host_groups)
    var cleared = _ops_with(loaded, GroupMarks())
    _commit_ops(third.store, paused, cleared)
    assert_equal(_mark_counts(server, "hg_marks"), "0,0,0,0")
    third.store.stop()
    var last = _start(server, "hg_marks", "this release")
    assert_true(last.loaded.ops.host_groups == GroupsMarks())
    last.store.stop()


# Proves: migration `0018` on a database `0017` left (the built-in group `all` with its packages, desired version, minimum
# version, marks, rollout position and a host recorded done, a group that lists no `hostkeeper`, one that lists it with its own
# desired version, one that lists nothing, and hosts recorded in `all`, in a group and in none): the group `all` and every row
# keyed by it are gone; the hosts recorded in `all` are in none, the others keep their group; each group that lacked
# `hostkeeper` lists it first, the rest of its list after it, at the version `all` had for it unless the group has its own; and
# this release then loads the groups that are left.
# Catches: rows of the removed group left to be read as an ordinary group named `all`, a host left recorded in it, a group left
# without the package every group must list (a start refused by the strict reader), and a group's own desired version of
# `hostkeeper` overwritten.
def test_migration_0018_removes_the_group_all_and_makes_every_group_list_hostkeeper(server: TestServer) raises:
    _bare(server, "hg_0018")
    var runner = MigrateSession(_dial(server, "hg_0018").connect(StatementCount(), False))
    _ = apply(runner, checked(_prefix(17)))
    server.execute(
        "hg_0018",
        "INSERT INTO host_groups (name, generation, policy, by_name, at_unix) VALUES "
        "  ('web', 1, '{}', 'op', 1), ('canary', 1, '{}', 'op', 1), ('empty', 1, '{}', 'op', 1); "
        "UPDATE host_groups SET generation = 4, by_name = 'op' WHERE name = 'all'; "
        "INSERT INTO host_group_packages (host_group, service, position) VALUES "
        "  ('all', 'tierstore', 1), ('web', 'tierstore', 0), ('web', 'base', 1), "
        "  ('canary', 'hostkeeper', 0), ('canary', 'tierstore', 1); "
        "INSERT INTO group_desired (host_group, service, version, generation) VALUES "
        "  ('all', 'hostkeeper', '1.5', 3), ('all', 'tierstore', '1.0', 1), "
        "  ('canary', 'hostkeeper', '2.0', 2); "
        "INSERT INTO group_min_versions (host_group, service, version) VALUES "
        "  ('all', 'hostkeeper', '1.0'), ('web', 'tierstore', '0.9'); "
        "INSERT INTO group_services (host_group, service, last_good) VALUES "
        "  ('all', 'hostkeeper', '1.4'), ('web', 'tierstore', '0.9'); "
        "INSERT INTO group_rollouts (host_group, service, version) VALUES "
        "  ('all', 'hostkeeper', '1.5'), ('web', 'tierstore', '1.0'); "
        "INSERT INTO group_rollout_done (host_group, service, node_id) VALUES "
        "  ('all', 'hostkeeper', 'h1'), ('web', 'tierstore', 'h2'); "
        "INSERT INTO enrollment_hosts (host_id, key_hash, machine_id, role, services, duplicate, "
        "  first_heartbeat_unix, first_serving_unix, host_group) VALUES "
        "  ('h1', '\\x01', 'm-1', 'ungrouped', '{}', false, NULL, NULL, 'all'), "
        "  ('h2', '\\x02', 'm-2', 'web', '{}', false, NULL, NULL, 'web'), "
        "  ('h3', '\\x03', 'm-3', 'ungrouped', '{}', false, NULL, NULL, NULL); "
        "UPDATE enrollment_hosts SET moving_from = 'all' WHERE host_id = 'h2'; "
        "INSERT INTO inventory (host_id, role, data_macs, bmc_mac, serial, notes, by_name, "
        "  at_unix, position, host_group) VALUES "
        "  ('i1', 'web', '{}', '', 'SN1', '', 'op', 9, 0, 'all'), "
        "  ('i2', 'web', '{}', '', 'SN2', '', 'op', 9, 1, 'web')",
    )
    var ran = apply(runner, checked(shipped()))
    var _s_runner3 = runner^.into_session()
    _s_runner3.close()
    assert_equal(_ran(ran), _range(18, NEWEST))
    var tables = List[String]()
    tables.append("group_desired")
    tables.append("group_min_versions")
    tables.append("group_services")
    tables.append("group_rollouts")
    tables.append("group_rollout_done")
    tables.append("host_group_packages")
    for table in tables:
        assert_equal(_count(server, "hg_0018", table + " WHERE host_group = 'all'"), 0, table)
    assert_equal(_col(server, "hg_0018", "SELECT name FROM host_groups ORDER BY name"), "canary,empty,web")
    assert_equal(
        _col(
            server,
            "hg_0018",
            "SELECT host_group || ' ' || service || ' ' || position FROM host_group_packages ORDER BY host_group, position",
        ),
        "canary hostkeeper 0,canary tierstore 1,empty hostkeeper 0,web hostkeeper 0,web tierstore 1,web base 2",
    )
    assert_equal(
        _col(
            server,
            "hg_0018",
            "SELECT host_group || ' ' || service || ' ' || version || ' ' || generation FROM group_desired ORDER BY 1",
        ),
        "canary hostkeeper 2.0 2,empty hostkeeper 1.5 3,web hostkeeper 1.5 3",
    )
    assert_equal(
        _col(server, "hg_0018", "SELECT host_group || ' ' || service FROM group_min_versions"), "web tierstore"
    )
    assert_equal(
        _col(
            server,
            "hg_0018",
            "SELECT host_id || ' ' || coalesce(host_group, '-') FROM enrollment_hosts ORDER BY 1",
        ),
        "h1 -,h2 web,h3 -",
    )
    assert_equal(
        _col(
            server,
            "hg_0018",
            "SELECT host_id || ' ' || coalesce(moving_from, '-') FROM enrollment_hosts ORDER BY 1",
        ),
        "h1 -,h2 -,h3 -",
    )
    assert_equal(
        _col(server, "hg_0018", "SELECT host_id || ' ' || coalesce(host_group, '-') FROM inventory ORDER BY 1"),
        "i1 -,i2 web",
    )
    assert_equal(
        _col(server, "hg_0018", "SELECT host_group || ' ' || service || ' ' || node_id FROM group_rollout_done"),
        "web tierstore h2",
    )
    var started = _start(server, "hg_0018", "this release")
    started.store.stop()
    var names = String()
    for i in range(len(started.loaded.desired.host_groups.groups)):
        if i > 0:
            names += ","
        names += started.loaded.desired.host_groups.groups.key_at(i)
    assert_equal(names, "canary,empty,web")


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_the_release_before_is_refused_on_a_database_with_0008(server)
    test_this_release_reads_the_rows_of_the_release_before_as_naming_no_group(server)
    test_the_tables_refuse_what_the_reader_refuses(server)
    test_a_groups_rows_follow_its_commits(server)
    test_a_group_packages_mark_rows_follow_its_commits(server)
    test_migration_0018_removes_the_group_all_and_makes_every_group_list_hostkeeper(server)
    server.stop()
