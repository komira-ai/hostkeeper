# =============================================================================
# test_pg_pool.mojo -- the pool of writing sessions on a real server: the lock each session holds, writes side by side,
# a write that waits for a free session, a lost session that stops every write until the pool is revived.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/pool.rs
# (`every_pool_session_holds_the_lock_shared_and_the_release_before_is_refused`,
# `writes_run_side_by_side_on_the_pool_sessions`, `a_write_waits_for_a_free_session`,
# `one_lost_session_stops_every_write_until_the_pool_is_revived`) and, from tests/schema.rs, the lock a stopped or dropped
# store lets go of at once (`the_lock_is_free_at_once_after_every_stop`, `..._after_every_drop`).
#
# Differences from the Rust tests:
# - The pool is made of writers opened as the store opens them (connect, take the lock shared), without the store above
#   it: a write is a job (`WriterJob`) run on the pool; the state check that refuses a write at once while the store is
#   lost is the store's, so the lost-session test reads `Link.state()` and revives through `start_revival` and
#   `post_revive`.
# - The tests that need two threads (`fork_join`) meet at an atomic counter instead of a barrier and a channel; every wait
#   is a loop bounded by a count, and no assertion reads a time.
# - The tests `a_writer_whose_thread_is_gone_stops_the_store_at_the_next_revival` and
#   `a_load_that_finds_its_writer_gone_stops_the_store` are not ported: a writer has no thread to be gone. A stopped pool
#   answers no call (`test_a_stopped_pool_runs_nothing_and_stopping_again_does_nothing`).
# - The tests of this file after those add what the inline pool does that the Rust one does by threads: the writer free
#   longest is taken, a revival asked while a writer is busy runs when it is given back, a lease holds a writer, and the
#   decisions' writer is waited for.
# - A copy of the migrated database (`CREATE DATABASE ... TEMPLATE`) is each test's database.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true
from std.time import sleep

from db_postgres.wire.pg_types import PgValue
from fork_join import ForkJoinBody, fork_join
from sync import SpinMutex

from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.link import Link, Settled, State
from hostkeeper_coordinator_store.migrate import apply, checked, shipped
from hostkeeper_coordinator_store.pool import Lease, Pool, WriterJob
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount, int4_at, int8_at, text_at
from hostkeeper_coordinator_store.writer import SessionWork, Tx, TxWork, Writer, try_lock, try_lock_shared
from hostkeeper_coordinator_store.writer_types import Halt, LOCK_KEY, WriteFail

# The bounds of the waits: a count of looks and the pause between two of them (a lost wake-up fails the test; no
# assertion reads a time).
comptime _TRIES = 5000
comptime _NAP = 0.002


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
    return _dial(server, db)


struct _World(Movable):
    """A pool as the store opens it: `size` writing sessions and the decisions' one, each holding the lock shared."""

    var pool: Pool
    var link: Link
    var dial: Dial

    def __init__(out self, var pool: Pool, var link: Link, var dial: Dial):
        self.pool = pool^
        self.link = link^
        self.dial = dial^


def _open_world(server: TestServer, db: String, size: Int) raises -> _World:
    var dial = _clone(server, db)
    var link = Link(size + 1)
    var statements = StatementCount()
    var writers = List[Writer]()
    for _ in range(size + 1):
        var session = dial.connect(statements, False)
        if not try_lock_shared(session):
            raise Error("the lock is held exclusively")
        writers.append(Writer(dial.copy(), statements, session^, link))
    return _World(Pool(writers^), link^, dial^)


def _shared_holders(server: TestServer, db: String) raises -> String:
    return server.column(
        db,
        "SELECT count(*)::text FROM pg_locks WHERE locktype = 'advisory' AND mode = 'ShareLock' AND granted AND database"
        " = (SELECT oid FROM pg_database WHERE datname = current_database()) AND ((classid::bigint << 32) |"
        " objid::bigint) = "
        + String(LOCK_KEY),
    )[0]


def _exclusive_taken(mut client: Session) raises -> Bool:
    """Whether a session takes the coordinator's lock exclusively at once, as the release before this one does; it is
    let go at once when it does."""
    var taken = try_lock(client)
    client.batch("SELECT pg_advisory_unlock_all()")
    return taken


def _rows(server: TestServer, db: String, sql: String) raises -> String:
    """The first column of every row of `sql`, joined by commas."""
    var out = String()
    var rows = server.column(db, sql)
    for i in range(len(rows)):
        if i > 0:
            out += ","
        out += rows[i]
    return out


struct _Insert(TxWork):
    """A write that inserts a row of `spent_tokens`."""

    var jti: String
    var changed: UInt64

    def __init__(out self, jti: String):
        self.jti = jti.copy()
        self.changed = 0

    def run(mut self, mut tx: Tx) raises Halt:
        var params = List[PgValue]()
        params.append(PgValue.text(self.jti))
        self.changed = tx.execute("INSERT INTO spent_tokens (jti, until_unix) VALUES ($1, 1)", params)


struct _Spend(WriterJob):
    """The write `_Insert` run on a writer of the pool, and what it failed with."""

    var work: _Insert
    var failure: Optional[WriteFail]

    def __init__(out self, jti: String):
        self.work = _Insert(jti)
        self.failure = Optional[WriteFail]()

    def run(mut self, mut writer: Writer):
        try:
            writer.transact(Optional[UInt64](), self.work)
        except failure:
            self.failure = Optional[WriteFail](failure.copy())


struct _Pid(SessionWork):
    """The server's process id of a writer's session."""

    var pid: Int

    def __init__(out self):
        self.pid = 0

    def run(mut self, mut session: Session):
        try:
            self.pid = session.backend_pid()
        except:
            self.pid = -1


struct _Who(WriterJob):
    """Which session a writer has: its pid."""

    var work: _Pid
    var seen: Bool

    def __init__(out self):
        self.work = _Pid()
        self.seen = False

    def run(mut self, mut writer: Writer):
        self.seen = writer.with_session(self.work)


struct _Nothing(WriterJob):
    """A job that only counts its runs: what a test waits for the jobs before it by."""

    var runs: Int

    def __init__(out self):
        self.runs = 0

    def run(mut self, mut writer: Writer):
        self.runs += 1


struct _LoseUnknown(WriterJob):
    """Makes a writer lose its session while a commit of `id`, begun at `begun`, was in flight."""

    var id: String
    var begun: Int64

    def __init__(out self, id: String, begun: Int64):
        self.id = id.copy()
        self.begun = begun

    def run(mut self, mut writer: Writer):
        writer.lose_unknown(self.id, self.begun)


struct _Gate(Movable):
    """What two threads tell one another: a count that rises, and the pids of the sessions that wrote."""

    var mutex: SpinMutex
    var inside: Int
    var pids: List[Int]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.inside = 0
        self.pids = List[Int]()

    def bump(mut self):
        self.mutex.lock()
        self.inside += 1
        self.mutex.unlock()

    def count(mut self) -> Int:
        self.mutex.lock()
        var n = self.inside
        self.mutex.unlock()
        return n

    def add_pid(mut self, pid: Int):
        self.mutex.lock()
        self.pids.append(pid)
        self.mutex.unlock()


def _until(gate: ArcPointer[_Gate], want: Int, what: String) raises:
    """Looks until `inside` is at least `want`; raises after a bound of looks."""
    for _ in range(_TRIES):
        if gate[].count() >= want:
            return
        sleep(_NAP)
    raise Error(what + ": never happened")


struct _Abort(WriterJob):
    """Leaves the writer's session in an aborted transaction."""

    var aborted: Bool

    def __init__(out self):
        self.aborted = False

    def run(mut self, mut writer: Writer):
        var work = _Aborting()
        _ = writer.with_session(work)
        self.aborted = work.done


struct _Aborting(SessionWork):
    var done: Bool

    def __init__(out self):
        self.done = False

    def run(mut self, mut session: Session):
        try:
            session.batch("BEGIN")
            session.batch("SELECT 1/0")
        except:
            self.done = True


# Proves: every session of a pool of three, and the session of heartbeats' decisions, holds the coordinator's lock
# shared, so the release before this one (an exclusive taker) is refused while the pool runs; once the pool is stopped no
# session holds it and the exclusive taker has it at once.
# Catches: a pool session that writes without the fence, so the release before could start and write beside it.
def test_every_pool_session_holds_the_lock_shared_and_the_release_before_is_refused(server: TestServer) raises:
    var world = _open_world(server, "pgp_locks", 3)
    var client = _dial(server, "pgp_locks").connect(StatementCount(), False)
    assert_equal(_shared_holders(server, "pgp_locks"), "4")
    assert_equal(world.pool.size(), 4)
    assert_false(_exclusive_taken(client))
    world.pool.stop()
    assert_equal(_shared_holders(server, "pgp_locks"), "0")
    assert_true(_exclusive_taken(client))


# Proves: a pool that is stopped, and one that is dropped, let go of the lock before the session closes, so another
# session takes it at once, in each of a number of cycles of open, end and try.
# Catches: a lock that is still held a moment after the store is gone, which makes a successor's start fail.
def test_the_lock_is_free_at_once_after_every_stop_and_every_drop(server: TestServer) raises:
    var dial = _clone(server, "pgp_cycles")
    var client = dial.connect(StatementCount(), False)
    var held = 0
    for cycle in range(20):
        var link = Link(2)
        var statements = StatementCount()
        var writers = List[Writer]()
        for _ in range(2):
            var session = dial.connect(statements, False)
            assert_true(try_lock_shared(session))
            writers.append(Writer(dial.copy(), statements, session^, link))
        var pool = Pool(writers^)
        if cycle % 2 == 0:
            pool.stop()
        pool = Pool(List[Writer]())
        if not _exclusive_taken(client):
            held += 1
    assert_equal(held, 0, "cycles in which the lock was not free at once")


# Proves: a store dropped inside an aborted transaction (a job that failed in it and left it) still frees the lock at
# once: the writer rolls the transaction back first, so the aborted one does not refuse the unlock.
# Catches: a lock held after a job that failed inside a transaction, because the unlock was refused.
def test_the_lock_is_free_at_once_after_a_close_inside_an_aborted_transaction(server: TestServer) raises:
    var world = _open_world(server, "pgp_aborted", 1)
    var client = _dial(server, "pgp_aborted").connect(StatementCount(), False)
    var job = _Abort()
    assert_true(world.pool.call(job))
    assert_true(job.aborted)
    assert_false(_exclusive_taken(client))
    world.pool.stop()
    assert_true(_exclusive_taken(client))


struct _SideBySide(ForkJoinBody):
    """Two writes of one pool that meet inside their transactions."""

    var pool: Pool
    var gate: ArcPointer[_Gate]

    def __init__(out self, var pool: Pool, var gate: ArcPointer[_Gate]):
        self.pool = pool^
        self.gate = gate^

    def run(self, tid: Int) raises:
        var job = _Meeting(self.gate.copy(), "side-" + String(tid))
        if not self.pool.call(job):
            raise Error("the pool ran nothing")
        if job.failure:
            raise Error(String(job.failure.value()))


struct _MeetingWork(TxWork):
    var gate: ArcPointer[_Gate]
    var jti: String
    var pid: Int

    def __init__(out self, var gate: ArcPointer[_Gate], jti: String):
        self.gate = gate^
        self.jti = jti.copy()
        self.pid = 0

    def run(mut self, mut tx: Tx) raises Halt:
        var params = List[PgValue]()
        params.append(PgValue.text(self.jti))
        _ = tx.execute("INSERT INTO spent_tokens (jti, until_unix) VALUES ($1, 1)", params)
        self.gate[].bump()
        var met = False
        for _ in range(_TRIES):
            if self.gate[].count() >= 2:
                met = True
                break
            sleep(_NAP)
        if not met:
            raise Halt.refuse("the other write never reached its transaction")
        try:
            self.pid = Int(int4_at(tx.session.query_one("SELECT pg_backend_pid()", List[PgValue]()), 0, 0))
        except fail:
            raise Halt.pg(fail)


struct _Meeting(WriterJob):
    var work: _MeetingWork
    var failure: Optional[WriteFail]

    def __init__(out self, var gate: ArcPointer[_Gate], jti: String):
        self.work = _MeetingWork(gate^, jti)
        self.failure = Optional[WriteFail]()

    def run(mut self, mut writer: Writer):
        try:
            writer.transact(Optional[UInt64](), self.work)
        except failure:
            self.failure = Optional[WriteFail](failure.copy())
        self.work.gate[].add_pid(self.work.pid)


# Proves: two writes of a pool of two are open at once, each in a transaction of its own session (they meet inside their
# transactions, which a pool of one never lets them reach together, and their backends differ), and both commit.
# Catches: a pool that runs every write on one session, one after another, so a write waits for every write before it.
def test_writes_run_side_by_side_on_the_pool_sessions(server: TestServer) raises:
    var world = _open_world(server, "pgp_side", 2)
    var gate = ArcPointer[_Gate](_Gate())
    var body = _SideBySide(world.pool.copy(), gate.copy())
    fork_join(body, 2)
    assert_equal(len(gate[].pids), 2)
    assert_true(gate[].pids[0] != gate[].pids[1], "each write ran on a session of its own")
    assert_equal(_rows(server, "pgp_side", "SELECT jti FROM hostkeeper.spent_tokens ORDER BY jti"), "side-0,side-1")
    world.pool.stop()


struct _HoldWork(TxWork):
    """A write that holds its transaction until the pool has counted a second write waiting."""

    var pool: Pool
    var gate: ArcPointer[_Gate]

    def __init__(out self, var pool: Pool, var gate: ArcPointer[_Gate]):
        self.pool = pool^
        self.gate = gate^

    def run(mut self, mut tx: Tx) raises Halt:
        _ = tx.execute("INSERT INTO spent_tokens (jti, until_unix) VALUES ('first', 1)", List[PgValue]())
        self.gate[].bump()
        var waited = False
        for _ in range(_TRIES):
            if self.pool.waited() > 0:
                waited = True
                break
            sleep(_NAP)
        if not waited:
            raise Halt.refuse("the second write never waited")


struct _Hold(WriterJob):
    var work: _HoldWork
    var failure: Optional[WriteFail]

    def __init__(out self, var pool: Pool, var gate: ArcPointer[_Gate]):
        self.work = _HoldWork(pool^, gate^)
        self.failure = Optional[WriteFail]()

    def run(mut self, mut writer: Writer):
        try:
            writer.transact(Optional[UInt64](), self.work)
        except failure:
            self.failure = Optional[WriteFail](failure.copy())


struct _Waits(ForkJoinBody):
    """A write that holds the only writer, and a second that waits for it."""

    var pool: Pool
    var gate: ArcPointer[_Gate]

    def __init__(out self, var pool: Pool, var gate: ArcPointer[_Gate]):
        self.pool = pool^
        self.gate = gate^

    def run(self, tid: Int) raises:
        if tid == 0:
            var first = _Hold(self.pool.copy(), self.gate.copy())
            if not self.pool.call(first):
                raise Error("the pool ran nothing")
            if first.failure:
                raise Error(String(first.failure.value()))
        else:
            _until(self.gate, 1, "the first write inside its transaction")
            var second = _Spend("second")
            if not self.pool.call(second):
                raise Error("the pool ran nothing")
            if second.failure:
                raise Error(String(second.failure.value()))
            if second.work.changed != 1:
                raise Error("the second write changed " + String(second.work.changed) + " rows")


# Proves: with every session of the pool busy, a write waits for one to be free (the pool counts its wait), then runs on
# it once the write before commits, after it.
# Catches: a write that is refused, or that runs on a busy session inside another write's transaction, when the pool is
# full.
def test_a_write_waits_for_a_free_session(server: TestServer) raises:
    var world = _open_world(server, "pgp_wait", 1)
    var gate = ArcPointer[_Gate](_Gate())
    var body = _Waits(world.pool.copy(), gate.copy())
    fork_join(body, 2)
    assert_equal(world.pool.waited(), 1)
    assert_equal(_rows(server, "pgp_wait", "SELECT jti FROM hostkeeper.spent_tokens ORDER BY jti"), "first,second")
    world.pool.stop()


# Proves: the writes take the sessions in turn, the one free longest first: six writes on a pool of three give each
# session two, in the same order, and none of them waits.
# Catches: a pool that always takes the same session, so a session the server ended is never found and a busy one is
# preferred to an idle one.
def test_the_writer_free_longest_is_taken_first(server: TestServer) raises:
    var world = _open_world(server, "pgp_turns", 3)
    var pids = List[Int]()
    for _ in range(6):
        var who = _Who()
        assert_true(world.pool.call(who))
        assert_true(who.seen)
        pids.append(who.work.pid)
    assert_true(pids[0] != pids[1] and pids[1] != pids[2] and pids[0] != pids[2])
    assert_equal(pids[3], pids[0])
    assert_equal(pids[4], pids[1])
    assert_equal(pids[5], pids[2])
    assert_equal(world.pool.waited(), 0)
    world.pool.stop()


# Proves: one session of a pool of three ended at the server is found by the write that takes it (the writes take the
# sessions in turn, so one of three writes in a row does); the link then says the store is lost; a revival opens the lost
# session again and the store is up, every session holding the lock shared again, and a write on each of them commits.
# Catches: a store that goes on writing with part of its pool lost, and a revival that leaves a pool session without the
# lock.
def test_one_lost_session_is_found_by_a_write_and_the_pool_is_revived(server: TestServer) raises:
    var world = _open_world(server, "pgp_lost", 3)
    server.execute(
        "pgp_lost",
        "SELECT pg_terminate_backend((SELECT pid FROM pg_stat_activity WHERE application_name = 'pgp_lost' AND datname"
        " = current_database() ORDER BY backend_start LIMIT 1))",
    )
    var lost = -1
    for n in range(3):
        var spend = _Spend("before-" + String(n))
        assert_true(world.pool.call(spend))
        if spend.failure:
            lost = n
            assert_equal(spend.failure.value().kind, WriteFail.LOST)
            break
    assert_true(lost >= 0, "one of three writes in a row takes the ended session")
    assert_equal(world.link.state(), State.LOST)
    assert_equal(
        _rows(server, "pgp_lost", "SELECT count(*)::text FROM hostkeeper.spent_tokens"),
        String(lost),
        "the writes before the loss landed, and none after",
    )

    assert_true(world.link.start_revival())
    assert_equal(world.link.state(), State.REVIVING)
    assert_true(world.pool.post_revive())
    var settle = _Nothing()
    assert_true(world.pool.call_each(settle))
    assert_equal(settle.runs, 4)
    assert_equal(world.link.state(), State.UP)
    assert_equal(_shared_holders(server, "pgp_lost"), "4")
    for n in range(3):
        var spend = _Spend("after-" + String(n))
        assert_true(world.pool.call(spend))
        assert_false(Bool(spend.failure), "each session writes again")
    world.pool.stop()


# Proves: a revival asked while a writer is busy (a lease holds it) runs when the lease is given back: the writers that
# are free run it at once, so the store is revived only once the last is back; the commit of unknown outcome that writer
# lost its session with is settled then, as not landed, and handed to the link.
# Catches: a revival lost behind a busy writer, which leaves the store reviving for ever, and one that runs on a writer
# in the middle of its edit.
def test_a_revival_asked_while_a_writer_is_busy_runs_when_it_is_given_back(server: TestServer) raises:
    var world = _open_world(server, "pgp_busy", 1)
    var now = Int64(Int(server.column("pgp_busy", "SELECT extract(epoch FROM now())::bigint::text")[0]))
    var lease = world.pool.lease()
    assert_true(Bool(lease))
    assert_false(lease.value().deciding())
    var lose = _LoseUnknown("00000000-0000-0000-0000-0000000000c1", now)
    lease.value().run(lose)
    assert_equal(world.link.state(), State.LOST)
    assert_true(world.link.unsettled())
    assert_true(world.link.start_revival())
    assert_true(world.pool.post_revive())
    assert_equal(world.link.state(), State.REVIVING, "the leased writer has yet to run it")
    _ = lease^
    assert_equal(world.link.state(), State.UP)
    assert_false(world.link.unsettled())
    var landings = world.link.take_settled()
    assert_equal(len(landings), 1)
    assert_equal(landings[0].id, "00000000-0000-0000-0000-0000000000c1")
    assert_false(landings[0].landed, "no transaction of that id ever began")
    world.pool.stop()


struct _DecidingHolds(ForkJoinBody):
    """One thread holds the decisions' writer; another asks for it and waits."""

    var pool: Pool
    var gate: ArcPointer[_Gate]

    def __init__(out self, var pool: Pool, var gate: ArcPointer[_Gate]):
        self.pool = pool^
        self.gate = gate^

    def run(self, tid: Int) raises:
        if tid == 0:
            var held = self.pool.lease_deciding()
            if not held:
                raise Error("no lease")
            self.gate[].bump()
            var waited = False
            for _ in range(_TRIES):
                if self.pool.waited() > 0:
                    waited = True
                    break
                sleep(_NAP)
            if not waited:
                raise Error("the second decision never waited")
            if not held.value().deciding():
                raise Error("the lease is not the decisions'")
        else:
            _until(self.gate, 1, "the first decision holds the writer")
            var second = self.pool.lease_deciding()
            if not second:
                raise Error("no lease for the second decision")
            if not second.value().deciding():
                raise Error("the lease is not the decisions'")


# Proves: the decisions' writer is the last of the pool and is held by one decision at a time: a second decision waits
# until the first is done (the pool counts the wait), a write that is not a decision's takes another writer and never
# waits for it, and a lease on the decisions' writer says so.
# Catches: a decision that takes a writer a write is using, and two decisions on one writer at once.
def test_the_decisions_writer_is_held_by_one_decision_at_a_time(server: TestServer) raises:
    var world = _open_world(server, "pgp_deciding", 1)
    var held = world.pool.lease_deciding()
    assert_true(Bool(held))
    assert_true(held.value().deciding())
    var write = _Spend("beside")
    assert_true(world.pool.call(write))
    assert_false(Bool(write.failure))
    assert_equal(world.pool.waited(), 0, "a write never waits for the decisions' writer")
    _ = held^
    var gate = ArcPointer[_Gate](_Gate())
    var body = _DecidingHolds(world.pool.copy(), gate.copy())
    fork_join(body, 2)
    assert_equal(world.pool.waited(), 1)
    world.pool.stop()


# Proves: a pool that is stopped runs no job (a call, a lease of either kind, a revival and a job on every writer all
# answer that nothing ran), has let go of every session's lock, and is stopped again with nothing happening.
# Catches: a call on a stopped pool that waits for ever, and a second stop that waits for a writer it already took.
def test_a_stopped_pool_runs_nothing_and_stopping_again_does_nothing(server: TestServer) raises:
    var world = _open_world(server, "pgp_stopped", 2)
    var client = _dial(server, "pgp_stopped").connect(StatementCount(), False)
    var before = _Nothing()
    assert_true(world.pool.call_each(before))
    assert_equal(before.runs, 3)
    server.execute(
        "pgp_stopped",
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'pgp_stopped' AND pid <>"
        " pg_backend_pid() AND datname = current_database() AND pid <> " + String(client.backend_pid()),
    )
    world.pool.stop()
    world.pool.stop()
    var job = _Nothing()
    assert_false(world.pool.call(job))
    assert_false(Bool(world.pool.lease()))
    assert_false(Bool(world.pool.lease_deciding()))
    assert_false(world.pool.post_revive())
    assert_false(world.pool.call_each(job))
    assert_equal(job.runs, 0)
    assert_true(_exclusive_taken(client))


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_every_pool_session_holds_the_lock_shared_and_the_release_before_is_refused(server)
    test_the_lock_is_free_at_once_after_every_stop_and_every_drop(server)
    test_the_lock_is_free_at_once_after_a_close_inside_an_aborted_transaction(server)
    test_writes_run_side_by_side_on_the_pool_sessions(server)
    test_a_write_waits_for_a_free_session(server)
    test_the_writer_free_longest_is_taken_first(server)
    test_one_lost_session_is_found_by_a_write_and_the_pool_is_revived(server)
    test_a_revival_asked_while_a_writer_is_busy_runs_when_it_is_given_back(server)
    test_the_decisions_writer_is_held_by_one_decision_at_a_time(server)
    test_a_stopped_pool_runs_nothing_and_stopping_again_does_nothing(server)
    server.stop()
