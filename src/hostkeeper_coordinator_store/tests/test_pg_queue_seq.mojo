# =============================================================================
# test_pg_queue_seq.mojo -- the number a desired version is set under, on a real server.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/queue_seq.rs: `a_commit_numbers_only_the_versions_it_sets`,
# `set_seq_of_a_row_changed_by_the_release_before_is_restamped_in_queue_order`,
# `the_release_before_runs_on_a_database_with_0026_and_this_one_on_its` and `the_numbers_are_not_written_to_the_state_file`,
# and the numbers half of `queue_follows_set_seq_on_both_tasks`.
#
# Differences from the Rust tests:
# - There is no store above the layers under test: a commit is the statements of `rows.mojo` (`changes`) that write the
#   desired state's rows, then `queue_seq.stamps`, in one transaction on a session; two coordinators are two sessions of
#   one database, and a start is `restamp` on a session of a database the shipped migrations made. The part's version
#   moves on in `restamp` alone (the commit's own move is the edit protocol's, which this layer does not hold), so the
#   test of a commit asserts the rows and not the version.
# - `queue_follows_set_seq_on_both_tasks` orders entries with the fleet's queue (`crate::queue`), which is not ported; the
#   test asserts what it rests on: the numbers two coordinators take by turns are one rising series, the order of the sets.
# - Tests of the unit of `moved` and `stamps` (no Rust counterpart) assert the statements themselves.
# - A start that fails (`restamp` refused by a trigger, or its session ended) is not in the Rust tests; it covers the
#   rollback.
# - A copy of the migrated database (`CREATE DATABASE ... TEMPLATE`) is each test's database; one server serves the file.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from db_postgres.wire.pg_types import PgValue

from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.desired import Desired, Held
from hostkeeper_coordinator_store.desired_file import encode, parse_file
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.host_groups import GroupDesired, HostGroup, HostGroups
from hostkeeper_coordinator_store.migrate import Shipped, apply, checked, shipped
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.policy import Policy
from hostkeeper_coordinator_store.registry import Registry
from hostkeeper_coordinator_store.queue_seq import UNNUMBERED, Moved, moved, read, restamp, stamped, stamps
from hostkeeper_coordinator_store.rows import Tables, changes
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount
from hostkeeper_coordinator_store.state_desired import DESIRED_TABLES, desired_of, desired_rows
from hostkeeper_coordinator_store.writer import try_lock
from hostkeeper_wire.version import Version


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
    """The database `tpl` with every migration applied, which each test copies."""
    server.create_database("tpl")
    var session = _dial(server, "tpl").connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


def _clone(server: TestServer, db: String) raises -> Dial:
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')
    return _dial(server, db)


def _rows(server: TestServer, db: String, sql: String) raises -> List[String]:
    return server.column(db, sql)


def _numbers(server: TestServer, db: String) raises -> List[String]:
    """The number and the version it was taken for of each row, `key=seq/for`, by key: `service` for an ungrouped one,
    `group/package` for a group's."""
    return _rows(
        server,
        db,
        "SELECT key || '=' || coalesce(set_seq::text, '-') || '/' || coalesce(set_for, '-') FROM ("
        "SELECT service AS key, set_seq, set_for FROM desired UNION ALL "
        "SELECT host_group || '/' || service, set_seq, set_for FROM group_desired) t ORDER BY key COLLATE \"C\"",
    )


def _seq(server: TestServer, db: String, key: String) raises -> Int:
    var found = _rows(
        server,
        db,
        "SELECT set_seq::text FROM (SELECT service AS key, set_seq FROM desired UNION ALL "
        "SELECT host_group || '/' || service, set_seq FROM group_desired) t WHERE key = '" + key + "'",
    )
    assert_equal(len(found), 1)
    return Int(found[0])


def _version(server: TestServer, db: String) raises -> Int:
    return Int(_rows(server, db, "SELECT version::text FROM state_versions WHERE part = 'desired'")[0])


def _group(packages: List[String], at_unix: UInt64, wanted: List[String]) raises -> HostGroup:
    """A group listing `packages`, last changed at `at_unix`, wanting each `package=version` of `wanted`."""
    var desired = OrderedMap[GroupDesired]()
    for one in wanted:
        var parts = one.split("=")
        _ = desired.insert(
            String(parts[0]), GroupDesired(Version.parse(String(parts[1])), 1, Optional[String](), Optional[Version]())
        )
    return HostGroup(packages.copy(), Policy(), 1, "alice", at_unix, desired^)


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for n in names:
        out.append(n)
    return out^


def _service(version: String, storage: Int) raises -> Desired:
    return Desired.parse(
        '{"version":"' + version + '","min_up":{"storage":' + String(storage) + ',"frontend":0}}'
    )


def _commit(mut session: Session, before: Held, after: Held) raises:
    """A commit of the desired state from `before` to `after`: its rows, then the numbers of the versions it sets, in one
    transaction; rolled back when a statement is refused."""
    var statements = changes(DESIRED_TABLES(), desired_rows(before), desired_rows(after))
    statements.extend(stamps(before, after))
    session.batch("BEGIN")
    try:
        for statement in statements:
            _ = session.execute(statement.sql, statement.params)
    except fail:
        session.batch("ROLLBACK")
        raise fail^
    session.batch("COMMIT")


def _held(groups: OrderedMap[HostGroup]) -> Held:
    var held = Held()
    held.host_groups = HostGroups(groups.copy())
    return held^


def _web_group(wanted: String, by: String = "alice") raises -> OrderedMap[HostGroup]:
    var groups = OrderedMap[HostGroup]()
    var one = _group(_names("hostkeeper", "web"), 300, _names(wanted))
    one.by = by.copy()
    _ = groups.insert("g1", one^)
    return groups^


# Proves: `moved` names the desired versions a commit sets or changes: a new one, a version that is not the one before
# (a rollback included), an ungrouped service before a group's package, in key order; one that keeps its version is not
# named whatever else of its row changes; `stamped` says whether any is; and `stamps` is one `UPDATE` each, taking the
# number only where the row's `set_for` is not already the version.
# Catches: a diff that numbers a row for a change of another column, and a statement that renumbers a row it already
# numbered for the version.
def test_a_commit_names_the_versions_it_sets_and_one_statement_each() raises:
    var none = Held()
    var first = _held(_web_group("web=1.0"))
    first.insert("svc", _service("1.0", 1), Registry())
    var set = moved(none, first)
    assert_equal(len(set), 2)
    assert_equal(String(set[0]), "svc 1.0")
    assert_equal(String(set[1]), "g1/web 1.0")
    assert_true(stamped(none, first))
    var statements = stamps(none, first)
    assert_equal(len(statements), 2)
    assert_equal(
        statements[0].sql,
        "UPDATE desired SET set_seq = nextval('desired_seq'), set_for = $2 WHERE service = $1 AND set_for IS DISTINCT FROM $2",
    )
    assert_equal(
        statements[1].sql,
        "UPDATE group_desired SET set_seq = nextval('desired_seq'), set_for = $3 WHERE host_group = $1 AND service = $2"
        " AND set_for IS DISTINCT FROM $3",
    )
    assert_true(statements[0].described() == ["25:svc", "25:1.0"])
    assert_true(statements[1].described() == ["25:g1", "25:web", "25:1.0"])

    var other = _held(_web_group("web=1.0", "bob"))
    other.insert("svc", _service("1.0", 2), Registry())
    assert_equal(len(moved(first, other)), 0)
    assert_false(stamped(first, other))
    assert_equal(len(stamps(first, other)), 0)
    var next = _held(_web_group("web=2.0"))
    next.insert("svc", _service("1.0", 1), Registry())
    var changed = moved(first, next)
    assert_equal(len(changed), 1)
    assert_equal(String(changed[0]), "g1/web 2.0")
    assert_equal(len(moved(next, first)), 1)
    assert_equal(String(moved(next, first)[0]), "g1/web 1.0")
    assert_true(changed[0] == Moved(Optional[String]("g1"), "web", "2.0"))
    assert_false(changed[0] == Moved(Optional[String](), "web", "2.0"))
    assert_true(changed[0] != Moved(Optional[String]("g1"), "web", "3.0"))


# Proves: a commit numbers exactly the desired versions it sets or changes: a change of another column of a row (a group's
# write id and generation, a service's limits) keeps its number and the version it was taken for; a new version, a rollback
# to the version before and a new ungrouped version each take a larger one; the number a load reads is the one the rows
# hold; a commit the rows refuse takes none and changes nothing.
# Catches: a diff that rewrites the number with the row (an edit of a policy sends a package to the back of the queue), a
# rollback that keeps its old place, and a number taken by a commit that did not land.
def test_a_commit_numbers_only_the_versions_it_sets(server: TestServer) raises:
    var dial = _clone(server, "qs_commit")
    var session = dial.connect(StatementCount(), False)
    var one = _held(_web_group("web=1.0"))
    _commit(session, Held(), one)
    var both = one.copy()
    both.insert("svc", _service("1.0", 1), Registry())
    _commit(session, one, both)
    var first = _numbers(server, "qs_commit")
    assert_true(first == ["g1/web=1/1.0", "svc=2/1.0"])

    # Another column of both rows changes, and the group's own row with it.
    var rewritten = _held(_web_group("web=1.0", "bob"))
    var wanted = rewritten.host_groups.groups.value_at(0)
    var grant = wanted.desired.value_at(0)
    grant.write_id = Optional[String]("w-2")
    grant.generation = 2
    _ = wanted.desired.insert("web", grant^)
    _ = rewritten.host_groups.groups.insert("g1", wanted^)
    rewritten.insert("svc", _service("1.0", 2), Registry())
    _commit(session, both, rewritten)
    assert_true(_numbers(server, "qs_commit") == first)
    assert_true(_rows(server, "qs_commit", "SELECT write_id || '|' || generation::text FROM group_desired") == ["w-2|2"])

    # A new version takes the next number.
    var raised = rewritten.copy()
    _set_group(raised, "2.0")
    _commit(session, rewritten, raised)
    assert_true(_numbers(server, "qs_commit") == ["g1/web=3/2.0", "svc=2/1.0"])
    # A rollback to the version before is a change of version and takes one too.
    var rolled = rewritten.copy()
    _commit(session, raised, rolled)
    assert_true(_numbers(server, "qs_commit") == ["g1/web=4/1.0", "svc=2/1.0"])
    var later = rolled.copy()
    later.insert("svc", _service("2.0", 2), Registry())
    _commit(session, rolled, later)
    assert_true(_numbers(server, "qs_commit") == ["g1/web=4/1.0", "svc=5/2.0"])

    # A load reads the numbers with the rows.
    session.batch("BEGIN")
    var seqs = read(session)
    session.batch("COMMIT")
    assert_equal(len(seqs), 2)
    assert_equal(seqs.get(Optional[String]("g1"), "web").value(), 4)
    assert_equal(seqs.get(Optional[String](), "svc").value(), 5)

    # A commit the table's check refuses takes no number and writes nothing.
    var before = _numbers(server, "qs_commit")
    var refused = later.copy()
    _set_group(refused, "3.0")
    var broken = refused.host_groups.groups.value_at(0)
    var grant_zero = broken.desired.value_at(0)
    grant_zero.generation = 0
    _ = broken.desired.insert("web", grant_zero^)
    _ = refused.host_groups.groups.insert("g1", broken^)
    var failed = False
    try:
        _commit(session, later, refused)
    except fail:
        failed = True
    assert_true(failed)
    assert_true(_numbers(server, "qs_commit") == before)
    session.close()


def _set_group(mut held: Held, version: String) raises:
    """Sets the version of `web` in the group `g1`."""
    var group = held.host_groups.groups.value_at(0)
    var grant = group.desired.value_at(0)
    grant.version = Version.parse(version)
    _ = group.desired.insert("web", grant^)
    _ = held.host_groups.groups.insert("g1", group^)


# Proves: two coordinators (two sessions of one database) that set desired versions of three groups' packages by turns take
# one rising series of numbers: each set's number is above the one before whichever session made it, so the packages order
# by their numbers as the sets came, and the number of a package that was not set again stays.
# Catches: numbers kept per coordinator, which two coordinators order differently.
def test_two_coordinators_take_one_series_of_numbers(server: TestServer) raises:
    var dial = _clone(server, "qs_two")
    var a = dial.connect(StatementCount(), False)
    var b = dial.connect(StatementCount(), False)
    var state = Held()
    var groups = OrderedMap[HostGroup]()
    _ = groups.insert("g1", _group(_names("hostkeeper", "web"), 300, _names("web=1.0")))
    _ = groups.insert("g2", _group(_names("hostkeeper", "db"), 100, _names("db=1.0")))
    _ = groups.insert("g3", _group(_names("hostkeeper", "cache"), 200, _names("cache=1.0")))
    var put = _held(groups)
    _commit(a, state, put)
    state = put^
    var last = 3
    assert_true(_numbers(server, "qs_two") == ["g1/web=1/1.0", "g2/db=2/1.0", "g3/cache=3/1.0"])
    var steps = List[String]()
    steps.append("a g2 db 2.0")
    steps.append("b g1 web 2.0")
    steps.append("a g3 cache 3.0")
    steps.append("b g2 db 3.0")
    for step in steps:
        var parts = step.split(" ")
        var next = state.copy()
        var group = next.host_groups.groups.get(String(parts[1])).value().copy()
        var grant = group.desired.get(String(parts[2])).value().copy()
        grant.version = Version.parse(String(parts[3]))
        _ = group.desired.insert(String(parts[2]), grant^)
        _ = next.host_groups.groups.insert(String(parts[1]), group^)
        if parts[0] == "a":
            _commit(a, state, next)
        else:
            _commit(b, state, next)
        state = next^
        var taken = _seq(server, "qs_two", String(parts[1]) + "/" + String(parts[2]))
        assert_true(taken > last)
        last = taken
    assert_true(
        _rows(server, "qs_two", "SELECT host_group || '/' || service FROM group_desired ORDER BY set_seq")
        == ["g1/web", "g3/cache", "g2/db"]
    )
    a.close()
    b.close()


# Proves: a start gives a number to each row a release before wrote or changed, in the order of that release's queue,
# above every number held (the sequence is raised to the highest first, whatever it stood at): rows with no number and rows
# whose version is not the one their number was taken for are numbered, the ungrouped ones first by service name, then each
# group's by its last change, its name, the package's place in its list (not its name) and its name; a row that kept its
# version keeps its number; the part's version moves on once; the numbers a load reads are the new ones; and a second start
# changes nothing.
# Catches: a row a release before changed that keeps a number from before its change, a number below one held (an order that
# puts the new row ahead of older sets), a queue order that differs from the one the release before had, and a start that
# moves the part's version when it has nothing to number.
def test_a_row_the_release_before_changed_is_restamped_in_queue_order(server: TestServer) raises:
    var dial = _clone(server, "qs_restamp")
    var session = dial.connect(StatementCount(), False)
    var groups = OrderedMap[HostGroup]()
    _ = groups.insert("g1", _group(_names("hostkeeper", "beta", "web", "api"), 300, _names("web=1.0")))
    _ = groups.insert("g2", _group(_names("hostkeeper", "db"), 100, _names("db=1.0")))
    var state = _held(groups)
    _commit(session, Held(), state)
    var plus = state.copy()
    plus.insert("abc", _service("1.0", 1), Registry())
    _commit(session, state, plus)
    var more = plus.copy()
    more.insert("zed", _service("1.0", 1), Registry())
    _commit(session, plus, more)
    var numbered = _numbers(server, "qs_restamp")
    assert_true(numbered == ["abc=3/1.0", "g1/web=1/1.0", "g2/db=2/1.0", "zed=4/1.0"])

    # The release before changes two versions and inserts rows with no number, with the sequence behind the numbers held.
    server.execute(
        "qs_restamp",
        "UPDATE group_desired SET version = '9.0' WHERE host_group = 'g2' AND service = 'db'; "
        "UPDATE desired SET version = '2.0' WHERE service = 'zed'; "
        "INSERT INTO group_desired (host_group, service, version, generation) VALUES "
        "('g1', 'api', '1.0', 1), ('g1', 'beta', '1.0', 1); "
        "INSERT INTO host_groups (name, generation, policy, by_name, at_unix) VALUES ('g0', 1, '{}', 'op', 50); "
        "INSERT INTO host_group_packages (host_group, service, position) VALUES ('g0', 'hostkeeper', 0), ('g0', 'cache', 1); "
        "INSERT INTO group_desired (host_group, service, version, generation) VALUES ('g0', 'cache', '1.0', 1); "
        "SELECT setval('desired_seq', 1)",
    )
    var moved_on = _version(server, "qs_restamp")
    assert_true(restamp(session))
    assert_true(
        _numbers(server, "qs_restamp")
        == [
            "abc=3/1.0",
            "g0/cache=6/1.0",
            "g1/api=9/1.0",
            "g1/beta=8/1.0",
            "g1/web=1/1.0",
            "g2/db=7/9.0",
            "zed=5/2.0",
        ]
    )
    assert_equal(_version(server, "qs_restamp"), moved_on + 1)
    session.batch("BEGIN")
    var seqs = read(session)
    session.batch("COMMIT")
    assert_equal(len(seqs), 7)
    assert_equal(seqs.get(Optional[String]("g1"), "api").value(), 9)
    assert_equal(seqs.get(Optional[String](), "zed").value(), 5)

    var after = _numbers(server, "qs_restamp")
    assert_false(restamp(session))
    assert_true(_numbers(server, "qs_restamp") == after)
    assert_equal(_version(server, "qs_restamp"), moved_on + 1)
    session.close()


# Proves: the statements that find the rows to number at start are two, the ungrouped services by name and each group's
# packages by the group's last change, its name, the package's place and its name.
# Catches: a queue order that is not the release before's.
def test_the_rows_to_number_are_found_in_the_order_of_the_release_before() raises:
    var queries = UNNUMBERED()
    assert_equal(len(queries), 2)
    assert_equal(
        queries[0],
        "SELECT NULL::text, service FROM desired WHERE set_seq IS NULL OR set_for IS DISTINCT FROM version ORDER BY service",
    )
    assert_equal(
        queries[1],
        'SELECT g.host_group, g.service FROM group_desired g JOIN host_groups h ON h."name" = g.host_group '
        "LEFT JOIN host_group_packages p ON p.host_group = g.host_group AND p.service = g.service "
        "WHERE g.set_seq IS NULL OR g.set_for IS DISTINCT FROM g.version "
        "ORDER BY h.at_unix, g.host_group, coalesce(p.position, 9223372036854775807), g.service",
    )


# Proves: a start whose numbering a statement refuses changes nothing and says why, and the session stays and numbers
# when the refusal is lifted; a start whose session the server ends meanwhile says it ended, also changes nothing, and
# the rollback that cannot be sent is not an error of its own.
# Catches: a start that leaves its transaction open on a session it keeps, and one that answers the rollback's failure in
# place of the statement's.
def test_a_start_that_fails_changes_nothing(server: TestServer) raises:
    var dial = _clone(server, "qs_fail")
    var session = dial.connect(StatementCount(), False)
    server.execute(
        "qs_fail",
        "INSERT INTO desired (service, version, max_updating, min_up) VALUES ('abc', '1.0', "
        '\'{"frontend":1,"storage":1,"daemon":2,"mac-daemon":2}\', \'{"storage":0,"frontend":0}\'); '
        "CREATE FUNCTION test_refuse() RETURNS trigger LANGUAGE plpgsql AS $$ "
        "BEGIN RAISE EXCEPTION 'the test refuses this numbering'; END $$; "
        "CREATE TRIGGER test_refuse BEFORE UPDATE ON desired FOR EACH ROW EXECUTE FUNCTION test_refuse()",
    )
    var refused = String()
    var closed = True
    try:
        _ = restamp(session)
    except fail:
        refused = String(fail)
        closed = fail.closed
    assert_equal(refused, "ERROR: the test refuses this numbering (SQLSTATE P0001)")
    assert_false(closed)
    assert_true(_numbers(server, "qs_fail") == ["abc=-/-"])
    server.execute("qs_fail", "DROP TRIGGER test_refuse ON desired")
    assert_true(restamp(session))
    var numbered = _numbers(server, "qs_fail")
    assert_equal(len(numbered), 1)
    assert_true(numbered[0].startswith("abc="))
    assert_true(numbered[0].endswith("/1.0"))
    assert_false(numbered[0].startswith("abc=-"))

    server.execute(
        "qs_fail",
        "INSERT INTO desired (service, version, max_updating, min_up) VALUES ('def', '1.0', "
        '\'{"frontend":1,"storage":1,"daemon":2,"mac-daemon":2}\', \'{"storage":0,"frontend":0}\'); '
        "CREATE FUNCTION test_end() RETURNS trigger LANGUAGE plpgsql AS $$ "
        "BEGIN PERFORM pg_terminate_backend(pg_backend_pid()); RETURN NEW; END $$; "
        "CREATE TRIGGER test_end BEFORE UPDATE ON desired FOR EACH ROW EXECUTE FUNCTION test_end()",
    )
    var ended = String()
    try:
        _ = restamp(session)
    except fail:
        ended = String(fail)
    assert_true(ended.byte_length() > 0)
    server.execute("qs_fail", "DROP TRIGGER test_end ON desired")
    # The number a refused start took is not given back (a sequence is not rolled back), so abc keeps the one it was given.
    assert_equal(String(",").join(_numbers(server, "qs_fail")), "abc=2/1.0,def=-/-")


def _prefix(count: Int) -> List[Shipped]:
    var out = List[Shipped]()
    var all = shipped()
    for i in range(count):
        out.append(all[i].copy())
    return out^


# Proves (B8, both ways, for `0026`): the release before's runner (migrations `0001` to `0025`) accepts a database this
# release migrated and numbered rows in, runs nothing, and takes the coordinator's lock once this release's sessions are
# gone; this release, run on a database the release before migrated and wrote groups and services into, runs `0026` and
# numbers those rows at start, the ungrouped service first, each with the version it was taken for.
# Catches: a `0026` marked `refuse`, which would turn a rollback into a restore, and a start on the release before's rows
# that leaves them with no number.
def test_the_release_before_runs_on_a_database_with_0026_and_this_one_on_its(server: TestServer) raises:
    var dial = _clone(server, "qs_before")
    var session = dial.connect(StatementCount(), False)
    _commit(session, Held(), _held(_web_group("web=1.0")))
    session.close()
    assert_equal(_seq(server, "qs_before", "g1/web"), 1)
    var runner = MigrateSession(dial.connect(StatementCount(), False))
    var ran = apply(runner, checked(_prefix(25)))
    assert_equal(len(ran), 0)
    var client = runner^.into_session()
    assert_true(try_lock(client))
    client.close()

    server.create_database("qs_old")
    server.execute("postgres", 'ALTER DATABASE "qs_old" SET search_path TO hostkeeper')
    var old = _dial(server, "qs_old").connect(StatementCount(), False)
    var old_runner = MigrateSession(old^)
    _ = apply(old_runner, checked(_prefix(25)))
    server.execute(
        "qs_old",
        "INSERT INTO host_groups (name, generation, policy, by_name, at_unix) VALUES ('g1', 1, '{}', 'op', 300); "
        "INSERT INTO host_group_packages (host_group, service, position) VALUES ('g1', 'hostkeeper', 0), ('g1', 'web', 1); "
        "INSERT INTO group_desired (host_group, service, version, generation) VALUES ('g1', 'web', '1.0', 1); "
        "INSERT INTO desired (service, version, max_updating, min_up) VALUES ('abc', '1.0', "
        '\'{"frontend":1,"storage":1,"daemon":2,"mac-daemon":2}\', \'{"storage":0,"frontend":0}\')',
    )
    var ran_now = apply(old_runner, checked(shipped()))
    assert_equal(len(ran_now), 10)
    var migrated = old_runner^.into_session()
    assert_true(restamp(migrated))
    assert_true(_numbers(server, "qs_old") == ["abc=1/1.0", "g1/web=2/1.0"])
    migrated.batch("BEGIN")
    assert_equal(len(read(migrated)), 2)
    migrated.batch("COMMIT")
    migrated.close()


# Proves: the numbers are in memory only: a desired state read from the rows holds them (`Held.seqs`, by `desired_of` plus
# the numbers a load reads), and the desired state's own file text holds none, so an older build reads it.
# Catches: a number written into the state file, which its strict reader refuses.
def test_the_numbers_are_not_written_to_the_state_file(server: TestServer) raises:
    var dial = _clone(server, "qs_file")
    var session = dial.connect(StatementCount(), False)
    var state = _held(_web_group("web=1.0"))
    _commit(session, Held(), state)
    session.batch("BEGIN")
    var seqs = read(session)
    session.batch("COMMIT")
    assert_equal(len(seqs), 1)
    var loaded = state.copy()
    loaded.seqs = seqs^
    assert_equal(len(loaded.seqs), 1)
    var text = encode(loaded, Optional[String]())
    assert_false("set_seq" in text)
    assert_false("seqs" in text)
    assert_true(parse_file(text, Optional[String]()) == state)
    session.close()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_a_commit_names_the_versions_it_sets_and_one_statement_each()
    test_a_commit_numbers_only_the_versions_it_sets(server)
    test_two_coordinators_take_one_series_of_numbers(server)
    test_a_row_the_release_before_changed_is_restamped_in_queue_order(server)
    test_the_rows_to_number_are_found_in_the_order_of_the_release_before()
    test_a_start_that_fails_changes_nothing(server)
    test_the_release_before_runs_on_a_database_with_0026_and_this_one_on_its(server)
    test_the_numbers_are_not_written_to_the_state_file(server)
    server.stop()
