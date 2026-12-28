# =============================================================================
# postgres.mojo -- the Postgres store: the coordinator's state in the tables of the migrations, behind the Backend.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/mod.rs (docs/design/coordinator-storage.md, build item C3): the
# coordinator's state in the tables of the migrations, behind the same `Backend` as the fake. The enrollment store's records,
# and the tables of migrations `0005`, `0011` and `0012` (the MDM's, no longer read or written by any code), are not part of
# this port.
#
# - **The start** (`open`, `postgres_open.mojo`): a writing session, the coordinator's advisory lock taken shared without
#   waiting, the migrations, the epoch raised and this instance's row made, everything loaded, the rest of the pool's
#   sessions, each holding the lock shared too.
# - **Writes** go through the pool of writing sessions (`--database-pool`, `pool.mojo`): a write takes a free session. A
#   commit compares the state before and after in memory and writes only the rows that differ, with its audit rows, in one
#   transaction (`pg_edit.mojo`).
# - **Reads** that are not decisions (`audit_page`, `audit_each`, `audit_pruned_before`, `stale`, `reload`) run on a second,
#   read-only session, so a long list never holds a commit; they see committed rows.
# - **A lost session**: every call is answered at once that it is lost (`Health.LOST`), and each heartbeat asks for a revival
#   (`revive`), which the writers make. A commit of unknown outcome is settled at the revival by its row of `tx_ledger`, and
#   what it turned out to be is taken by the stores (`take_landings`, `landing.mojo`).
#
# Differences from the Rust code:
# - The store is generic over the clock that tells CI's spent ids which are past (`hostkeeper_oidc.Clock`), where Rust holds
#   an `Arc<dyn Fn() -> u64>`; the time of a start's lease is a number the caller passes.
# - No thread of the store's own: a write or a read runs on its caller's thread (`pool.mojo`, `store_core.mojo`), and the
#   instance's row is upserted by the coordinator calling `beat_instance` at `Options.beat_ms`.
# - A heartbeat's decision (`decide.mojo`) is held by the store's seat, not by a thread: an edit begun on this store while a
#   decision is open joins it, whatever thread begins it (Rust matches the deciding thread).
# - `Postgres`'s `write` and `read` are `store_core.read_on` and the jobs of this file: a job is a struct that keeps its
#   answer (`WriterJob`, `ReadJob`).
# - The test seams `fault`, `on_writer`, `settle`, `waited` and `between_reads` are not here; `stop`, `unsettled` and
#   `statements` are.
# =============================================================================

from std.memory import ArcPointer

from db_postgres.wire.pg_types import PgValue
from hostkeeper_oidc.spent import Clock
from log import ArgStr, Field, debug, info, warn

from hostkeeper_coordinator_store.at import int_of
from hostkeeper_coordinator_store.audit import Logged, Query
from hostkeeper_coordinator_store.backend import (
    Backend,
    Health,
    Loaded,
    LoggedVisitor,
)
from hostkeeper_coordinator_store.beat import HostBeat
from hostkeeper_coordinator_store.commit import Commit, Landing, Owned
from hostkeeper_coordinator_store.database_error import DatabaseError
from hostkeeper_coordinator_store.decide import PgDecision, PgTxn, Seat, begin_in, claim as claim_of, decide as decide_of
from hostkeeper_coordinator_store.decision import Opened, StageClaim
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS, Timeouts
from hostkeeper_coordinator_store.edit import Edit, Fresh, PassingCommit, Part, Scope, all_parts
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.fleet_rows import keep
from hostkeeper_coordinator_store.instance import Instance, beat as beat_row
from hostkeeper_coordinator_store.link import Link, State
from hostkeeper_coordinator_store.on_writer import STOPPED_TEXT, on_writer
from hostkeeper_coordinator_store.parts import (
    Known,
    NoBetween,
    Reread,
    Versions,
    load,
    reread,
    unwritten,
    versions,
)
from hostkeeper_coordinator_store.pg_error import Fail, ends_session
from hostkeeper_coordinator_store.pg_edit import plan
from hostkeeper_coordinator_store.pool import Pool, WriterJob
from hostkeeper_coordinator_store.postgres_audit import audit_each, audit_page, audit_pruned_before
from hostkeeper_coordinator_store.postgres_open import Options, open_sessions
from hostkeeper_coordinator_store.session import Dial, Session, StatementCount
from hostkeeper_coordinator_store.store_core import Core, ReadJob, newest_seq, read_on, stop_core, take_owned
from hostkeeper_coordinator_store.writer import SessionWork, Tx, TxWork, Writer as StoreWriter
from hostkeeper_coordinator_store.writer_types import Halt, LOST_TEXT, WriteFail


# =============================================================================
# The jobs the store runs on its writers and its reading session.
# =============================================================================


struct _LoadWork(SessionWork):
    """The load on the writer's session."""

    var now: UInt64
    var loaded: Optional[Loaded]
    var fail: Optional[BackendError]

    def __init__(out self, now: UInt64):
        self.now = now
        self.loaded = Optional[Loaded]()
        self.fail = Optional[BackendError]()

    def run(mut self, mut session: Session):
        try:
            var loading = load(session, self.now)
            self.loaded = Optional[Loaded](loading.loaded.copy())
        except e:
            self.fail = Optional[BackendError](e^)


struct _LoadJob(WriterJob):
    var work: _LoadWork
    var ran: Bool

    def __init__(out self, now: UInt64):
        self.work = _LoadWork(now)
        self.ran = False

    def run(mut self, mut writer: StoreWriter):
        self.ran = writer.with_session(self.work)


struct _Spend(TxWork):
    """The write of a spent id: the ids past are dropped, then the id is recorded unless it is held."""

    var jti: String
    var until: Int64
    var now: Int64
    var recorded: UInt64

    def __init__(out self, jti: String, until: Int64, now: Int64):
        self.jti = jti.copy()
        self.until = until
        self.now = now
        self.recorded = 0

    def run(mut self, mut tx: Tx) raises Halt:
        var past = List[PgValue]()
        past.append(PgValue.int8(self.now))
        _ = tx.execute("DELETE FROM spent_tokens WHERE until_unix <= $1", past^)
        var params = List[PgValue]()
        params.append(PgValue.text(self.jti.copy()))
        params.append(PgValue.int8(self.until))
        self.recorded = tx.execute(
            "INSERT INTO spent_tokens (jti, until_unix) VALUES ($1, $2) ON CONFLICT (jti) DO NOTHING", params^
        )


struct _SpendJob(WriterJob):
    var body: _Spend
    var fail: Optional[WriteFail]

    def __init__(out self, var body: _Spend):
        self.body = body^
        self.fail = Optional[WriteFail]()

    def run(mut self, mut writer: StoreWriter):
        try:
            writer.transact(Optional[UInt64](), self.body)
        except e:
            self.fail = Optional[WriteFail](e^)


struct _StaleJob(ReadJob):
    """The versions of the parts, read on the reading session."""

    var held: Optional[Versions]

    def __init__(out self):
        self.held = Optional[Versions]()

    def run(mut self, mut session: Session) -> Bool:
        try:
            self.held = Optional[Versions](versions(session))
        except fail:
            debug["the versions of the parts could not be read", "hostkeeper_coordinator_store.postgres"](
                Field("why", ArgStr(String(fail)))
            )
            return not ends_session(fail.text, fail.closed)
        return True


struct _ReloadJob(ReadJob):
    """A part read again on the reading session when its version is not the copy's."""

    var part: Part
    var known: Optional[Int64]
    var answer: Optional[Reread]
    var fail: Optional[Fail]

    def __init__(out self, part: Part, known: Optional[Int64]):
        self.part = part
        self.known = known.copy()
        self.answer = Optional[Reread]()
        self.fail = Optional[Fail]()

    def run(mut self, mut session: Session) -> Bool:
        try:
            self.answer = reread(session, self.part, self.known, NoBetween())
        except fail:
            var ends = ends_session(fail.text, fail.closed)
            self.fail = Optional[Fail](fail^)
            return not ends
        return True


struct _NoPass(PassingCommit):
    """What a commit of an edit that holds a transaction is given as its backend's own commit: nothing."""

    def __init__(out self):
        pass

    def commit(mut self, change: Commit) raises BackendError:
        pass


def _same_version(a: Optional[Int64], b: Optional[Int64]) -> Bool:
    if a:
        return Bool(b) and a.value() == b.value()
    return not b


# =============================================================================
# The store.
# =============================================================================


struct Postgres[C: Clock & Copyable](Backend, Copyable):
    """The Postgres store: a handle shared by the stores and CI's spent ids. A copy is another handle to the same
    sessions, which close when the last handle is dropped (or at `stop`)."""

    comptime Txn = PgTxn
    comptime Deciding = PgDecision

    var _core: ArcPointer[Core]
    var _clock: Self.C
    var _seat: Seat

    def __init__(out self, var core: ArcPointer[Core], var clock: Self.C):
        self._core = core^
        self._clock = clock^
        self._seat = Seat()

    # ---- what a test and the coordinator ask beside the Backend ------------------------------------------------

    def core(self) -> ArcPointer[Core]:
        """The state the handles of this store share."""
        return self._core.copy()

    def instance(self) -> Instance:
        """This instance's row of `instances`, as the start made it."""
        return self._core[].instance.copy()

    def beat_instance(self) raises WriteFail:
        """Upserts this instance's row (`instance.beat`): the coordinator calls it every `Options.beat_ms`. A beat that is
        not written is the store's own alert (a lost session), and the next beat writes the row.

        Raises `WriteFail`: it is not written (at once while the store is lost), or its outcome is not known."""
        beat_row(self._core[].pool, self._core[].link, self._core[].instance)

    def unsettled(self) -> Bool:
        """Whether a commit's outcome is not yet known."""
        return self._core[].link.unsettled()

    def statements(self) -> UInt64:
        """How many statements the store's sessions have run."""
        return self._core[].statements.value()

    def stop(self):
        """Stops the store's sessions, its lock released, though handles of it remain: what a test does before it starts a
        store again on the same database."""
        stop_core(self._core)

    # ---- the Backend --------------------------------------------------------------------------------------------

    def load(self) raises BackendError -> Loaded:
        var state = self._core[].link.state()
        if state == State.STOPPED:
            raise unwritten(String(STOPPED_TEXT))
        if state != State.UP:
            raise unwritten(String(LOST_TEXT))
        var job = _LoadJob(self._clock.now_unix())
        if not self._core[].pool.call(job):
            self._core[].link.stop()
            raise unwritten(String(STOPPED_TEXT))
        if not job.ran:
            raise unwritten(String(LOST_TEXT))
        if job.work.fail:
            raise job.work.fail.take()
        return job.work.loaded.take()

    def commit(self, change: Commit) raises BackendError:
        """A commit made without an edit: in an edit of every part (`Scope.WHOLE`), so its rows move their parts' versions
        on as any edit's do."""
        if len(plan(change, Scope.WHOLE).statements) == 0:
            return
        var passing = _NoPass()
        var edit = self.begin(Scope.WHOLE)
        edit^.commit_or(change, passing)

    def audit_page(self, query: Query) raises BackendError -> List[Logged]:
        return audit_page(self._core, query)

    def audit_each[V: LoggedVisitor](self, mut visit: V) raises BackendError:
        audit_each(self._core, visit)

    def last_seq(self) -> UInt64:
        return newest_seq(self._core)

    def audit_pruned_before(self) raises BackendError -> Optional[UInt64]:
        return audit_pruned_before(self._core)

    def spend(self, jti: String, until_unix: UInt64, now_unix: UInt64) raises BackendError:
        var until: Int64
        var now: Int64
        try:
            until = int_of(until_unix)
            now = int_of(now_unix)
        except e:
            raise BackendError.of_desired(e)
        var job = _SpendJob(_Spend(jti, until, now))
        try:
            on_writer(self._core[].pool, self._core[].link, job)
        except fail:
            raise unwritten(fail.why)
        if job.fail:
            raise unwritten(job.fail.value().why)
        if job.body.recorded == 0:
            raise BackendError.spent()

    def health(self) -> Health:
        if self._core[].link.state() == State.UP:
            return Health.UP
        return Health.LOST

    def revive(self):
        if self._core[].link.start_revival() and not self._core[].pool.post_revive():
            # The pool is stopped: the store is lost for good.
            self._core[].link.stop()

    def take_landings(self) -> List[Landing]:
        var out = List[Landing]()
        var all_settled = self._core[].link.take_settled()
        for settled in all_settled:
            warn[
                "a commit whose session was lost while it was in flight is settled",
                "hostkeeper_coordinator_store.postgres",
            ](Field("alert", ArgStr("store_unreachable")), Field("id", ArgStr(settled.id)))
            var change = Optional[Owned]()
            if settled.change:
                change = take_owned(self._core, settled.change.value())
            out.append(Landing(settled.id.copy(), settled.landed, change^))
        return out^

    def epoch(self) -> Optional[UInt64]:
        return Optional[UInt64](self._core[].epoch)

    def keeps_write_records(self) -> Bool:
        """Migration `0003`'s columns of `desired` keep them."""
        return True

    def begin(self, scope: Scope) raises BackendError -> Edit[Self.Txn]:
        return begin_in(self._core, self._seat, scope)

    def stale(self) -> List[Part]:
        var out = List[Part]()
        if self._core[].link.state() != State.UP:
            return out^
        var job = _StaleJob()
        var unread = read_on(self._core, job)
        if unread:
            debug["the versions of the parts could not be read", "hostkeeper_coordinator_store.postgres"](
                Field("why", ArgStr(unread.value()))
            )
            return out^
        if not job.held:
            return out^
        for part in all_parts():
            if not _same_version(job.held.value().get(part), self._core[].known.get(part)):
                out.append(part)
        return out^

    def keep_beat(self, beat: HostBeat):
        _ = keep(
            self._core[].pool, self._core[].link, beat.copy(), self._core[].instance.id, self._core[].fleet
        )

    def reload(self, part: Part) raises BackendError -> Fresh:
        var job = _ReloadJob(part, self._core[].known.get(part))
        var unread = read_on(self._core, job)
        if unread:
            raise unwritten(unread.value())
        if job.fail:
            raise unwritten(String(job.fail.value()))
        if not job.answer:
            return Fresh()
        var read = job.answer.take()
        var fresh = read.raw.fresh()
        self._core[].known.set(part, read.version)
        return fresh^

    def decide(self) raises BackendError -> Opened[Self.Deciding]:
        return decide_of(self._core, self._seat)

    def claim_stage(self, claim: StageClaim) raises BackendError -> Bool:
        return claim_of(self._core, self._seat, claim)


# =============================================================================
# The start.
# =============================================================================


struct Started[C: Clock & Copyable](Movable):
    """What a start gives: the store, and what it loaded (`(Postgres, Loaded)`)."""

    var store: Postgres[Self.C]
    var loaded: Loaded

    def __init__(out self, var store: Postgres[Self.C], var loaded: Loaded):
        self.store = store^
        self.loaded = loaded^


def open_store_with[
    C: Clock & Copyable
](
    dsn: Dsn, timeouts: Timeouts, options: Options, holder: String, unix: UInt64, var clock: C
) raises DatabaseError -> Started[C]:
    """Opens the store of `dsn` at start (section 5) with `options` and the bounded waits `timeouts`: the writing sessions,
    the lock, the migrations, the epoch raised and recorded with `holder` and the time `unix`, this instance's row, and the
    state loaded, CI's spent ids past by `clock` left out. The read-only session is made when a read first needs it.

    Raises `DatabaseError`: the database is not up, refused, holds the lock for another session, holds a newer schema, a
    migration failed, or the state does not load."""
    var dial: Dial
    try:
        dial = Dial.of(dsn, timeouts)
    except e:
        raise DatabaseError.of_dsn(e)
    var now_unix: Int64
    try:
        now_unix = int_of(unix)
    except e:
        raise DatabaseError.load(String(e))
    if options.pool < 1:
        raise DatabaseError.refused(String("--database-pool: the pool holds at least one writing session"))
    var statements = StatementCount()
    var opened = open_sessions(dial, statements, options, holder, now_unix, clock.now_unix())
    var link = Link(len(opened.sessions))
    var writers = List[StoreWriter]()
    while len(opened.sessions) > 0:
        writers.append(StoreWriter(dial.copy(), statements, opened.sessions.pop(0), link))
    var epoch = UInt64(0)
    if opened.epoch > 0:
        epoch = UInt64(opened.epoch)
    var core = ArcPointer[Core](
        Core(
            Pool(writers^),
            link^,
            Known.of(opened.versions.copy()),
            epoch,
            opened.instance.copy(),
            options.gate_wait_ms,
            options.fleet,
            dial^,
            statements^,
            opened.last,
        )
    )
    info["the database's lock is held, shared", "hostkeeper_coordinator_store.postgres"](
        Field("instance", ArgStr(opened.instance.id))
    )
    return Started[C](Postgres[C](core^, clock^), opened.loaded.copy())


def open_store[
    C: Clock & Copyable
](dsn: Dsn, options: Options, holder: String, unix: UInt64, var clock: C) raises DatabaseError -> Started[C]:
    """`open_store_with` with the bounded waits of `TIMEOUTS` (`Postgres::open`)."""
    return open_store_with(dsn, TIMEOUTS, options, holder, unix, clock^)
