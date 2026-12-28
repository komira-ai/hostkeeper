# =============================================================================
# postgres_open.mojo -- the start of the Postgres store: its sessions, the lock, the migrations, the epoch, the load.
# =============================================================================
#
# The port of `open_sessions` and `Opened` of crates/hostkeeper-coordinator/src/store/postgres/mod.rs
# (docs/design/coordinator-storage.md, section 5). A start opens a writing session and takes the coordinator's advisory lock
# shared without waiting (any number of coordinators hold it together; a session holding it exclusively, a release before
# this one or an import, refuses the start), runs the migrations the database lacks, raises the epoch and makes this
# instance's row of `instances` in one transaction, numbers the desired versions a release before wrote, loads everything in
# one snapshot, sets the audit counter past the newest line, and opens the rest of the pool's sessions, each holding the lock
# shared too. Nothing is read or written before the lock is held. A database that is not up is a refusal, told from one that
# refuses by SQLSTATE and I/O kind (`DatabaseError.of_fail`).
#
# Differences from the Rust code: it does not run on a thread of its own (there is no runtime of the caller's to keep the
# client off).
# =============================================================================

from db_postgres.wire.pg_types import PgValue
from log import ArgI64, ArgStr, Field, info

from hostkeeper_coordinator_store.backend import Loaded
from hostkeeper_coordinator_store.database_error import DatabaseError
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.instance import Instance, start
from hostkeeper_coordinator_store.migrate import (
    Migration,
    Retry,
    SleepPause,
    apply_with,
    checked,
    shipped,
)
from hostkeeper_coordinator_store.parts import Loading, Versions, load
from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.queue_seq import restamp
from hostkeeper_coordinator_store.rows import null_at
from hostkeeper_coordinator_store.session import (
    Dial,
    MigrateSession,
    Session,
    StatementCount,
    int8_at,
)
from hostkeeper_coordinator_store.writer import try_lock_shared


struct Options(Copyable, Movable):
    """What a start of the store is given beside its connection string (docs/design/coordinator-multi-instance.md,
    section 12)."""

    var pool: Int
    """How many writing sessions the instance holds (`--database-pool`), at least one."""
    var migrate: Retry
    """How a migration waits for its locks, and how often it is tried again."""
    var beat_ms: Int
    """How often this instance's row of `instances` is upserted (`--instance-beat-secs`), in milliseconds: the interval the
    coordinator calls `Postgres.beat_instance` at (the store runs no thread of its own)."""
    var release: String
    """The release this instance runs, for its row."""
    var listen: String
    """The addresses this instance listens on, for its row."""
    var gate_wait_ms: Int
    """How long an edit waits for the rollout gate and its parts' rows (`--operator-gate-wait-ms`); a heartbeat's never
    waits."""
    var fleet: Timing
    """How old the stored beat of a host must be before a beat older by the host's clock is believed
    (`--beat-reorder-secs`), and the quiet time a gap in the beats sets (`--quiet-secs`)."""

    def __init__(
        out self,
        pool: Int,
        migrate: Retry,
        beat_ms: Int,
        release: String,
        listen: String,
        gate_wait_ms: Int,
        fleet: Timing,
    ):
        self.pool = pool
        self.migrate = migrate.copy()
        self.beat_ms = beat_ms
        self.release = release.copy()
        self.listen = listen.copy()
        self.gate_wait_ms = gate_wait_ms
        self.fleet = fleet


struct Opened(Movable):
    """What `open_sessions` opened."""

    var sessions: List[Session]
    """The writing sessions, each holding the lock shared: the first is the one that started, then the pool's."""
    var epoch: Int64
    var loaded: Loaded
    var versions: Versions
    """The version of each part, read with `loaded` in one snapshot."""
    var last: UInt64
    """The number of the newest audit row."""
    var instance: Instance

    def __init__(
        out self,
        var sessions: List[Session],
        epoch: Int64,
        var loaded: Loaded,
        var versions: Versions,
        last: UInt64,
        var instance: Instance,
    ):
        self.sessions = sessions^
        self.epoch = epoch
        self.loaded = loaded^
        self.versions = versions^
        self.last = last
        self.instance = instance^


def _refused(fail: Fail) -> DatabaseError:
    return DatabaseError.refused(String(fail))


def locked(dial: Dial, statements: StatementCount) raises DatabaseError -> Session:
    """A new writing session that holds the coordinator's lock, shared.

    Raises `DatabaseError`: the connect failed, or a session holds the lock exclusively (`LOCKED`)."""
    var session: Session
    try:
        session = dial.connect(statements, False)
    except fail:
        raise DatabaseError.of_fail(fail)
    var taken: Bool
    try:
        taken = try_lock_shared(session)
    except fail:
        raise _refused(fail)
    if not taken:
        raise DatabaseError.locked()
    return session^


struct _Epoch(Movable):
    var epoch: Int64
    var instance: Instance

    def __init__(out self, epoch: Int64, var instance: Instance):
        self.epoch = epoch
        self.instance = instance^


def _raise_epoch(mut session: Session, options: Options, holder: String, now_unix: Int64) raises Fail -> _Epoch:
    """Raises the epoch and makes this instance's row, in one transaction."""
    session.batch("BEGIN")
    var params = List[PgValue]()
    params.append(PgValue.text(holder.copy()))
    params.append(PgValue.int8(now_unix))
    var row = session.query_one(
        "UPDATE lease SET epoch = epoch + 1, holder = $1, since_unix = $2 RETURNING epoch", params^
    )
    var instance = start(session, options.release, options.listen)
    session.batch("COMMIT")
    return _Epoch(int8_at(row, 0, 0), instance^)


def _counter(mut session: Session) raises Fail -> UInt64:
    """The counter set past the newest line before anything is served: a release before this one numbered its lines from
    `max(seq)` without it (docs/design/coordinator-multi-instance.md, section 6). Idempotent, never lowered, and
    serialized with every writer of lines by the row. Answers the number of the newest line."""
    _ = session.execute(
        "UPDATE audit_counter SET next = greatest(next, (SELECT coalesce(max(seq), 0) + 1 FROM audit))",
        List[PgValue](),
    )
    var rows = session.query_one("SELECT max(seq) FROM audit", List[PgValue]())
    if null_at(rows, 0, 0):
        return 0
    var last = int8_at(rows, 0, 0)
    if last < 0:
        return 0
    return UInt64(last)


def open_sessions(
    dial: Dial,
    statements: StatementCount,
    options: Options,
    holder: String,
    now_unix: Int64,
    spent_now: UInt64,
) raises DatabaseError -> Opened:
    """Opens the writing sessions at start: the connect, the shared lock, the migrations, the epoch and this instance's row,
    the load, then the rest of the pool's sessions, each with the shared lock.

    Raises `DatabaseError`: the database is not up, refused, holds the lock for another session, holds a newer schema, a
    migration failed, or the state does not load."""
    var session = locked(dial, statements)
    var set: List[Migration]
    try:
        set = checked(shipped())
    except e:
        raise DatabaseError.schema(String(e))
    var runner = MigrateSession(session^)
    var pause = SleepPause()
    var ran: List[Int]
    try:
        ran = apply_with(runner, set, options.migrate, pause)
    except e:
        raise DatabaseError.schema(String(e))
    session = runner^.into_session()
    if len(ran) > 0:
        info["the database's migrations ran", "hostkeeper_coordinator_store.postgres"](
            Field("ran", ArgI64(Int64(len(ran))))
        )
    var started: _Epoch
    try:
        started = _raise_epoch(session, options, holder, now_unix)
        _ = restamp(session)
    except fail:
        raise _refused(fail)
    var loading: Loading
    try:
        loading = load(session, spent_now)
    except e:
        raise DatabaseError.load(String(e))
    var last: UInt64
    try:
        last = _counter(session)
    except fail:
        raise _refused(fail)
    # The pool's sessions, and one more for heartbeats' decisions (`pool.mojo`).
    var sessions = List[Session]()
    sessions.append(session^)
    for _ in range(options.pool):
        sessions.append(locked(dial, statements))
    return Opened(sessions^, started.epoch, loading.loaded.copy(), loading.versions.copy(), last, started.instance.copy())
