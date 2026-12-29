# =============================================================================
# test_pg_running.mojo -- what a host's daemon said it runs, and when it first served, in the database: the enrollment store's
# `note_running` and `note_serving` over the Postgres records, and the release before and this one on each other's databases.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/running.rs (`what_a_host_runs_is_a_row_of_its_own_table_
# written_on_change_and_deleted_by_an_approval`, `a_running_record_that_does_not_decode_is_refused_at_a_read_a_write_and_an_
# export`, `the_release_before_starts_on_a_database_with_0006_and_this_one_on_its`) and serving.rs (`the_first_serving_
# heartbeat_is_written_once_into_the_hosts_row`, with its helper `approve_again`).
#
# Differences from the Rust tests:
# - The record `running` is read back from the table as hex and decoded with `decode_proto`; the rows of `enrollment_hosts`
#   are read as one text line each.
# - The write of the undecodable record's test is a `commit` with the host as `seen` (Rust: `set_duplicate` over a host that
#   names only its id, which is that commit); the Rust test's export (`records::read_all`) has no Mojo counterpart (the
#   Mojo coordinator has no export, Decision D5), so the last assertion of the Rust test is not ported.
# - `the_release_before_starts_on_a_database_with_0006_and_this_one_on_its` compares the state the release before loads
#   (`parts::load` over its own migration set) with the state this release loads in Rust; Mojo has no loader over a
#   partial migration set, so the test starts this release again on the same database and reads the running record
#   back, and the migration set of the release before is run as the runner of test_pg_releases.mojo runs it.
# - A statement counter and the number of ledger rows are read as `Postgres.statements` and a count of `tx_ledger`.
#
# Every Rust test of running.rs and serving.rs is ported.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from proto_codec import decode_proto

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_enrollment.names import HostId
from hostkeeper_enrollment.record_key import Record, RecordKey, Seen
from hostkeeper_enrollment.store_approve import approve
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_errors import StoreError as EnrollStoreError
from hostkeeper_enrollment.store_post import post
from hostkeeper_enrollment.store_running import (
    RunningReport,
    ServiceReport,
    note_heartbeat,
    note_running,
    note_serving,
)
from hostkeeper_enrollment.testing import HostKey, NOW, decision, new_request
from hostkeeper_enrollment_store.store import Host, Running

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, Shipped, apply, checked, shipped
from hostkeeper_coordinator_store.pg_records import PgRecords
from hostkeeper_coordinator_store.postgres import Postgres, Started, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime NEWEST = 35
comptime Pg = PgRecords[SettableClock]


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
    """The database `tpl` with every migration applied, which each test copies."""
    server.create_database("tpl")
    var session = Dial.of(_dsn(server, "tpl"), TIMEOUTS).connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


def _start(server: TestServer, db: String, holder: String) raises -> Started[SettableClock]:
    return open_store(_dsn(server, db), _options(), holder, AT, SettableClock(SPENT_NOW))


def _store(server: TestServer, db: String, holder: String = "records") raises -> Postgres[SettableClock]:
    """A copy of the template named `db`, with the store's schema first on its search path, and the store opened on it."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')
    return _start(server, db, holder).store.copy()


def _bare(server: TestServer, db: String) raises:
    """The database `db` with nothing in it, as the release before's runner finds a new one."""
    server.create_database(db)
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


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


def _one(server: TestServer, db: String, sql: String) raises -> String:
    return server.column(db, sql)[0]


def _range(first: Int, last: Int) -> String:
    var out = String()
    for n in range(first, last + 1):
        if n > first:
            out += ","
        out += String(n)
    return out^


def _commits(server: TestServer, db: String) raises -> Int:
    """The rows of the ledger, one for each commit that landed."""
    return Int(_one(server, db, "SELECT count(*)::text FROM hostkeeper.tx_ledger"))


def _refusal(server: TestServer, db: String, sql: String) raises -> String:
    """The text with which the server refuses `sql`; fails when it is accepted."""
    try:
        server.execute(db, sql)
    except e:
        return String(e)
    raise Error("the server accepted: " + sql)


def _nibble(c: UInt8) -> UInt8:
    if c >= 97:
        return c - 87
    if c >= 65:
        return c - 55
    return c - 48


def _unhex(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var bytes = text.as_bytes()
    var i = 0
    while i + 1 < len(bytes):
        out.append(_nibble(bytes[i]) * 16 + _nibble(bytes[i + 1]))
        i += 2
    return out^


def _held(server: TestServer, db: String) raises -> List[Running]:
    """The records the table `enrollment_host_running` holds, by host id."""
    var out = List[Running]()
    for text in server.column(db, "SELECT encode(running, 'hex') FROM hostkeeper.enrollment_host_running ORDER BY host_id"):
        out.append(decode_proto[Running](_unhex(text)))
    return out^


def _runs(version: String) -> RunningReport:
    var services = List[ServiceReport]()
    services.append(ServiceReport(service="web", version=version.copy(), installer="deb", updating=Optional[String]()))
    return RunningReport(agent_name="hostkeeper", agent_version="0.2.0", services=services^)


def _enrollment(store: Postgres[SettableClock]) -> EnrollmentStore[Pg]:
    """An enrollment store over the records of `store`."""
    return EnrollmentStore[Pg](Pg.over(store))


def _approve(mut enrollment: EnrollmentStore[Pg], host: String, machine_id: String, replace: Bool) raises:
    """A new key of `host` posted and approved in `enrollment`; with `replace` it takes the host id over."""
    var key = HostKey.new()
    var posted = post(enrollment, new_request(key, machine_id), NOW)
    _ = approve(enrollment, posted.view.request_id, key.key_hash(), decision(host, replace), NOW)


def _bare_host(id: String) -> Host:
    """A host row that names only its id."""
    return Host(
        schema=UInt32(0),
        host_id=id.copy(),
        key_hash=List[UInt8](),
        machine_id="",
        role="",
        services=List[String](),
        duplicate=False,
        first_heartbeat_unix=Optional[UInt64](),
        first_serving_unix=Optional[UInt64](),
        running=None,
        host_group="",
        moving_from=Optional[String](),
        facts_generation=Optional[UInt64](),
    )


# Proves: over Postgres, what a host runs is written into the table `enrollment_host_running` and not into
# `enrollment_hosts`, whose columns are the ones `0001` and `0002` made and the three of `0008` (the host's group, the group it
# moves from, its facts' generation); a host id never approved writes nothing; the same record again runs no statement; a
# change replaces the row; a store made again over the tables reads the record back and writes nothing for it; and a new
# approval of the host id deletes the row.
# Catches: a record kept in a column of `enrollment_hosts` (which would stop the release before from running on the database),
# one written at every heartbeat, one lost across a restart, and one that outlives the approval it was said under.
def test_what_a_host_runs_is_a_row_of_its_own_table_written_on_change_and_deleted_by_an_approval(
    server: TestServer,
) raises:
    var db = String("run_table")
    var store = _store(server, db)
    var enrollment = _enrollment(store)
    _approve(enrollment, "web-1", "m-1", False)
    var id = HostId.parse("web-1")
    assert_equal(
        _joined(
            server.column(
                db,
                "SELECT column_name FROM information_schema.columns WHERE table_schema = 'hostkeeper' AND table_name ="
                " 'enrollment_hosts' ORDER BY ordinal_position",
            )
        ),
        "host_id,key_hash,machine_id,role,services,duplicate,first_heartbeat_unix,first_serving_unix,host_group,moving_from,facts_generation",
    )

    var commits = _commits(server, db)
    var never = HostId.parse("web-9")
    note_running(enrollment, never, _runs("1.0"), NOW + 30)
    assert_equal(_commits(server, db), commits, "a host never approved")
    assert_equal(len(_held(server, db)), 0)

    note_running(enrollment, id, _runs("1.0"), NOW + 60)
    var first = _held(server, db)
    assert_equal(len(first), 1)
    assert_equal(first[0].at_unix, NOW + 60)
    assert_equal(first[0].services[0].installer, "deb")
    var written = store.statements()
    note_running(enrollment, id, _runs("1.0"), NOW + 90)
    assert_equal(store.statements(), written, "the second ran nothing")

    note_running(enrollment, id, _runs("1.1"), NOW + 120)
    var second = _held(server, db)
    assert_equal(len(second), 1, "replaced")
    assert_equal(second[0].at_unix, NOW + 120)
    assert_equal(second[0].services[0].version, "1.1")

    var again = _enrollment(store)
    var read = again.enrolled_host(id).value().copy()
    assert_equal(read.running.value().services[0].version, "1.1")
    assert_equal(read.running_unix.value(), NOW + 120)
    var loaded = _commits(server, db)
    note_running(again, id, _runs("1.1"), NOW + 200)
    assert_equal(_commits(server, db), loaded, "a store made again writes nothing")

    _approve(again, "web-1", "m-2", True)
    assert_equal(len(_held(server, db)), 0, "an approval")
    note_running(again, id, _runs("1.1"), NOW + 300)
    assert_equal(_held(server, db)[0].at_unix, NOW + 300)
    store.stop()


# Proves: a running record that does not decode is refused loudly, never read as a host that ran nothing: a read of the host,
# and a write whose decision saw the host (which reads it again before it writes), are refused with an error of the kind
# `corrupt` that names the host's row of the table, and nothing is written.
# Catches: a record dropped when it does not decode, which the next heartbeat would write over without a trace, and a write
# that lands over it.
def test_a_running_record_that_does_not_decode_is_refused_at_a_read_and_a_write(server: TestServer) raises:
    var db = String("run_undecoded")
    var store = _store(server, db)
    var enrollment = _enrollment(store)
    _approve(enrollment, "web-1", "m-1", False)
    var id = HostId.parse("web-1")
    note_running(enrollment, id, _runs("1.0"), NOW + 60)
    server.execute(db, "UPDATE hostkeeper.enrollment_host_running SET running = '\\xff'::bytea")
    var records = Pg.over(store)
    var undecoded = String(
        "enrollment_host_running/web-1 is not a store file this release reads: the running record does not decode"
    )

    var read = Optional[EnrollStoreError]()
    try:
        _ = records.host(id)
    except e:
        read = Optional[EnrollStoreError](e^)
    assert_true(Bool(read), "the read is refused")
    assert_true(read.value().kind == EnrollStoreError.CORRUPT)
    assert_true(undecoded in String(read.value()), String(read.value()))

    var commits = _commits(server, db)
    var seen = List[Seen]()
    seen.append(Seen.of(RecordKey.host_key(id), Record.of_host(id, _bare_host("web-1"))))
    var marked = _bare_host("web-1")
    marked.duplicate = True
    var writes = List[Record]()
    writes.append(Record.of_host(id, marked^))
    var written = Optional[EnrollStoreError]()
    try:
        records.commit(seen, writes)
    except e:
        written = Optional[EnrollStoreError](e^)
    assert_true(Bool(written), "a write over it is refused")
    assert_true(written.value().kind == EnrollStoreError.CORRUPT)
    assert_true(undecoded in String(written.value()), String(written.value()))
    assert_equal(_one(server, db, "SELECT duplicate::text FROM hostkeeper.enrollment_hosts"), "false")
    assert_equal(_commits(server, db), commits + 1, "the refused write's own row")
    store.stop()


# Proves: `0006` does not stop the release before it (migrations `0001` to `0005`) on a database this release migrated and
# holds a running record of: its runner is refused naming `0008`, the first migration after its own that says `refuse`, not
# `0006`, which says `may-run`; this release starts again on the database and reads the record back; and the write of a host
# row as that release makes it, naming the columns `enrollment_hosts` had then, is refused by the table `0008` added columns
# to, which is why `0008` says `refuse`. And the other way: this release starts on a database the release before migrated,
# runs `0006` to `0008`, and reads its hosts with nothing run.
# Catches: a running record that stops the previous coordinator by itself, a release before that would write host rows the
# database now refuses, and a migration that this release does not run on a database of the release before.
def test_the_release_before_starts_on_a_database_with_0006_and_this_one_on_its(server: TestServer) raises:
    var db = String("run_before")
    var store = _store(server, db, "this release")
    var enrollment = _enrollment(store)
    _approve(enrollment, "web-1", "m-1", False)
    var id = HostId.parse("web-1")
    note_running(enrollment, id, _runs("1.0"), NOW + 60)
    store.stop()

    var runner = MigrateSession(Dial.of(_dsn(server, db), TIMEOUTS).connect(StatementCount(), False))
    var ran = String()
    var before_set = checked(_prefix(5))
    try:
        _ = apply(runner, before_set)
    except error:
        ran = String(error)
    var closing = runner^.into_session()
    closing.close()
    assert_equal(ran, "the database's schema is newer than this coordinator (migration 8, host_groups)")

    var again = _start(server, db, "this release again")
    var reread = _enrollment(again.store).enrolled_host(id).value().copy()
    assert_equal(reread.running.value().services[0].version, "1.0")
    assert_equal(reread.running_unix.value(), NOW + 60)
    again.store.stop()

    # The release before's write of a host row, as it always made it, names fewer columns than the row now has.
    var refused = _refusal(
        server,
        db,
        "INSERT INTO hostkeeper.enrollment_hosts (host_id, key_hash, machine_id, role, services, duplicate,"
        " first_heartbeat_unix, first_serving_unix) VALUES ('web-1', '\\x07', 'm-1', 'web', '{}', true, 5, NULL) ON"
        " CONFLICT (host_id) DO UPDATE SET (host_id, key_hash, machine_id, role, services, duplicate,"
        " first_heartbeat_unix, first_serving_unix) = ROW(EXCLUDED.*)",
    )
    # 42601: the server's code for a column list that does not match its values.
    assert_true("42601" in refused, refused)
    assert_equal(len(_held(server, db)), 1, "its running record is left")

    _bare(server, "run_older")
    var older = MigrateSession(Dial.of(_dsn(server, "run_older"), TIMEOUTS).connect(StatementCount(), False))
    var first = apply(older, checked(_prefix(5)))
    var listed = String()
    for n in first:
        if listed.byte_length() > 0:
            listed += ","
        listed += String(n)
    assert_equal(listed, "1,2,3,4,5")
    var done = older^.into_session()
    done.close()
    var started = _start(server, "run_older", "this release")
    var older_store = _enrollment(started.store)
    _approve(older_store, "web-1", "m-1", False)
    var read = older_store.enrolled_host(id).value().copy()
    assert_false(Bool(read.running))
    assert_false(Bool(read.running_unix))
    started.store.stop()
    assert_equal(
        _joined(server.column("run_older", "SELECT version::text AS shown FROM hostkeeper.schema_version ORDER BY version")),
        _range(1, NEWEST),
    )


# Proves: over Postgres, a host's first serving heartbeat is written into its row once: a host id never approved writes
# nothing, the first note stamps the column and leaves the first heartbeat as it was, a later note runs no statement and keeps
# the first time, a store made again over the tables reads the time back and writes nothing, and a new approval of the host id
# clears the column until the host serves again.
# Catches: a Postgres store that drops `first_serving_unix` on a write or a read, a later heartbeat that moves the time, or an
# approval that keeps the time of the key it replaced.
def test_the_first_serving_heartbeat_is_written_once_into_the_hosts_row(server: TestServer) raises:
    var db = String("run_serving")
    var store = _store(server, db)
    var enrollment = _enrollment(store)
    _approve(enrollment, "web-1", "m-1", False)
    var id = HostId.parse("web-1")
    var row = (
        "SELECT host_id || '|' || coalesce(first_heartbeat_unix::text, '-') || '|' || coalesce(first_serving_unix::text,"
        " '-') FROM hostkeeper.enrollment_hosts"
    )

    var commits = _commits(server, db)
    note_serving(enrollment, HostId.parse("web-9"), NOW + 30)
    assert_equal(_commits(server, db), commits, "a host never approved")
    assert_equal(_one(server, db, row), "web-1|-|-")

    note_heartbeat(enrollment, id, NOW + 50)
    note_serving(enrollment, id, NOW + 60)
    assert_equal(_one(server, db, row), "web-1|" + String(NOW + 50) + "|" + String(NOW + 60))

    var written = store.statements()
    note_serving(enrollment, id, NOW + 90)
    assert_equal(store.statements(), written, "the second ran nothing")
    assert_equal(_one(server, db, row), "web-1|" + String(NOW + 50) + "|" + String(NOW + 60))

    var again = _enrollment(store)
    assert_equal(again.enrolled_host(id).value().copy().first_serving_unix.value(), NOW + 60, "read back from the column")
    var loaded = _commits(server, db)
    note_serving(again, id, NOW + 120)
    assert_equal(_commits(server, db), loaded, "a store made again writes nothing")
    assert_equal(_one(server, db, row), "web-1|" + String(NOW + 50) + "|" + String(NOW + 60))

    _approve(again, "web-1", "m-2", True)
    assert_equal(_one(server, db, row), "web-1|-|-", "an approval clears both times")
    note_serving(again, id, NOW + 200)
    assert_equal(_one(server, db, row), "web-1|-|" + String(NOW + 200))
    store.stop()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_what_a_host_runs_is_a_row_of_its_own_table_written_on_change_and_deleted_by_an_approval(server)
    test_a_running_record_that_does_not_decode_is_refused_at_a_read_and_a_write(server)
    test_the_release_before_starts_on_a_database_with_0006_and_this_one_on_its(server)
    test_the_first_serving_heartbeat_is_written_once_into_the_hosts_row(server)
    server.stop()
