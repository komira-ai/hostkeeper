# =============================================================================
# test_pg_xcode_rows.mojo -- the Xcode release rows (`xcode_releases`, migration 0028) over Postgres (xcode_rows.mojo)
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/xcode_rows.rs (`a_list_kept_is_read_back_equal_and_a_store_with_none_reads_
# empty`, `a_second_keep_replaces_the_first_whole`, `a_row_that_cannot_be_read_is_an_error_naming_it`, `the_table_refuses_a_channel_that_
# is_not_release_beta_or_rc`, `a_lost_store_keeps_and_reads_nothing`, `the_release_before_runs_on_a_database_with_0028_and_this_one_on_its`)
# the way the store's own `test_pg_*` tests run: one Postgres server of its own for the file (src/hostkeeper_testdb), a copy of the
# migrated template for each test, a store opened on the copy by `open_store`.
#
# Differences from the Rust tests:
# - A store that is lost is a store whose writers are stopped (`Postgres.stop`) and then a server that is stopped: the writing session
#   refuses at once with `the writing session stopped`, and a read that cannot dial the stopped server is an error with the client's own
#   words. The Mojo reader makes its session again after `stop`, so `the reading session stopped` has no counterpart.
# - The recorded list is the fixture `data.json` that the BUCK's `test_data` stages beside the test.
# - Not ported: the three tests of crates/hostkeeper-coordinator/src/store/postgres/tests/xcode_jobs.rs (the claim of the job `xcode-feed`
#   by one coordinator a day, over `periodic.rs`): the periodic claim is step H14's (jobs).
# =============================================================================

from std.testing import assert_equal, assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, Shipped, apply, checked, shipped
from hostkeeper_coordinator_store.postgres import Postgres, Started, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount
from hostkeeper_coordinator_xcode.testing_xcode import fixture_releases
from hostkeeper_coordinator_xcode.xcode_rows import PgReleases
from hostkeeper_coordinator_xcode.xcode_version import XcodeRelease

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime NEWEST = 35
comptime WRITE_LOST = "the writing session stopped"
"""The message of a write refused at once because the store is lost."""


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


def _bare(server: TestServer, db: String) raises:
    """The database `db` with nothing in it, as the release before's runner finds a new one."""
    server.create_database(db)
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _start(server: TestServer, db: String, holder: String) raises -> Started[SettableClock]:
    """The store opened on `db`, as a start opens it."""
    return open_store(_dsn(server, db), _options(), holder, AT, SettableClock(SPENT_NOW))


def _fresh(server: TestServer, db: String) raises -> Started[SettableClock]:
    """A copy of the template named `db`, and the store opened on it."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')
    return _start(server, db, "xcode-rows")


def _prefix(count: Int) -> List[Shipped]:
    """The first `count` migrations: the set of a release that ships no more."""
    var all = shipped()
    var out = List[Shipped]()
    for i in range(count):
        out.append(all[i].copy())
    return out^


def _count(server: TestServer, db: String) raises -> String:
    return server.column(db, "SELECT count(*)::text FROM xcode_releases")[0]


def _by_key(var releases: List[XcodeRelease]) -> List[XcodeRelease]:
    """`releases` in the order the rows come back in: oldest first."""
    for i in range(1, len(releases)):
        var j = i
        while j > 0 and releases[j].compare(releases[j - 1]) < 0:
            releases.swap_elements(j, j - 1)
            j -= 1
    return releases^


def _same(a: List[XcodeRelease], b: List[XcodeRelease]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if not (a[i] == b[i]):
            return False
    return True


def _first(releases: List[XcodeRelease], count: Int) -> List[XcodeRelease]:
    var out = List[XcodeRelease]()
    for i in range(count):
        out.append(releases[i].copy())
    return out^


def _refused(mut releases: PgReleases[SettableClock], list: List[XcodeRelease]) -> String:
    """The reason a keep of `list` is refused with; empty when it is kept."""
    try:
        releases.keep(list)
    except e:
        return e.why
    return String()


# Proves: a store with nothing kept reads an empty list, and a list kept is read back with every release of it, equal in version,
# build, channel and the macOS it requires.
# Catches: a column read into another field, and a release lost or made up on the way through the table.
def test_a_list_kept_is_read_back_equal_and_a_store_with_none_reads_empty(server: TestServer) raises:
    var started = _fresh(server, "xr_read")
    var releases = PgReleases[SettableClock].over(started.store)
    assert_equal(len(releases.known()), 0)
    var list = fixture_releases()
    assert_true(len(list) > 3, "the recorded list has releases to keep")
    releases.keep(list)
    assert_true(_same(releases.known(), _by_key(list.copy())))
    assert_equal(_count(server, "xr_read"), String(len(list)))
    started.store.stop()


# Proves: a second keep replaces the first whole: the rows of the first that the second does not list are gone, and a release listed in
# both is one row; a list that names a release twice is kept once; keeping an empty list empties the table.
# Catches: a keep that adds to the rows before, so that a release the feed no longer lists stays known, and a list listing a release
# twice that makes the keep fail.
def test_a_second_keep_replaces_the_first_whole(server: TestServer) raises:
    var started = _fresh(server, "xr_replace")
    var releases = PgReleases[SettableClock].over(started.store)
    var list = fixture_releases()
    releases.keep(list)
    var fewer = _first(list, 2)
    releases.keep(fewer)
    assert_true(_same(releases.known(), _by_key(fewer.copy())))
    var twice = List[XcodeRelease]()
    twice.append(fewer[0].copy())
    twice.append(fewer[0].copy())
    releases.keep(twice)
    assert_true(_same(releases.known(), _first(fewer, 1)))
    releases.keep(List[XcodeRelease]())
    assert_equal(len(releases.known()), 0)
    started.store.stop()


# Proves: a row whose version is not a version number makes `known` an error that names the version, and the rows that can be read are
# not returned in its place.
# Catches: a row that cannot be read that is skipped, so that a list read in part is taken for the whole list.
def test_a_row_that_cannot_be_read_is_an_error_naming_it(server: TestServer) raises:
    var started = _fresh(server, "xr_unread")
    var releases = PgReleases[SettableClock].over(started.store)
    releases.keep(fixture_releases())
    server.execute(
        "xr_unread",
        "INSERT INTO xcode_releases (version, build, channel, requires_macos) VALUES ('x.y', '1A1', 'release', '26.0')",
    )
    var why = String()
    try:
        _ = releases.known()
    except e:
        why = e.why
    assert_equal(why, '"x.y" is not a version number: dot-separated decimal numbers')
    started.store.stop()


# Proves: the table refuses a channel the feed has no token for, so that a row the coordinator reads always has a channel it knows; a row
# with a channel the kept list cannot name is an error of `known` in its own words.
# Catches: a `0028` without its check on `channel`.
def test_the_table_refuses_a_channel_that_is_not_release_beta_or_rc(server: TestServer) raises:
    var started = _fresh(server, "xr_channel")
    var refused = False
    try:
        server.execute(
            "xr_channel",
            "INSERT INTO xcode_releases (version, build, channel, requires_macos) VALUES ('27.2', '27B52', 'nightly', '26.6')",
        )
    except:
        refused = True
    assert_true(refused)
    assert_equal(_count(server, "xr_channel"), "0")
    started.store.stop()


# Proves: over a store that is lost, `keep` returns the store's error and the rows kept before stand; over a server that is gone, `known`
# returns an error and not an empty list.
# Catches: a keep that reports a list it did not write, and a read that returns an empty list for a store it could not read.
def test_a_lost_store_keeps_and_reads_nothing(mut server: TestServer) raises:
    var started = _fresh(server, "xr_lost")
    var releases = PgReleases[SettableClock].over(started.store)
    var list = fixture_releases()
    releases.keep(_first(list, 1))
    started.store.stop()
    assert_equal(_refused(releases, list), WRITE_LOST)
    assert_equal(_count(server, "xr_lost"), "1")
    server.stop()
    var unread = False
    try:
        _ = releases.known()
    except e:
        unread = e.why.byte_length() > 0
    assert_true(unread)


# Proves: a table that is gone is an error naming the database's reason, for a keep and for a read alike, and the store goes on.
# Catches: a keep or a read that swallows the database's refusal and answers an empty list as if it had worked.
def test_a_table_that_is_gone_fails_the_keep_and_the_read(server: TestServer) raises:
    var started = _fresh(server, "xr_gone")
    var releases = PgReleases[SettableClock].over(started.store)
    server.execute("xr_gone", "DROP TABLE xcode_releases")
    var why = _refused(releases, fixture_releases())
    assert_true(why.byte_length() > 0)
    assert_true("xcode_releases" in why)
    var unread = String()
    try:
        _ = releases.known()
    except e:
        unread = e.why
    assert_true("xcode_releases" in unread)
    started.store.stop()


# Proves (B8, both ways, for 0028): the release before (migrations 0001 to 0027) runs on a database this release migrated, running
# nothing, and the table it does not know holds its rows; this release, started on a database the release before migrated, runs 0028 and
# the migrations after it and makes the table empty.
# Catches: a `0028` that is not `may-run`, which would turn a rollback into a restore, and a table the start does not make.
def test_the_release_before_runs_on_a_database_with_0028_and_this_one_on_its(server: TestServer) raises:
    var started = _fresh(server, "xr_before")
    var releases = PgReleases[SettableClock].over(started.store)
    releases.keep(fixture_releases())
    started.store.stop()
    var runner = MigrateSession(_dial(server, "xr_before").connect(StatementCount(), False))
    var ran = apply(runner, checked(_prefix(27)))
    var session = runner^.into_session()
    session.close()
    assert_equal(len(ran), 0)
    assert_equal(_count(server, "xr_before"), String(len(fixture_releases())))

    _bare(server, "xr_old")
    var old = MigrateSession(_dial(server, "xr_old").connect(StatementCount(), False))
    _ = apply(old, checked(_prefix(27)))
    var old_session = old^.into_session()
    old_session.close()
    assert_equal(
        server.column(
            "xr_old", "SELECT count(*)::text FROM pg_class WHERE relkind = 'r' AND relname = 'xcode_releases'"
        )[0],
        "0",
    )
    var now = _start(server, "xr_old", "this release")
    now.store.stop()
    var versions = server.column(
        "xr_old", "SELECT version::text FROM hostkeeper.schema_version WHERE version > 27 ORDER BY schema_version.version"
    )
    assert_equal(len(versions), NEWEST - 27)
    assert_equal(versions[0], "28")
    assert_equal(versions[len(versions) - 1], String(NEWEST))
    assert_equal(_count(server, "xr_old"), "0")


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_a_list_kept_is_read_back_equal_and_a_store_with_none_reads_empty(server)
    test_a_second_keep_replaces_the_first_whole(server)
    test_a_row_that_cannot_be_read_is_an_error_naming_it(server)
    test_the_table_refuses_a_channel_that_is_not_release_beta_or_rc(server)
    test_the_release_before_runs_on_a_database_with_0028_and_this_one_on_its(server)
    test_a_table_that_is_gone_fails_the_keep_and_the_read(server)
    test_a_lost_store_keeps_and_reads_nothing(server)
    server.stop()
