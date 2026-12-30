# =============================================================================
# store_core.mojo -- what the handles of one Postgres store share: its writers, its link, its copies' versions, the reading
# session and the changes whose commit is in flight.
# =============================================================================
#
# The port of `Inner`, `Reader`, `Owned`'s keeping and `Postgres::{read, reserve}` of
# crates/hostkeeper-coordinator/src/store/postgres/mod.rs. `postgres.mojo`'s store and an edit's transaction (`pg_edit.mojo`)
# each hold an `ArcPointer[Core]`: the one place the shared state lives, below both.
#
# Differences from the Rust code:
# - No thread: the reading session is taken from its slot for a read and put back after it (a read that finds the slot
#   empty makes a session of its own, and the slot keeps the last one put back), where Rust has a `Worker<Reader>` that
#   runs its reads in turn. A read runs inline on its caller (`ReadJob`, a struct that keeps its answer).
# - The commit of an edit names its change by a token (`Optional[UInt64]` of `writer.mojo`); the `Owned` change is kept here
#   under the token until the commit is answered, and a revival that settles a commit of unknown outcome hands it back
#   (`take_owned`, for `Landing`).
# - `last_seq` is a counter behind the core's lock (Rust's `AtomicU64::fetch_max`).
# - No beat thread: `instance.beat` is called by the coordinator at its own beat (`Postgres.beat_instance`).
# - The test seams `statements`, `fault` and `between` are not fields: `statements` is the `StatementCount` of the sessions
#   (public), `fault` is a field of each writer, and no test of this port reads between the two reads of a reload.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_coordinator_store.commit import Owned
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.instance import Instance
from hostkeeper_coordinator_store.link import Link
from hostkeeper_coordinator_store.parts import Known
from hostkeeper_coordinator_store.pool import Pool
from hostkeeper_coordinator_store.session import Dial, Session, StatementCount


trait ReadJob:
    """What runs on the reading session: it keeps its answer, and what failed, in its fields."""

    def run(mut self, mut session: Session) -> Bool:
        """Runs on `session`; false when the read ended the session (a failure that closed it or that the server ended
        it with), so that it is made again."""
        ...


struct _Kept(Copyable, Movable):
    """A change kept under its token."""

    var token: UInt64
    var change: Owned

    def __init__(out self, token: UInt64, var change: Owned):
        self.token = token
        self.change = change^


struct Core(Movable):
    """The state the handles of one store share."""

    var pool: Pool
    """The writing sessions: the pool of `--database-pool` and, last, the one for heartbeats' decisions."""
    var link: Link
    var known: Known
    """The version of each part this instance's copy of it carries."""
    var epoch: UInt64
    var instance: Instance
    var gate_wait_ms: Int
    """How long an edit waits for its locks (`--operator-gate-wait-ms`)."""
    var fleet: Timing
    """The times the beat statement of the fleet's rows reads."""
    var dial: Dial
    var statements: StatementCount
    var mutex: SpinMutex
    var last_seq: UInt64
    var next_token: UInt64
    var kept: List[_Kept]
    var reader: Optional[Session]

    def __init__(
        out self,
        var pool: Pool,
        var link: Link,
        var known: Known,
        epoch: UInt64,
        var instance: Instance,
        gate_wait_ms: Int,
        fleet: Timing,
        var dial: Dial,
        var statements: StatementCount,
        last_seq: UInt64,
    ):
        self.pool = pool^
        self.link = link^
        self.known = known^
        self.epoch = epoch
        self.instance = instance^
        self.gate_wait_ms = gate_wait_ms
        self.fleet = fleet
        self.dial = dial^
        self.statements = statements^
        self.mutex = SpinMutex()
        self.last_seq = last_seq
        self.next_token = 1
        self.kept = List[_Kept]()
        self.reader = Optional[Session]()


def read_on[J: ReadJob](core: ArcPointer[Core], mut job: J) -> Optional[String]:
    """Runs `job` on the read-only session (`Postgres::read`): none when it ran, whatever its own answer; otherwise why
    the session could not be made. The session is made when a read first needs it and again after it is lost."""
    core[].mutex.lock()
    var held = Optional[Session]()
    swap(held, core[].reader)
    core[].mutex.unlock()
    var session: Session
    if held:
        session = held.take()
    else:
        try:
            session = core[].dial.connect(core[].statements, True)
        except fail:
            return Optional[String](String(fail))
    var good = job.run(session)
    if good and not session.closed():
        core[].mutex.lock()
        core[].reader = Optional[Session](session^)
        core[].mutex.unlock()
    return Optional[String]()


def reserve(core: ArcPointer[Core], lines_last: Optional[UInt64]):
    """Notes that the audit lines up to the number `lines_last` are written: `last_seq` is at least it
    (`Postgres::reserve`, the newest line of a commit's lines)."""
    if not lines_last:
        return
    core[].mutex.lock()
    if lines_last.value() > core[].last_seq:
        core[].last_seq = lines_last.value()
    core[].mutex.unlock()


def newest_seq(core: ArcPointer[Core]) -> UInt64:
    """The number of the newest audit line this store knows is written."""
    core[].mutex.lock()
    var seq = core[].last_seq
    core[].mutex.unlock()
    return seq


def keep_change(core: ArcPointer[Core], var change: Owned) -> UInt64:
    """Keeps `change` until its commit is answered, and answers the token that names it."""
    core[].mutex.lock()
    var token = core[].next_token
    core[].next_token += 1
    core[].kept.append(_Kept(token, change^))
    core[].mutex.unlock()
    return token


def take_owned(core: ArcPointer[Core], token: UInt64) -> Optional[Owned]:
    """The change kept under `token`, which is no longer kept: none when it was already taken."""
    core[].mutex.lock()
    var found = Optional[Owned]()
    for i in range(len(core[].kept)):
        if core[].kept[i].token == token:
            var one = core[].kept.pop(i)
            found = Optional[Owned](one.change.copy())
            break
    core[].mutex.unlock()
    return found^


def stop_core(core: ArcPointer[Core]):
    """Stops the store's sessions, its lock released (`Postgres::stop`): what a test does before it starts a store again
    on the same database, and what dropping the last handle does by itself."""
    core[].pool.stop()
    core[].mutex.lock()
    var held = Optional[Session]()
    swap(held, core[].reader)
    core[].mutex.unlock()
    if held:
        var session = held.take()
        session.close()
