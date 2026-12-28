# =============================================================================
# test_pg_releases.mojo -- the releases of a desired state, the registry of package repositories and the write records of the
# services over the Postgres store: the rows a commit writes, how a start reads them back, what a start refuses, and the
# release before this one on a database this release migrated.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/releases.rs (`a_release_is_one_row_with_its_targets_and_no_
# digest_without_an_index`, `a_release_with_an_index_keeps_its_digest_and_the_table_checks_it`, `a_committed_release_loads_
# back_equal`, `a_row_whose_targets_do_not_read_stops_the_start_naming_service_and_version`, `a_commit_that_does_not_change_
# a_release_leaves_its_row_alone`, `a_release_costs_one_row_and_an_unchanged_commit_costs_nothing`, `the_release_before_runs_
# on_a_database_with_a_release_and_reads_the_third_form`, the table half of `the_previous_coordinators_reader_starts_on_a_
# table_holding_a_repository_entry`), repositories.rs (`a_registry_is_a_row_per_repository_and_one_generation_row`,
# `a_commit_writes_only_the_rows_that_changed`, `a_registry_loads_back_equal_and_its_generation_survives_the_last_removal`,
# `the_tables_refuse_what_the_registry_cannot_hold`, `a_row_that_does_not_read_stops_the_start_naming_the_repository`,
# `a_private_entry_loads_back_from_its_row`, `the_release_before_starts_on_a_database_with_0007_and_this_one_on_its`) and the
# store half of generations.rs (`an_accepted_write_raises_the_generation_even_for_an_identical_set`, `the_write_id_and_the_
# replaced_state_come_back_in_the_record`).
#
# Differences from the Rust tests:
# - `DesiredStore`, the coordinator's `Releases` and `Repositories` services and `Converge` are not part of this package: a set
#   is a commit of the store of the desired state before it and after it, which the test builds, and the answers a service
#   gives (`generation_conflict`, the record a set answers) are the coordinator's. The tests of generations.rs that need the
#   service (`a_stale_if_generation_is_refused_generation_conflict_and_changes_nothing`) and
#   `a_release_set_through_the_coordinator_is_served_again_after_a_restart`, `a_repository_put_through_the_coordinator_is_
#   served_again_after_a_restart` are not ported; what they rest on (the rows, and the restart's load) is tested here.
# - The previous coordinator's reader (`releases::of_by`, `state::desired_of` over the first tables) is a test-only reader of
#   the Rust crate that is not ported: the release before's runner is judged as in Rust, and the database it finds is read by
#   this release's load, which holds what the release before's load holds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.conformance_data import komira
from hostkeeper_coordinator_store.database_error import DatabaseError
from hostkeeper_coordinator_store.desired import Desired, Held as DesiredHeld
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import ApplyError, Retry, Shipped, apply, checked, shipped
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.postgres import Postgres, Started, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.registry import Digest, Registry as DigestRegistry
from hostkeeper_coordinator_store.releases import Release
from hostkeeper_coordinator_store.repositories import Kept, Registry as RepositoryRegistry
from hostkeeper_coordinator_store.role_limits import RoleLimits
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount
from hostkeeper_coordinator_store.write_record import Replaced, WriteId, WriteRecord
from hostkeeper_proto.release import Repository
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


def _nines() -> String:
    var out = String()
    for _ in range(64):
        out += "9"
    return out^


def _fill(c: String) -> String:
    var out = String()
    for _ in range(64):
        out += c
    return out^


def _entry(installer: String, c: String) -> String:
    """A target of `installer` whose artifact's digest is all `c`, with an attestation and the manifest of its kind."""
    var manifest = String()
    if installer == "hostkeeper-archive":
        manifest = '{"minHostkeeper":"0.4.0"}'
    else:
        var package = String()
        if installer == "deb" or installer == "rpm":
            package = '"package":"web",'
        manifest = (
            String("{")
            + package
            + '"hook":{"command":["bin/web","update-hook"],"timeoutSecs":{"cutover":"10","verify":"20","rollback":"30",'
            '"cleanup":"40"},"verifyDeadlineSecs":"50"},"run":["web.service"],"minHostkeeper":"0.4.0",'
            '"installerBounds":{"stageSecs":"60","activateSecs":"120","removeSecs":"300"}}'
        )
    return (
        String('{"installer":"')
        + installer
        + '","locations":[{"store":"github","locator":"example-org/web/releases/download/v2.0/web-'
        + installer
        + '"}],"digest":"'
        + _fill(c)
        + '","bytes":"4096","attestation":{"digest":"'
        + _fill("e")
        + '","bytes":"7311","locations":[{"store":"github","locator":"example-org/web/releases/download/v2.0/web.sigstore.json"}]},'
        + '"manifest":'
        + manifest
        + "}"
    )


def _targets() raises -> JsonValue:
    """Targets of two platforms, the first with three entries in an order that is not alphabetical."""
    return parse_document(
        String('{"linux-x86_64":{"entries":[')
        + _entry("tarball", "b")
        + ","
        + _entry("deb", "a")
        + ","
        + _entry("rpm", "f")
        + ']},"macos-arm64":{"entries":['
        + _entry("tarball", "c")
        + "]}}"
    )


def _arm_targets() raises -> JsonValue:
    return parse_document(
        String('{"linux-arm64":{"entries":[') + _entry("tarball", "e") + "," + _entry("deb", "d") + "]}}"
    )


def _release(targets: JsonValue, index: Optional[Digest]) raises -> Release:
    return Release.new(targets, index.copy())


def _no_index() -> Optional[Digest]:
    return Optional[Digest]()


def _held(version: String, up: Int, var releases: OrderedMap[Release]) raises -> DesiredHeld:
    """The state of `web` at `version` holding `releases`."""
    var held = DesiredHeld()
    held.insert(
        "web",
        Desired.parse(String('{"version":"') + version + '","min_up":{"daemon":' + String(up) + "}}"),
        DigestRegistry(),
    )
    if len(releases) > 0:
        _ = held.releases.insert("web", releases^)
    return held^


def _book(version: String, release: Release) -> OrderedMap[Release]:
    var book = OrderedMap[Release]()
    _ = book.insert(version, release.copy())
    return book^


def _book_of(first_version: String, first: Release, second_version: String, second: Release) -> OrderedMap[Release]:
    var book = OrderedMap[Release]()
    _ = book.insert(first_version, first.copy())
    _ = book.insert(second_version, second.copy())
    return book^


def _commit_desired(store: Postgres[SettableClock], before: DesiredHeld, after: DesiredHeld) raises:
    var change = Commit()
    change.desired = Optional[Pair[DesiredHeld]](Pair[DesiredHeld](before.copy(), after.copy()))
    store.commit(change)


def _release_rows(server: TestServer, db: String) raises -> String:
    return _col(
        server,
        db,
        "SELECT service || ' ' || version || ' ' || coalesce(release_index_digest, '-') FROM releases ORDER BY service, version",
    )


def _digests(server: TestServer, db: String) raises -> String:
    return _col(server, db, "SELECT coalesce(release_index_digest, '-') FROM releases ORDER BY service, version")


# Proves: a release committed with its desired state is one row of `releases`, keyed by service and version, whose `targets` is
# the JSON the releases file holds for it and whose `release_index_digest` is `NULL` for a set without an index; the desired
# state beside it has neither a `release_digest` nor a `release_index`, and the registry of digests has no row.
# Catches: a release written into the columns an older coordinator reads, or a digest stored for a release that has no index.
def test_a_release_is_one_row_with_its_targets_and_no_digest_without_an_index(server: TestServer) raises:
    var started = _fresh(server, "rel_row", "coordinator")
    var release = _release(_targets(), _no_index())
    var after = _held("2.0", 0, _book("2.0", release))
    _commit_desired(started.store, started.loaded.desired, after)
    assert_equal(_one(server, "rel_row", "SELECT count(*)::text FROM releases"), "1")
    assert_equal(_one(server, "rel_row", "SELECT service || ' ' || version FROM releases"), "web 2.0")
    var stored = _one(server, "rel_row", "SELECT targets::text FROM releases")
    var read = Release.read(parse_document(String('{"targets":') + stored + "}"))
    assert_true(read == release)
    assert_equal(_one(server, "rel_row", "SELECT count(*)::text FROM releases WHERE release_index_digest IS NULL"), "1")
    assert_equal(
        _one(
            server,
            "rel_row",
            "SELECT count(*)::text FROM desired WHERE service = 'web' AND release_digest IS NULL AND release_index IS NULL",
        ),
        "1",
    )
    assert_equal(_one(server, "rel_row", "SELECT count(*)::text FROM desired_digests"), "0")
    started.store.stop()


# Proves: a release set with an index keeps that index's digest in `release_index_digest`, and the table refuses a digest that
# is not 64 lower-case hex characters.
# Catches: the digest lost on the way to the table, or a malformed one accepted.
def test_a_release_with_an_index_keeps_its_digest_and_the_table_checks_it(server: TestServer) raises:
    var started = _fresh(server, "rel_index", "coordinator")
    var digest = Optional[Digest](Digest.parse(_nines()))
    var after = _held("2.0", 0, _book("2.0", _release(_targets(), digest^)))
    _commit_desired(started.store, started.loaded.desired, after)
    assert_equal(_digests(server, "rel_index"), _nines())
    server.execute("rel_index", "INSERT INTO releases (service, version, targets) VALUES ('web', '3.0', '{}')")
    assert_true(
        _refuses(
            server,
            "rel_index",
            "INSERT INTO releases (service, version, targets, release_index_digest) VALUES ('web', '3.1', '{}', 'ABC')",
        )
    )
    started.store.stop()


# Proves: a release committed is loaded back equal (the same entries in the same order, the same index digest) by a store
# opened again on the database, and the state beside it loads as it was.
# Catches: a release that comes back with its entries reordered, its digest lost, or on another version.
def test_a_committed_release_loads_back_equal(server: TestServer) raises:
    var started = _fresh(server, "rel_back", "first")
    var with_index = _release(_targets(), Optional[Digest](Digest.parse(_nines())))
    var without = _release(_arm_targets(), _no_index())
    var first = _held("2.0", 0, _book("2.0", with_index))
    _commit_desired(started.store, started.loaded.desired, first)
    var second = _held("2.1", 0, _book_of("2.0", with_index, "2.1", without))
    _commit_desired(started.store, first, second)
    started.store.stop()

    var again = _start(server, "rel_back", "second")
    var book = again.loaded.desired.releases.get("web")
    assert_true(Bool(book))
    assert_equal(len(book.value()), 2)
    assert_equal(book.value().key_at(0), "2.0")
    assert_equal(book.value().key_at(1), "2.1")
    assert_true(book.value().value_at(0) == with_index)
    assert_true(book.value().value_at(1) == without)
    var state = again.loaded.desired.desired.get("web")
    assert_equal(state.value().version.as_str(), "2.1")
    assert_false(Bool(state.value().release_digest))
    assert_false(Bool(state.value().release_index))
    again.store.stop()


# Proves: a row of `releases` whose targets do not read stops the start, with the text that names the service and the version
# of the row, and a row whose targets hold a field this build does not know loads and keeps the field when the release is
# written back.
# Catches: a start that serves a state with a release it cannot read, an error that does not say which row, or a field of a
# newer release dropped on the way through.
def test_a_row_whose_targets_do_not_read_stops_the_start_naming_service_and_version(server: TestServer) raises:
    var started = _fresh(server, "rel_unread", "first")
    started.store.stop()
    server.execute(
        "rel_unread",
        "INSERT INTO releases (service, version, targets) VALUES ('web', '2.0', '{\"linux-x86_64\": 5}')",
    )
    var refused = _start_error(server, "rel_unread", "second")
    assert_equal(
        String(refused),
        "database:releases: the desired state is malformed: the row web 2.0: the list of linux-x86_64 does not read",
    )
    server.execute("rel_unread", "DELETE FROM releases")
    server.execute(
        "rel_unread",
        "INSERT INTO releases (service, version, targets) VALUES ('web', '2.0', "
        '\'{"linux-x86_64": {"entries": [{"installer": "tarball", "future": 7}]}}\')',
    )
    var third = _start(server, "rel_unread", "third")
    var kept = third.loaded.desired.releases.get("web").value().get("2.0").value().copy()
    assert_true('"future":7' in write_text(kept.targets))
    third.store.stop()


# Proves: a commit that changes only a service's limits, or sets another version, writes no row of `releases` for a release
# already stored: a row changed by hand survives both.
# Catches: every commit rewriting the whole table, which would replace a release that is meant to be written once.
def test_a_commit_that_does_not_change_a_release_leaves_its_row_alone(server: TestServer) raises:
    var started = _fresh(server, "rel_alone", "coordinator")
    var release = _release(_targets(), _no_index())
    var first = _held("2.0", 0, _book("2.0", release))
    _commit_desired(started.store, started.loaded.desired, first)
    server.execute(
        "rel_alone", "UPDATE releases SET release_index_digest = '" + _fill("7") + "' WHERE version = '2.0'"
    )
    # The same version again with other limits, the release as it was: the release stays as it is.
    var limits = _held("2.0", 1, _book("2.0", release))
    _commit_desired(started.store, first, limits)
    assert_equal(_digests(server, "rel_alone"), _fill("7"))
    # Another version with its own release: the row of the first is not rewritten.
    var next = _held("2.1", 1, _book_of("2.0", release, "2.1", release))
    _commit_desired(started.store, limits, next)
    assert_equal(_digests(server, "rel_alone"), _fill("7") + ",-")
    started.store.stop()


# Proves: a commit that sets a version with a release runs one more statement than the same set without one (the row), and a
# commit whose release is already stored runs no more than one without a release (the row is not written again).
# Catches: a release written twice, or a set that writes the table when it has no release.
def test_a_release_costs_one_row_and_an_unchanged_release_costs_nothing(server: TestServer) raises:
    var started = _fresh(server, "rel_cost", "coordinator")
    var release = _release(_targets(), _no_index())
    var store = started.store.copy()
    var before = store.statements()
    var first_state = _held("1.0", 0, OrderedMap[Release]())
    _commit_desired(store, started.loaded.desired, first_state)
    assert_true(store.statements() - before > 0)
    # A set of a version of a service that exists, with no release: what a set costs.
    before = store.statements()
    var plain_state = _held("2.0", 0, OrderedMap[Release]())
    _commit_desired(store, first_state, plain_state)
    var plain = store.statements() - before
    before = store.statements()
    var with_state = _held("3.0", 0, _book("3.0", release))
    _commit_desired(store, plain_state, with_state)
    var spent = store.statements() - before
    # The same release kept, with other limits: the release's row is not written again.
    before = store.statements()
    var again_state = _held("3.0", 1, _book("3.0", release))
    _commit_desired(store, with_state, again_state)
    var again = store.statements() - before
    before = store.statements()
    var plain_again_state = _held("3.0", 2, _book("3.0", release))
    _commit_desired(store, again_state, plain_again_state)
    var plain_again = store.statements() - before
    assert_true(plain > 0)
    assert_equal(spent, plain + 1)
    assert_equal(again, plain_again)
    store.stop()


# Proves: `0004` does not stop the release before it (the first three migrations, the desired tables `desired` and
# `desired_digests` only) on a database this release migrated and holding a release: its runner is refused naming `0008`, the
# first migration after its own that says `refuse`, not `0004`, which says `may-run`; the database keeps every migration; and
# the version set with targets has neither a package digest nor an index and no digest in the registry.
# Catches: a release that makes the previous coordinator refuse to start, or a release stored where the previous coordinator
# would read it as a package digest or an index.
def test_the_release_before_runs_on_a_database_with_a_release_and_reads_the_third_form(server: TestServer) raises:
    var started = _fresh(server, "rel_before", "this release")
    var after = _held("2.0", 0, _book("2.0", _release(_targets(), _no_index())))
    _commit_desired(started.store, started.loaded.desired, after)
    started.store.stop()
    assert_equal(_one(server, "rel_before", "SELECT count(*)::text FROM releases"), "1")

    var runner = MigrateSession(_dial(server, "rel_before").connect(StatementCount(), False))
    var ran = String()
    var set1 = checked(_prefix(3))
    try:
        _ = apply(runner, set1)
    except error:
        assert_true(error.kind == ApplyError.NEWER)
        ran = String(error)
    var _s_runner1 = runner^.into_session()
    _s_runner1.close()
    assert_equal(ran, "the database's schema is newer than this coordinator (migration 8, host_groups)")
    assert_equal(_versions(server, "rel_before"), _range(1, NEWEST))
    assert_equal(
        _one(
            server,
            "rel_before",
            "SELECT version || ' ' || coalesce(release_digest, '-') || ' ' || (release_index IS NULL)::text FROM desired"
            " WHERE service = 'web'",
        ),
        "2.0 - true",
    )
    assert_equal(_one(server, "rel_before", "SELECT count(*)::text FROM desired_digests"), "0")


# Proves: a release whose entries name a repository and a package version (an `apt` entry with no location) is stored with
# both keys in its row and loaded back equal by the release that wrote it.
# Catches: a row with a repository entry that is read back without the two keys.
def test_a_release_with_a_repository_entry_is_kept_with_its_two_keys(server: TestServer) raises:
    var started = _fresh(server, "rel_repo", "this release")
    var targets = parse_document(
        '{"linux-x86_64":{"entries":[{"installer":"apt","digest":"'
        + _fill("a")
        + '","bytes":"4096","repository":"komira","packageVersion":"1:1.6.0-1"}]}}'
    )
    var release = _release(targets, _no_index())
    var after = _held("2.0", 0, _book("2.0", release))
    _commit_desired(started.store, started.loaded.desired, after)
    started.store.stop()
    var stored = _one(server, "rel_repo", "SELECT targets::text FROM releases")
    assert_true('"packageVersion": "1:1.6.0-1"' in stored)
    assert_true('"repository": "komira"' in stored)
    var again = _start(server, "rel_repo", "this release again")
    assert_true(again.loaded.desired.releases.get("web").value().get("2.0").value() == release)
    again.store.stop()


# The registry of repositories.


def _repo(seed: UInt8, name: String, uri: String, suite: String) raises -> Repository:
    """The repository `name` at `uri` with the suite `suite`, signed by the key of `seed`."""
    var repository = komira(seed)
    repository.name = name.copy()
    repository.uri = uri.copy()
    var suites = List[String]()
    suites.append(suite.copy())
    repository.suites = suites^
    return repository^


def _registry(generation: UInt64, entries: List[Kept]) raises -> RepositoryRegistry:
    var map = OrderedMap[Kept]()
    for kept in entries:
        _ = map.insert(kept.repository.name, kept.copy())
    return RepositoryRegistry.new(generation, map^)


def _with_registry(registry: RepositoryRegistry) -> DesiredHeld:
    var held = DesiredHeld()
    held.repositories = registry.copy()
    return held^


def _kept(repository: Repository, generation: UInt64) -> List[Kept]:
    var out = List[Kept]()
    out.append(Kept(repository.copy(), generation))
    return out^


def _repository_rows(server: TestServer, db: String) raises -> String:
    return _col(
        server, db, "SELECT name || ':' || (record->>'generation') FROM repositories ORDER BY name"
    )


def _generation_rows(server: TestServer, db: String) raises -> String:
    return _col(server, db, "SELECT id::text || ':' || generation::text FROM repository_generation")


# Proves: a registry committed is one row of `repositories` per repository, keyed by its name, whose `record` is the JSON the
# repositories file holds for it, and one row of `repository_generation` holding the registry's generation; a database that
# holds no registry has neither.
# Catches: a repository written into a table an older coordinator reads, a generation that is not kept, or a row for the empty
# registry.
def test_a_registry_is_a_row_per_repository_and_one_generation_row(server: TestServer) raises:
    var started = _fresh(server, "repo_rows", "coordinator")
    assert_equal(_repository_rows(server, "repo_rows"), "")
    assert_equal(_generation_rows(server, "repo_rows"), "")
    var first = _with_registry(_registry(1, _kept(komira(1), 1)))
    _commit_desired(started.store, started.loaded.desired, first)
    var entries = _kept(komira(1), 1)
    entries.extend(_kept(_repo(2, "spare", "https://spare.example.com/", "x"), 2))
    var second = _with_registry(_registry(2, entries))
    _commit_desired(started.store, first, second)
    assert_equal(_repository_rows(server, "repo_rows"), "komira:1,spare:2")
    assert_equal(_generation_rows(server, "repo_rows"), "1:2")
    var stored = _one(server, "repo_rows", "SELECT record::text FROM repositories WHERE name = 'komira'")
    assert_true(Kept.from_json(parse_document(stored)) == Kept(komira(1), 1))
    started.store.stop()


# Proves: a commit writes only the rows that differ: a repository put over another leaves the other's row as it was (a mark put
# into it by hand is still there), and a repository put again replaces its own row.
# Catches: a commit that rewrites every repository, keyrings included, at every change.
def test_a_commit_writes_only_the_rows_that_changed_in_the_registry(server: TestServer) raises:
    var started = _fresh(server, "repo_changed", "coordinator")
    var first = _with_registry(_registry(1, _kept(komira(1), 1)))
    _commit_desired(started.store, started.loaded.desired, first)
    server.execute("repo_changed", "UPDATE repositories SET record = jsonb_set(record, '{mark}', '1')")
    var spare = _repo(2, "spare", "https://spare.example.com/", "x")
    var entries = _kept(komira(1), 1)
    entries.extend(_kept(spare, 2))
    var second = _with_registry(_registry(2, entries))
    _commit_desired(started.store, first, second)
    assert_equal(
        _col(
            server,
            "repo_changed",
            "SELECT CASE WHEN record ? 'mark' THEN 't' ELSE 'f' END FROM repositories ORDER BY name",
        ),
        "t,f",
    )
    var again = _kept(komira(3), 3)
    again.extend(_kept(spare, 2))
    var third = _with_registry(_registry(3, again))
    _commit_desired(started.store, second, third)
    assert_equal(
        _one(
            server,
            "repo_changed",
            "SELECT CASE WHEN record ? 'mark' THEN 't' ELSE 'f' END FROM repositories WHERE name = 'komira'",
        ),
        "f",
    )
    started.store.stop()


# Proves: a registry committed is loaded back equal, each repository's generation and the registry's among it, by a store
# opened again; and once the last repository is removed the generation row stays, so a registry emptied is read back at its
# generation and not at 0.
# Catches: a generation that goes back to 0 with the last removal, which would let a host's report of generation 2 stand for a
# set the coordinator no longer holds.
def test_a_registry_loads_back_equal_and_its_generation_survives_the_last_removal(server: TestServer) raises:
    var started = _fresh(server, "repo_back", "first")
    var spare = _repo(2, "spare", "https://spare.example.com/", "x")
    var first = _with_registry(_registry(1, _kept(komira(1), 1)))
    _commit_desired(started.store, started.loaded.desired, first)
    var entries = _kept(komira(1), 1)
    entries.extend(_kept(spare, 2))
    var held = _with_registry(_registry(2, entries))
    _commit_desired(started.store, first, held)
    started.store.stop()

    var second = _start(server, "repo_back", "second")
    assert_true(second.loaded.desired.repositories == held.repositories)
    var without_komira = _with_registry(_registry(3, _kept(spare, 2)))
    _commit_desired(second.store, second.loaded.desired, without_komira)
    var empty = _with_registry(_registry(4, List[Kept]()))
    _commit_desired(second.store, without_komira, empty)
    assert_equal(_repository_rows(server, "repo_back"), "")
    assert_equal(_generation_rows(server, "repo_back"), "1:4")
    second.store.stop()

    var third = _start(server, "repo_back", "third")
    assert_equal(third.loaded.desired.repositories.generation, 4)
    assert_equal(len(third.loaded.desired.repositories.entries), 0)
    third.store.stop()


# Proves: the tables refuse what the registry never holds: a name that is no repository name, a second generation row, a
# generation row that is not `id` 1 and a generation of 0 or below.
# Catches: a row a restart would refuse to read, written by hand or by a later build.
def test_the_tables_refuse_what_the_registry_cannot_hold(server: TestServer) raises:
    var started = _fresh(server, "repo_checks", "coordinator")
    var bad = List[String]()
    bad.append("INSERT INTO repositories (name, record) VALUES ('Komira', '{}')")
    bad.append("INSERT INTO repositories (name, record) VALUES ('', '{}')")
    bad.append("INSERT INTO repository_generation (id, generation) VALUES (2, 1)")
    bad.append("INSERT INTO repository_generation (id, generation) VALUES (1, 0)")
    for sql in bad:
        assert_true(_refuses(server, "repo_checks", sql), sql)
    server.execute("repo_checks", "INSERT INTO repository_generation (id, generation) VALUES (1, 5)")
    assert_true(_refuses(server, "repo_checks", "INSERT INTO repository_generation (id, generation) VALUES (1, 6)"))
    started.store.stop()


# Proves: a row of `repositories` whose record does not read stops the start, with the text that names the row; a registry whose
# repository is at a generation the registry has not reached stops it too.
# Catches: a start that serves a registry it cannot read, or an error that does not say which row.
def test_a_row_that_does_not_read_stops_the_start_naming_the_repository(server: TestServer) raises:
    var started = _fresh(server, "repo_unread", "first")
    started.store.stop()
    server.execute(
        "repo_unread", "INSERT INTO repositories (name, record) VALUES ('komira', '{\"generation\": 1}')"
    )
    var refused = _start_error(server, "repo_unread", "second")
    assert_equal(
        String(refused), "database:repositories: the desired state is malformed: the row komira: no repository"
    )
    server.execute("repo_unread", "DELETE FROM repositories")
    var record = write_text(Kept(komira(1), 3).to_json())
    server.execute(
        "repo_unread",
        "INSERT INTO repositories (name, record) VALUES ('komira', '"
        + record
        + "'); INSERT INTO repository_generation (id, generation) VALUES (1, 2)",
    )
    var past = _start_error(server, "repo_unread", "third")
    assert_equal(
        String(past),
        "database:repositories: the desired state is malformed: komira is at generation 3, past the registry's 2",
    )


# Proves: a private entry (its `access` and `credential_file`) is written to its row and loaded back equal after a restart of
# the store.
# Catches: a private entry that comes back from the database as a public one.
def test_a_private_entry_loads_back_from_its_row(server: TestServer) raises:
    var started = _fresh(server, "repo_private", "first")
    var private = _repo(2, "priv", "https://priv.example.com/apt", "web")
    private.access = "hosts"
    private.credential_file = "/etc/hostkeeper/credentials/priv"
    var held = _with_registry(_registry(1, _kept(private, 1)))
    _commit_desired(started.store, started.loaded.desired, held)
    started.store.stop()
    var again = _start(server, "repo_private", "second")
    assert_true(again.loaded.desired.repositories == held.repositories)
    assert_equal(again.loaded.desired.repositories.entries.get("priv").value().repository.access, "hosts")
    again.store.stop()


# Proves: `0007` does not stop the release before it (the migrations `0001` to `0006`) on a database this release migrated and
# holding a registry: its runner is refused naming `0008`, the first migration after its own that says `refuse`, not `0007`,
# which says `may-run`, and its tables are left; and this release starts on a database the release before migrated, runs `0007`
# and `0008` and holds an empty registry.
# Catches: a registry that stops the previous coordinator from starting, or a migration this release does not run on a
# database of the release before.
def test_the_release_before_starts_on_a_database_with_0007_and_this_one_on_its(server: TestServer) raises:
    var started = _fresh(server, "repo_before", "this release")
    var held = _with_registry(_registry(1, _kept(komira(1), 1)))
    _commit_desired(started.store, started.loaded.desired, held)
    started.store.stop()

    var runner = MigrateSession(_dial(server, "repo_before").connect(StatementCount(), False))
    var ran = String()
    var set2 = checked(_prefix(6))
    try:
        _ = apply(runner, set2)
    except error:
        ran = String(error)
    var _s_runner2 = runner^.into_session()
    _s_runner2.close()
    assert_equal(ran, "the database's schema is newer than this coordinator (migration 8, host_groups)")
    assert_equal(_repository_rows(server, "repo_before"), "komira:1")

    _bare(server, "repo_older")
    var older = MigrateSession(_dial(server, "repo_older").connect(StatementCount(), False))
    var first = apply(older, checked(_prefix(6)))
    assert_equal(_ran(first), _range(1, 6))
    var _s_older3 = older^.into_session()
    _s_older3.close()
    var now = _start(server, "repo_older", "this release")
    assert_true(now.loaded.desired.repositories == RepositoryRegistry())
    now.store.stop()
    assert_equal(_versions(server, "repo_older"), _range(1, NEWEST))


# The write record of a service.


def _record(generation: UInt64, replaced: Optional[Replaced], write_id: String) raises -> WriteRecord:
    var id = Optional[WriteId]()
    if write_id.byte_length() > 0:
        id = Optional[WriteId](WriteId.parse(write_id))
    return WriteRecord(generation, replaced.copy(), id^)


def _with_record(version: String, up: Int, record: WriteRecord) raises -> DesiredHeld:
    var held = _held(version, up, OrderedMap[Release]())
    _ = held.records.insert("web", record.copy())
    return held^


def _record_columns(server: TestServer, db: String) raises -> String:
    return _one(
        server,
        db,
        "SELECT generation::text || '|' || coalesce(write_id, '-') || '|' || coalesce(replaced_version, '-') || '|' ||"
        " coalesce(replaced_min_up::text, '-') FROM desired WHERE service = 'web'",
    )


# Proves: every accepted write raises the generation by one, a set identical to the state held included: two identical states
# whose records are generations 1 and 2 are each a commit of their own (the ledger gains a row each), the row holds generation 2,
# and a start again on the database loads it.
# Catches: an identical set skipped as unchanged over the database, so a writer could not tell from the generation that its set
# landed; a generation kept in memory only.
def test_an_accepted_write_raises_the_generation_even_for_an_identical_set(server: TestServer) raises:
    var started = _fresh(server, "gen_same", "coordinator")
    var none = WriteRecord()
    var first = _with_record("1.0", 1, _record(1, Optional[Replaced](), ""))
    var second = _with_record("1.0", 1, _record(2, Optional[Replaced](), ""))
    var before = Int(_one(server, "gen_same", "SELECT count(*)::text FROM tx_ledger"))
    _commit_desired(started.store, started.loaded.desired, first)
    _commit_desired(started.store, first, second)
    var after = Int(_one(server, "gen_same", "SELECT count(*)::text FROM tx_ledger"))
    assert_equal(after - before, 2)
    assert_equal(_record_columns(server, "gen_same"), "2|-|-|-")
    assert_true(none != second.records.get("web").value())
    started.store.stop()
    var again = _start(server, "gen_same", "again")
    assert_equal(again.loaded.desired.records.get("web").value().generation, 2)
    again.store.stop()


# Proves: the record a set answers and a start again loads holds the last write's id and the version and minimums the last
# change of version replaced: none before a second version; after a change of version the version before with its minimums
# (the format's `frontend` named, as the state was answered); a write of the same version without an id clears the id and keeps
# what was replaced. The columns of `desired` hold the same.
# Catches: a write id kept from an earlier write, a replaced state taken from the write itself or lost at a restart.
def test_the_write_id_and_the_replaced_state_come_back_in_the_record(server: TestServer) raises:
    var started = _fresh(server, "gen_record", "coordinator")
    var first = _with_record("1.0", 2, _record(1, Optional[Replaced](), "ci-1"))
    _commit_desired(started.store, started.loaded.desired, first)
    assert_equal(_record_columns(server, "gen_record"), "1|ci-1|-|-")
    var limits = RoleLimits.from_json(parse_document('{"storage":2,"frontend":0}'))
    var replaced = Optional[Replaced](Replaced(Version.parse("1.0"), limits^))
    var second = _with_record("2.0", 1, _record(2, replaced.copy(), "ci-2"))
    _commit_desired(started.store, first, second)
    assert_equal(_record_columns(server, "gen_record"), '2|ci-2|1.0|{"storage": 2, "frontend": 0}')
    var third = _with_record("2.0", 1, _record(3, replaced.copy(), ""))
    _commit_desired(started.store, second, third)
    assert_equal(_record_columns(server, "gen_record"), '3|-|1.0|{"storage": 2, "frontend": 0}')
    started.store.stop()
    var again = _start(server, "gen_record", "again")
    assert_true(again.loaded.desired.records.get("web").value() == third.records.get("web").value())
    again.store.stop()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_a_release_is_one_row_with_its_targets_and_no_digest_without_an_index(server)
    test_a_release_with_an_index_keeps_its_digest_and_the_table_checks_it(server)
    test_a_committed_release_loads_back_equal(server)
    test_a_row_whose_targets_do_not_read_stops_the_start_naming_service_and_version(server)
    test_a_commit_that_does_not_change_a_release_leaves_its_row_alone(server)
    test_a_release_costs_one_row_and_an_unchanged_release_costs_nothing(server)
    test_the_release_before_runs_on_a_database_with_a_release_and_reads_the_third_form(server)
    test_a_release_with_a_repository_entry_is_kept_with_its_two_keys(server)
    test_a_registry_is_a_row_per_repository_and_one_generation_row(server)
    test_a_commit_writes_only_the_rows_that_changed_in_the_registry(server)
    test_a_registry_loads_back_equal_and_its_generation_survives_the_last_removal(server)
    test_the_tables_refuse_what_the_registry_cannot_hold(server)
    test_a_row_that_does_not_read_stops_the_start_naming_the_repository(server)
    test_a_private_entry_loads_back_from_its_row(server)
    test_the_release_before_starts_on_a_database_with_0007_and_this_one_on_its(server)
    test_an_accepted_write_raises_the_generation_even_for_an_identical_set(server)
    test_the_write_id_and_the_replaced_state_come_back_in_the_record(server)
    server.stop()
