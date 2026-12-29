# =============================================================================
# test_pg_instance.mojo -- the instance's row of `instances`, on a real server.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/instance.rs: `each_start_makes_its_instance_row_and_a_beat_moves_it_on`,
# the beat half of `the_instance_thread_beats_until_the_store_is_dropped` (a beat while the store is lost is refused at once and
# writes nothing), `the_beat_loop_runs_until_it_is_stopped` and
# `the_release_before_runs_on_a_database_with_0022_and_this_one_on_its`.
#
# Differences from the Rust tests:
# - There is no store above the layers under test: a start is `instance.start` in a transaction of a session, the pool is
#   writers opened as the store opens them (connect, take the lock shared), and the store's own thread is not (the writers
#   have none): the loop test drives `beat_every` with a wait and a beat the test writes, each a struct that shares what
#   it counts, with no clock or timer in it.
# - A store that is dropped lets go of the lock at once: that is `Pool.stop`, tested in test_pg_pool.mojo; the tests here
#   stop the pool to find the lock free or refused where the Rust ones drop the store.
# - A copy of the migrated database (`CREATE DATABASE ... TEMPLATE`) is each test's database; one server serves the file.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from db_postgres.wire.pg_types import PgValue

from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.instance import BeatCall, BeatWait, Instance, beat, beat_every, start
from hostkeeper_coordinator_store.link import Link, State
from hostkeeper_coordinator_store.migrate import Shipped, apply, checked, shipped
from hostkeeper_coordinator_store.on_writer import STOPPED_TEXT
from hostkeeper_coordinator_store.pool import Pool
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount
from hostkeeper_coordinator_store.writer import Writer, try_lock, try_lock_shared
from hostkeeper_coordinator_store.writer_types import WriteFail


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


def _clone(server: TestServer, db: String) raises -> Dial:
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')
    return _dial(server, db)


struct _World(Movable):
    """A pool as the store opens it: `size` writing sessions and the decisions' one, each holding the lock shared."""

    var pool: Pool
    var link: Link

    def __init__(out self, var pool: Pool, var link: Link):
        self.pool = pool^
        self.link = link^


def _open_world(dial: Dial, size: Int) raises -> _World:
    var link = Link(size + 1)
    var statements = StatementCount()
    var writers = List[Writer]()
    for _ in range(size + 1):
        var session = dial.connect(statements, False)
        if not try_lock_shared(session):
            raise Error("the lock is held exclusively")
        writers.append(Writer(dial.copy(), statements, session^, link))
    return _World(Pool(writers^), link^)


def _started(mut session: Session, release: String, listen: String) raises -> Instance:
    """`start` in a transaction, as the epoch's is."""
    session.batch("BEGIN")
    var made = start(session, release, listen)
    session.batch("COMMIT")
    return made^


def _row(server: TestServer, db: String, instance: Instance) raises -> String:
    """The row of `instance`: release, listen, started and seen, joined by `|`; empty when it has none."""
    var found = server.column(
        db,
        "SELECT release || '|' || listen || '|' || started_unix::text || '|' || seen_unix::text FROM instances WHERE id = '"
        + instance.id
        + "'",
    )
    if len(found) == 0:
        return String()
    return found[0]


def _field(row: String, at: Int) -> String:
    var parts = row.split("|")
    return String(parts[at])


def _end_sessions(server: TestServer, db: String) raises:
    server.execute(
        db,
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid()",
    )


# Proves: two coordinators started on one database each make a row of their own, with a random id each, the release and
# addresses each was given, and `seen_unix` its `started_unix`; a beat moves `seen_unix` of its own row on (from a value set
# back) and leaves `started_unix`, and the other's row, as they were; a beat after the row was deleted makes it again as it
# was at the start.
# Catches: instances that share a row, a beat that moves the start time or writes another instance's row, and a row that a
# delete (the prune of rows long unseen) loses for good while the instance runs.
def test_each_start_makes_its_instance_row_and_a_beat_moves_it_on(server: TestServer) raises:
    var dial = _clone(server, "inst_rows")
    var one = dial.connect(StatementCount(), False)
    var two = dial.connect(StatementCount(), False)
    var first = _started(one, "r1", "heartbeat=192.0.2.1:8443")
    var second = _started(two, "r2", "heartbeat=192.0.2.2:8443")
    assert_true(first.id != second.id)
    assert_equal(first.id.byte_length(), 36)
    assert_equal(server.column("inst_rows", "SELECT count(*)::text FROM instances")[0], "2")
    var started = _row(server, "inst_rows", first)
    assert_equal(_field(started, 0), "r1")
    assert_equal(_field(started, 1), "heartbeat=192.0.2.1:8443")
    assert_equal(_field(started, 2), _field(started, 3))
    assert_equal(_field(started, 2), String(first.started_unix))
    assert_equal(first.release, "r1")
    assert_equal(first.listen, "heartbeat=192.0.2.1:8443")
    var other = _row(server, "inst_rows", second)
    assert_equal(_field(other, 0), "r2")

    var world = _open_world(dial, 1)
    server.execute("inst_rows", "UPDATE instances SET seen_unix = 1 WHERE id = '" + first.id + "'")
    beat(world.pool, world.link, first)
    var beaten = _row(server, "inst_rows", first)
    assert_equal(_field(beaten, 0), _field(started, 0))
    assert_equal(_field(beaten, 1), _field(started, 1))
    assert_equal(_field(beaten, 2), _field(started, 2))
    assert_true(Int(_field(beaten, 3)) >= Int(_field(started, 2)))
    assert_equal(_row(server, "inst_rows", second), other)

    server.execute("inst_rows", "DELETE FROM instances WHERE id = '" + first.id + "'")
    beat(world.pool, world.link, first)
    var again = _row(server, "inst_rows", first)
    assert_equal(_field(again, 0), _field(started, 0))
    assert_equal(_field(again, 1), _field(started, 1))
    assert_equal(_field(again, 2), _field(started, 2))
    world.pool.stop()
    one.close()
    two.close()
    assert_equal(String(first), "Instance { id: " + first.id + ", started_unix: " + String(first.started_unix)
        + ", release: r1, listen: heartbeat=192.0.2.1:8443 }")
    assert_true(first != second)
    assert_true(first == first.copy())


# Proves: a beat while the store is lost (its sessions ended) is refused at once and writes nothing: the first beat finds
# the session gone and loses the store, the next is refused with the lost text before it reaches a session; a beat once the
# store is stopped says the writers stopped, and a beat on a pool that is stopped under a link that is up stops the link.
# Catches: a beat that waits on a lost session, or writes while the store says it is lost.
def test_a_beat_while_the_store_is_lost_is_refused_at_once_and_writes_nothing(server: TestServer) raises:
    var dial = _clone(server, "inst_lost")
    var session = dial.connect(StatementCount(), False)
    var me = _started(session, "r1", "l")
    var world = _open_world(dial, 1)
    _end_sessions(server, "inst_lost")
    var found = String()
    try:
        beat(world.pool, world.link, me)
    except fail:
        found = fail.why.copy()
    assert_true(found.byte_length() > 0)
    assert_equal(world.link.state(), State.LOST)
    server.execute("inst_lost", "UPDATE instances SET seen_unix = 1")
    var refused = False
    try:
        beat(world.pool, world.link, me)
    except fail:
        refused = True
        assert_equal(fail.why, "the database session is lost")
        assert_true(fail.kind == WriteFail.LOST)
    assert_true(refused)
    assert_equal(_field(_row(server, "inst_lost", me), 3), "1")
    world.link.stop()
    var stopped = False
    try:
        beat(world.pool, world.link, me)
    except fail:
        stopped = True
        assert_equal(fail.why, String(STOPPED_TEXT))
    assert_true(stopped)
    world.pool.stop()

    var dial_up = _clone(server, "inst_stopped")
    var up = _open_world(dial_up, 1)
    up.pool.stop()
    assert_equal(up.link.state(), State.UP)
    var gone = False
    try:
        beat(up.pool, up.link, me)
    except fail:
        gone = True
        assert_equal(fail.why, String(STOPPED_TEXT))
    assert_true(gone)
    assert_equal(up.link.state(), State.STOPPED)
    session.close()


struct _Loop(Movable):
    """What the loop test counts, shared by its wait and its beat."""

    var beats: Int
    var stopped: Bool
    var after: Int
    var waits: Int

    def __init__(out self, after: Int):
        self.beats = 0
        self.stopped = False
        self.after = after
        self.waits = 0


struct _Wait(BeatWait, Movable):
    var cell: ArcPointer[_Loop]

    def __init__(out self, var cell: ArcPointer[_Loop]):
        self.cell = cell^

    def elapsed(mut self) -> Bool:
        self.cell[].waits += 1
        return not self.cell[].stopped


struct _Beat(BeatCall, Movable):
    var cell: ArcPointer[_Loop]

    def __init__(out self, var cell: ArcPointer[_Loop]):
        self.cell = cell^

    def run(mut self):
        self.cell[].beats += 1
        if self.cell[].beats == self.cell[].after:
            self.cell[].stopped = True


# Proves: the loop calls its beat after each wait until the wait says it is stopped, and calls none when it is stopped before
# its first wait ends.
# Catches: a loop that beats after its store has stopped it, or never ends.
def test_the_beat_loop_runs_until_it_is_stopped() raises:
    var cell = ArcPointer[_Loop](_Loop(3))
    var wait = _Wait(cell.copy())
    var call = _Beat(cell.copy())
    beat_every(wait, call)
    assert_equal(cell[].beats, 3)
    assert_equal(cell[].waits, 4)

    var told = ArcPointer[_Loop](_Loop(0))
    told[].stopped = True
    var wait_told = _Wait(told.copy())
    var call_told = _Beat(told.copy())
    beat_every(wait_told, call_told)
    assert_equal(told[].beats, 0)
    assert_equal(told[].waits, 1)


def _prefix(count: Int) -> List[Shipped]:
    var out = List[Shipped]()
    var all = shipped()
    for i in range(count):
        out.append(all[i].copy())
    return out^


# Proves (B8, both ways, for `0022`): the release before's runner (migrations `0001` to `0021`) accepts a database this release
# made its row of `instances` in, runs nothing, and leaves the row, and the release before takes the coordinator's lock
# exclusively once this release's sessions are gone; this release, run on a database the release before migrated, runs `0022`
# (and the migrations after it) and makes its row, and the release before is refused the lock while this release's sessions
# hold it.
# Catches: a `0022` marked `refuse`, which would turn a rollback into a restore, and a release that does not bring the release
# before's database up to `instances`.
def test_the_release_before_runs_on_a_database_with_0022_and_this_one_on_its(server: TestServer) raises:
    var dial = _clone(server, "inst_before")
    var session = dial.connect(StatementCount(), False)
    _ = _started(session, "this release", "l")
    session.close()
    var runner = MigrateSession(dial.connect(StatementCount(), False))
    var ran = apply(runner, checked(_prefix(21)))
    assert_equal(len(ran), 0)
    var client = runner^.into_session()
    assert_true(try_lock(client))
    client.batch("SELECT pg_advisory_unlock_all()")
    client.close()
    assert_equal(server.column("inst_before", "SELECT count(*)::text FROM instances")[0], "1")

    server.create_database("inst_old")
    server.execute("postgres", 'ALTER DATABASE "inst_old" SET search_path TO hostkeeper')
    var old_dial = _dial(server, "inst_old")
    var old_runner = MigrateSession(old_dial.connect(StatementCount(), False))
    _ = apply(old_runner, checked(_prefix(21)))
    var ran_now = apply(old_runner, checked(shipped()))
    assert_equal(len(ran_now), 14)
    assert_equal(server.column("inst_old", "SELECT max(version)::text FROM schema_version")[0], "35")
    var migrated = old_runner^.into_session()
    var made = _started(migrated, "this release", "l")
    assert_equal(server.column("inst_old", "SELECT count(*)::text FROM instances")[0], "1")
    migrated.close()
    var world = _open_world(old_dial, 1)
    var taker = old_dial.connect(StatementCount(), False)
    assert_false(try_lock(taker))
    world.pool.stop()
    assert_true(try_lock(taker))
    taker.close()
    assert_equal(made.release, "this release")


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_each_start_makes_its_instance_row_and_a_beat_moves_it_on(server)
    test_a_beat_while_the_store_is_lost_is_refused_at_once_and_writes_nothing(server)
    test_the_beat_loop_runs_until_it_is_stopped()
    test_the_release_before_runs_on_a_database_with_0022_and_this_one_on_its(server)
    server.stop()
