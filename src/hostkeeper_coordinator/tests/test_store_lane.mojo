# =============================================================================
# test_store_lane.mojo -- the store lane: the options the flags make, the open of the database (its marker and its connection string), the sessions a store holds
# while its calls wait, and the beat of the instance's row.
# =============================================================================
#
# The port of the tests of `DatabaseFlags::options` and `listen_of` (config_database.rs), of the database arm of `open_store` (config_state.rs: the halt marker
# read before the database is touched, the marker settled against the audit table) and of the design's store-lane test (docs/design/mojo-lanes.md: "a store call waits
# for a session and the lane does not grow"): a store's calls share the `--database-pool` writing sessions, a call that finds none waits, and the number of sessions the
# server sees does not change.
#
# Differences from the Rust tests, stated:
#   * The Rust store lane is the tokio blocking pool, which the test there bounds by `max_blocking_threads`; here the lane is the `fork_join` threads of the test, and what
#     is counted is the sessions of the database on the server (`pg_stat_activity`), which is what the lane's size bounds: the pool's size, plus the decisions' session.
#   * The wait is by a count of looks, never by time; the observer thread waits until two calls hold a session and two more have waited for one.
#   * The connection string is a file in the test's scratch directory, of mode 0600 (the `read` of `Dsn` refuses any other).
# =============================================================================

from std.memory import ArcPointer
from std.os.path import exists
from std.testing import assert_equal, assert_false, assert_true
from std.time import sleep

from db_postgres.wire.pg_types import PgValue
from fork_join import ForkJoinBody, fork_join
from libc.at_calls import at_cwd, fchmodat
from runtime_paths import test_tmpdir
from sync import SpinMutex

from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.pool import Pool, WriterJob
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount
from hostkeeper_coordinator_store.writer import Tx, TxWork, Writer
from hostkeeper_coordinator_store.writer_types import Halt, WriteFail

from hostkeeper_coordinator.start_error import StartError
from hostkeeper_coordinator.store_open import (
    WallClock,
    holder_of,
    listen_text,
    open_database,
    store_options,
)
from hostkeeper_coordinator.ticks import InstanceBeat

comptime _TRIES = 60000
comptime _NAP = 0.002
comptime _POOL = 2
comptime _CALLERS = 4


# ---- the options ----------------------------------------------------------------------------------------------------------------------------------------


# Proves: the flags' values make the store's options: the pool, the migration's lock wait, pause (seconds as milliseconds) and attempts, the beat (seconds as
# milliseconds), the gate's wait, the release and the listen text, and the fleet's timing of the reorder and quiet seconds.
# Catches: a flag that is passed in the wrong unit or to the wrong option.
def test_the_flags_make_the_options_of_the_store() raises:
    var options = store_options(4, 30, 7, 3, 2500, 1500, 20, 40, "1.2.3", "heartbeat=a private=b")
    assert_equal(options.pool, 4)
    assert_true(options.migrate == Retry(2500, 7000, 3))
    assert_equal(options.beat_ms, 30_000)
    assert_equal(options.release, "1.2.3")
    assert_equal(options.listen, "heartbeat=a private=b")
    assert_equal(options.gate_wait_ms, 1500)
    assert_true(options.fleet == Timing.of(20, 40))


# Proves: attempts below 1 are tried once (a migration is tried at least once), negative seconds are none, and seconds whose milliseconds do not fit are the most that
# fit, with no wrap to a negative wait.
# Catches: a start that raises, or waits for ever, on a flag the parser already bounds.
def test_the_options_take_out_of_range_flags_to_the_nearest_value() raises:
    var once = store_options(1, 0, 0, 0, 3000, 30_000, 0, 0, "r", "l")
    assert_equal(once.migrate.attempts, 1)
    assert_equal(once.migrate.pause_ms, 0)
    assert_equal(once.beat_ms, 0)
    var negative = store_options(1, -5, -5, -5, 3000, 30_000, 0, 0, "r", "l")
    assert_equal(negative.migrate.attempts, 1)
    assert_equal(negative.migrate.pause_ms, 0)
    assert_equal(negative.beat_ms, 0)
    var huge = store_options(1, Int.MAX, Int.MAX, 6, 3000, 30_000, 0, 0, "r", "l")
    assert_equal(huge.beat_ms, 9_223_372_036_854_775_000)
    assert_equal(huge.migrate.pause_ms, 9_223_372_036_854_775_000)


# Proves: the listen text is `heartbeat=<hb> private=<priv>` and ` lan=<lan>` when there is a LAN listener; the holder is the first server name, else `coordinator`.
# Catches: a row of `instances` that says the wrong address, and an epoch recorded with an empty holder.
def test_the_listen_text_and_the_holder_of_a_start() raises:
    assert_equal(listen_text("0.0.0.0:8443", "127.0.0.1:9443", Optional[String]()), "heartbeat=0.0.0.0:8443 private=127.0.0.1:9443")
    assert_equal(
        listen_text("0.0.0.0:8443", "127.0.0.1:9443", Optional[String]("192.0.2.5:7443")),
        "heartbeat=0.0.0.0:8443 private=127.0.0.1:9443 lan=192.0.2.5:7443",
    )
    assert_equal(holder_of(List[String]()), "coordinator")
    var names = List[String]()
    names.append("hk-1.example")
    names.append("hk.example")
    assert_equal(holder_of(names), "hk-1.example")


# Proves: the wall clock reads the unix second of the machine (after the year 2020, a number of seconds and not of milliseconds).
# Catches: a clock that reads milliseconds, or zero.
def test_the_wall_clock_reads_unix_seconds() raises:
    var at = WallClock().now_unix()
    assert_true(at > 1_577_836_800)
    assert_true(at < 100_000_000_000)


# ---- the marker and the connection string ---------------------------------------------------------------------------------------------------------------


def _file(name: String, text: String) raises -> String:
    """The file `name` of the test's scratch directory holding `text`, mode 0600."""
    var path = test_tmpdir() + "/" + name
    with open(path, "w") as f:
        f.write(text)
    fchmodat(at_cwd(), path, 0o600)
    return path


def _dsn_text(server: TestServer, db: String) -> String:
    return (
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


def _options(pool: Int) -> Options:
    return store_options(pool, 3600, 1, 1, 3000, 30_000, 30, 30, "test-release", "heartbeat=127.0.0.1:1 private=127.0.0.1:2")


def _template(server: TestServer) raises:
    """The database `tpl` with every migration applied, which each test copies."""
    server.create_database("tpl")
    var session = Dial.of(Dsn.parse(_dsn_text(server, "tpl")), TIMEOUTS).connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


def _clone(server: TestServer, db: String) raises -> String:
    """A copy of the migrated template named `db`, and the file of the connection string to it."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')
    return _file(db + ".dsn", _dsn_text(server, db))


def _refusal(dsn_file: String, marker: String) raises -> StartError:
    """The error `open_database` refuses with; raises when it opens."""
    try:
        _ = open_database(dsn_file, marker, _options(1), "test")
    except e:
        return e.copy()
    raise Error("the database opened")


# Proves: a marker that lists nothing this build reads (a file that is not `{"unwritten": [...]}`) refuses the start with the halt-write-unfinished text naming the
# marker's path, and it does so before the connection string is read: the file of the string named here is not there.
# Catches: a start that opens the database over a halt that may have been lost, and one that reads the database first and so hides the refusal behind a database error.
def test_a_marker_that_lists_nothing_readable_refuses_before_the_database_is_touched() raises:
    var marker = _file("marker_unlisted", "a halt was being written\n")
    var refused = _refusal(test_tmpdir() + "/no_such.dsn", marker)
    assert_equal(refused.kind, StartError.HALT_WRITE_UNFINISHED)
    assert_true(refused == StartError.halt_write_unfinished(marker))


# Proves: a connection string that is not a file refuses the start as a database error, whatever it says, with no marker in the way.
# Catches: a start that falls back to a database of its own when the string is missing.
def test_a_missing_connection_string_refuses_the_start_as_a_database_error() raises:
    var refused = _refusal(test_tmpdir() + "/missing.dsn", test_tmpdir() + "/missing.marker")
    assert_equal(refused.kind, StartError.DATABASE)
    assert_true(refused.text != "")


# ---- the store lane -------------------------------------------------------------------------------------------------------------------------------------


struct _Gate(Movable):
    """What the callers and the observer tell one another: how many calls are inside their transaction, whether they may end, and what the observer saw."""

    var mutex: SpinMutex
    var inside: Int
    var released: Bool
    var during: String

    def __init__(out self):
        self.mutex = SpinMutex()
        self.inside = 0
        self.released = False
        self.during = String()

    def bump(mut self):
        self.mutex.lock()
        self.inside += 1
        self.mutex.unlock()

    def count(mut self) -> Int:
        self.mutex.lock()
        var n = self.inside
        self.mutex.unlock()
        return n

    def release(mut self):
        self.mutex.lock()
        self.released = True
        self.mutex.unlock()

    def is_released(mut self) -> Bool:
        self.mutex.lock()
        var out = self.released
        self.mutex.unlock()
        return out

    def saw(mut self, var text: String):
        self.mutex.lock()
        self.during = text^
        self.mutex.unlock()

    def seen(mut self) -> String:
        self.mutex.lock()
        var out = self.during.copy()
        self.mutex.unlock()
        return out^


struct _HoldWork(TxWork):
    """A write that is inside its transaction until the observer has counted the sessions."""

    var gate: ArcPointer[_Gate]
    var jti: String

    def __init__(out self, var gate: ArcPointer[_Gate], jti: String):
        self.gate = gate^
        self.jti = jti.copy()

    def run(mut self, mut tx: Tx) raises Halt:
        var params = List[PgValue]()
        params.append(PgValue.text(self.jti))
        _ = tx.execute("INSERT INTO spent_tokens (jti, until_unix) VALUES ($1, 1)", params)
        self.gate[].bump()
        var released = False
        for _ in range(_TRIES):
            if self.gate[].is_released():
                released = True
                break
            sleep(_NAP)
        if not released:
            raise Halt.refuse("the observer never released the writes")


struct _Hold(WriterJob):
    var work: _HoldWork
    var failure: Optional[WriteFail]

    def __init__(out self, var gate: ArcPointer[_Gate], jti: String):
        self.work = _HoldWork(gate^, jti)
        self.failure = Optional[WriteFail]()

    def run(mut self, mut writer: Writer):
        try:
            writer.transact(Optional[UInt64](), self.work)
        except failure:
            self.failure = Optional[WriteFail](failure.copy())


def _count_sql(db: String) -> String:
    return (
        "SELECT count(*)::text FROM pg_stat_activity WHERE datname = '"
        + db
        + "' AND backend_type = 'client backend' AND pid <> pg_backend_pid()"
    )


struct _Lane(ForkJoinBody):
    """`_CALLERS` calls of one store's pool, and an observer that counts the sessions of the database while two calls are inside and two wait."""

    var pool: Pool
    var dial: Dial
    var db: String
    var gate: ArcPointer[_Gate]

    def __init__(out self, var pool: Pool, var dial: Dial, db: String, var gate: ArcPointer[_Gate]):
        self.pool = pool^
        self.dial = dial^
        self.db = db.copy()
        self.gate = gate^

    def run(self, tid: Int) raises:
        if tid < _CALLERS:
            var job = _Hold(self.gate.copy(), "lane-" + String(tid))
            if not self.pool.call(job):
                raise Error("the pool ran nothing")
            if job.failure:
                raise Error(String(job.failure.value()))
            return
        var failure = String()
        try:
            var met = False
            for _ in range(_TRIES):
                if self.gate[].count() >= _POOL and self.pool.waited() >= _CALLERS - _POOL:
                    met = True
                    break
                sleep(_NAP)
            if not met:
                failure = "the calls never filled the pool and waited"
            else:
                var probe = self.dial.connect(StatementCount(), False)
                var rows = probe.query_text(_count_sql(self.db))
                self.gate[].saw(rows[0][0].copy())
        except e:
            failure = String(e)
        self.gate[].release()
        if failure != "":
            raise Error(failure)


# Proves: a store opened with a pool of 2 holds 3 sessions (the pool and the decisions' one), four calls at once run two at a time (two hold a session, two wait,
# `waited` counts exactly the two), every call lands, and the server sees the same 3 sessions before, while the calls wait, and after: waiting calls open no session
# of their own and the lane does not grow.
# Catches: a call that opens a session when the pool is busy, a pool that leaks a session after a wait, and a wait that is never woken.
def test_a_store_call_waits_for_a_session_and_the_lane_does_not_grow(server: TestServer) raises:
    var dsn_file = _clone(server, "lane_wait")
    var started = open_database(dsn_file, test_tmpdir() + "/lane_wait.marker", _options(_POOL), "test")
    var core = started.store.core()
    assert_equal(core[].pool.size(), _POOL + 1)
    var before = server.column("lane_wait", _count_sql("lane_wait"))
    assert_equal(len(before), 1)
    assert_equal(before[0], String(_POOL + 1))
    var gate = ArcPointer[_Gate](_Gate())
    var body = _Lane(core[].pool.copy(), core[].dial.copy(), "lane_wait", gate.copy())
    fork_join(body, _CALLERS + 1)
    assert_equal(gate[].seen(), String(_POOL + 1))
    var after = server.column("lane_wait", _count_sql("lane_wait"))
    assert_equal(after[0], before[0])
    assert_equal(core[].pool.waited(), _CALLERS - _POOL)
    assert_equal(core[].pool.size(), _POOL + 1)
    assert_equal(
        _joined(server.column("lane_wait", "SELECT jti FROM hostkeeper.spent_tokens WHERE jti LIKE 'lane-%' ORDER BY jti")),
        "lane-0,lane-1,lane-2,lane-3",
    )
    started.store.stop()


def _joined(list: List[String]) -> String:
    var out = String()
    for i in range(len(list)):
        if i > 0:
            out += ","
        out += list[i]
    return out^


# ---- the marker settled against the audit table ---------------------------------------------------------------------------------------------------------


def _unwritten(path: String, numbers: String) -> String:
    """The refusal of a marker whose changes `numbers` are not held, as the Rust `StartError::ChangesUnwritten` words it."""
    return (
        path
        + ": the changes numbered "
        + numbers
        + " were in memory and not yet written to the ops file when the coordinator stopped, and it does not hold them; look each up by its number in the"
        " coordinator's log (target hostkeeper_coordinator::audit), make it again by hand if it still matters (a halt is raised again by the host's next report"
        " while the host is up), and remove this file to start"
    )


# Proves: a marker that lists audit numbers is settled against the audit table: when every number is a row of `audit` (and the marker's epoch is the one the
# database held before this start) the start goes on and the marker file is removed; a number that is not a row refuses the start naming just that number and leaves the
# file; a marker of another epoch refuses it naming every number, the rows being there or not; a marker that lists nothing is removed.
# Catches: a start that runs on a change that was never written, one that refuses a change that did land, a marker left behind after it was settled, and a marker
# of another coordinator's epoch that is taken for this one's.
def test_a_marker_is_settled_against_the_audit_table(server: TestServer) raises:
    var dsn_file = _clone(server, "lane_marker")
    var first = open_database(dsn_file, test_tmpdir() + "/lane_marker.none", _options(1), "test")
    var epoch = first.store.epoch().value()
    first.store.stop()
    server.execute(
        "lane_marker",
        "INSERT INTO hostkeeper.audit (seq, at_unix, by_name, action) VALUES (7, 1, 'op', 'x'); "
        "UPDATE hostkeeper.audit_counter SET next = 8",
    )

    var landed = _file("lane_marker.landed", '{"unwritten":[7],"epoch":' + String(epoch) + "}\n")
    var second = open_database(dsn_file, landed, _options(1), "test")
    second.store.stop()
    assert_false(exists(landed))

    var empty = _file("lane_marker.empty", '{"unwritten":[]}\n')
    var third = open_database(dsn_file, empty, _options(1), "test")
    third.store.stop()
    assert_false(exists(empty))

    var lost = _file("lane_marker.lost", '{"unwritten":[7,9]}\n')
    var refused = _refusal(dsn_file, lost)
    assert_equal(refused.kind, StartError.IO)
    assert_equal(refused.text, _unwritten(lost, "9"))
    assert_true(exists(lost))

    var other = _file("lane_marker.other", '{"unwritten":[7],"epoch":1000000}\n')
    var foreign = _refusal(dsn_file, other)
    assert_equal(foreign.kind, StartError.IO)
    assert_equal(foreign.text, _unwritten(other, "7"))
    assert_true(exists(other))

    var after = open_database(dsn_file, test_tmpdir() + "/lane_marker.none", _options(1), "test")
    after.store.stop()


# ---- the beat of the instance ---------------------------------------------------------------------------------------------------------------------------


# Proves: one tick of `InstanceBeat` moves the `seen_unix` of this instance's row to the database's now; a tick on a store that was stopped changes nothing and does
# not raise (it is logged), so the thread of the beat goes on.
# Catches: a beat that never reaches the row (the instance is pruned after a day), and a beat that ends its thread on a lost store.
def test_an_instance_beat_moves_the_seen_second_and_a_lost_store_is_not_fatal(server: TestServer) raises:
    var dsn_file = _clone(server, "lane_beat")
    var started = open_database(dsn_file, test_tmpdir() + "/lane_beat.marker", _options(1), "test")
    var store = started.store.copy()
    var id = store.instance().id
    var seen_sql = "SELECT seen_unix::text FROM hostkeeper.instances WHERE id::text = '" + id + "'"
    var beat = InstanceBeat[WallClock](store.copy())
    server.execute("lane_beat", "UPDATE hostkeeper.instances SET seen_unix = 0")
    assert_equal(server.column("lane_beat", seen_sql)[0], "0")
    beat.tick()
    var moved = server.column("lane_beat", seen_sql)[0]
    assert_true(moved != "0")
    store.stop()
    server.execute("lane_beat", "UPDATE hostkeeper.instances SET seen_unix = 0")
    beat.tick()
    assert_equal(server.column("lane_beat", seen_sql)[0], "0")


def main() raises:
    test_the_flags_make_the_options_of_the_store()
    test_the_options_take_out_of_range_flags_to_the_nearest_value()
    test_the_listen_text_and_the_holder_of_a_start()
    test_the_wall_clock_reads_unix_seconds()
    test_a_marker_that_lists_nothing_readable_refuses_before_the_database_is_touched()
    test_a_missing_connection_string_refuses_the_start_as_a_database_error()
    var server = TestServer.start()
    _template(server)
    test_a_store_call_waits_for_a_session_and_the_lane_does_not_grow(server)
    test_a_marker_is_settled_against_the_audit_table(server)
    test_an_instance_beat_moves_the_seen_second_and_a_lost_store_is_not_fatal(server)
    server.stop()
