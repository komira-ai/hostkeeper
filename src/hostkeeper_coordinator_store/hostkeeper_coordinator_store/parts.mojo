# =============================================================================
# parts.mojo -- the parts of the state as rows, read whole with their versions in one snapshot.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/parts.rs (docs/design/coordinator-multi-instance.md, section
# 6): each part's tables, read whole; the version of each part (`state_versions`); and the rule that a copy of a part is
# read with its version in one snapshot, the version first, so that a copy never carries a version newer than its rows.
#
# Every transaction that writes a part's rows moves its version on before it commits. A copy read in one snapshot that
# holds version `v` therefore holds exactly the rows of `v`: a commit after the snapshot changes neither. Read in two (the
# rows, then a commit of `v + 1`, then the version) the old rows would be labelled `v + 1`, and the copy would never be
# found older than the rows again until the next change of that part.
#
# The ops part carries with its tables the ring of the last changes (the audit lines that are not audit-only) and the
# hosts' facts generations (`enrollment_hosts.facts_generation`, raised in the transaction of the change that raises
# them), so that a host is never told a generation newer than the labels it is sent with.
#
# Differences from the Rust code:
# - A closure the Rust passes is a struct that keeps its answer in its fields (`SnapshotRead`, `Between`).
# - `Postgres::stale_parts` and `reload_part` are `stale_parts` and `reload_part` over a session and a `Known`, which the
#   store calls on its reading session; the check that the link is up before reading is the store's.
# - The `BTreeMap<Part, i64>` of versions is `Versions`, and the mutex of `Known` is komira's `SpinMutex` behind an
#   `ArcPointer` (a copy of a `Known` is another handle to the same versions).
# - `logged_of` (the audit line of a row of `audit`, which `postgres/mod.rs` holds) is here, with the six actions of
#   `AuditOnly` (audit_actions.rs), because the ring is the first to read the audit's rows.
# =============================================================================

from std.memory import ArcPointer

from db_postgres.wire.pg_types import PgRows, PgValue
from log import ArgStr, Field, debug
from sync import SpinMutex

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.at import int_of, place
from hostkeeper_coordinator_store.audit import AUDIT_RING, AuditEntry, AuditLine, Detail, Logged
from hostkeeper_coordinator_store.backend import Loaded, SpentId
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.desired import SeqMap
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld
from hostkeeper_coordinator_store.edit import Facts, Fresh, OpsFresh, Part, all_parts
from hostkeeper_coordinator_store.errors import IoError, OpsError, StoreError
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.queue_seq import read as read_seqs
from hostkeeper_coordinator_store.rows import Table, Tables, null_at
from hostkeeper_coordinator_store.rows_small import ACCOUNTS_TABLES, LAYOUT_TABLES, accounts_of, layout_of
from hostkeeper_coordinator_store.session import Session, int8_at, text_at
from hostkeeper_coordinator_store.state_desired import (
    DESIRED_TABLES,
    VERDICTS_TABLES,
    desired_of,
    verdicts_of,
)
from hostkeeper_coordinator_store.state_ops_of import ops_of
from hostkeeper_coordinator_store.state_ops_rows import ops_tables

# =============================================================================
# The versions this coordinator's copies carry.
# =============================================================================


struct Versions(Copyable, Equatable, Movable, Writable):
    """The version of each part: none for a part with no version known (`BTreeMap<Part, i64>`)."""

    var _held: List[Optional[Int64]]

    def __init__(out self):
        self._held = List[Optional[Int64]]()
        for _ in range(5):
            self._held.append(Optional[Int64]())

    def get(self, part: Part) -> Optional[Int64]:
        """The version of `part`, if one is known."""
        return self._held[part.index].copy()

    def set(mut self, part: Part, version: Int64):
        """Records that `part` carries `version`."""
        self._held[part.index] = Optional[Int64](version)

    def forget(mut self, part: Part):
        """Records that no version of `part` is known."""
        self._held[part.index] = Optional[Int64]()

    def __eq__(self, other: Self) -> Bool:
        for i in range(5):
            if not _same(self._held[i], other._held[i]):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("{")
        var first = True
        for part in all_parts():
            var version = self.get(part)
            if version:
                if not first:
                    writer.write(", ")
                first = False
                writer.write(part, ": ", version.value())
        writer.write("}")


def _same(a: Optional[Int64], b: Optional[Int64]) -> Bool:
    if a:
        return Bool(b) and a.value() == b.value()
    return not b


struct _KnownCell(Movable):
    var mutex: SpinMutex
    var versions: Versions

    def __init__(out self, var versions: Versions):
        self.mutex = SpinMutex()
        self.versions = versions^


struct Known(Copyable, Movable):
    """The version of each part this coordinator's copy of it carries: none for a part whose copy is not known to match
    any version (a commit of it whose outcome was not known). A copy of a `Known` is another handle to the same
    versions."""

    var _cell: ArcPointer[_KnownCell]

    def __init__(out self):
        self._cell = ArcPointer[_KnownCell](_KnownCell(Versions()))

    @staticmethod
    def of(var versions: Versions) -> Known:
        """The versions `versions`, as a load read them."""
        var known = Known()
        known._cell[].versions = versions^
        return known^

    def get(self, part: Part) -> Optional[Int64]:
        """The version the copy of `part` carries."""
        self._cell[].mutex.lock()
        var version = self._cell[].versions.get(part)
        self._cell[].mutex.unlock()
        return version^

    def set(self, part: Part, version: Int64):
        """Records that the copy of `part` now carries `version`."""
        self._cell[].mutex.lock()
        self._cell[].versions.set(part, version)
        self._cell[].mutex.unlock()

    def forget(self, part: Part):
        """Records that the copy of `part` matches no version known: the next request reads it again."""
        self._cell[].mutex.lock()
        self._cell[].versions.forget(part)
        self._cell[].mutex.unlock()


# =============================================================================
# The rows of a part.
# =============================================================================


def tables_of(part: Part) -> List[Table]:
    """The tables of `part`."""
    if part == Part.DESIRED:
        return DESIRED_TABLES()
    if part == Part.OPS:
        return ops_tables()
    if part == Part.ACCOUNTS:
        return ACCOUNTS_TABLES()
    if part == Part.LAYOUT:
        return LAYOUT_TABLES()
    return VERDICTS_TABLES()


def AUDIT_ONLY() -> List[String]:
    """The actions of the audit lines that change no operations state, the console's (`AuditOnly::ALL`, in the order of
    the design): they stay out of the ring."""
    var out = List[String]()
    out.append("console_open")
    out.append("console_close")
    out.append("console_denied")
    out.append("power_action")
    out.append("boot_device_set")
    out.append("console_coordinator_start")
    return out^


struct Raw(Copyable, Movable):
    """What a part's rows are, as read: its tables, and for the ops part its ring and the facts generations."""

    var part: Part
    var tables: Tables
    var ring: List[AuditEntry]
    var facts: Facts
    var seqs: SeqMap
    """For the desired part, the numbers its versions were set under (`queue_seq.mojo`)."""

    def __init__(out self, part: Part):
        self.part = part
        self.tables = Tables()
        self.ring = List[AuditEntry]()
        self.facts = Facts()
        self.seqs = SeqMap()

    def fresh(self) raises BackendError -> Fresh:
        """The part as the store holds it, in a `Fresh` of that part alone.

        Raises `BackendError`: the rows hold what this build refuses."""
        var fresh = Fresh()
        if self.part == Part.DESIRED:
            var held: DesiredHeld
            try:
                held = desired_of(self.tables)
            except e:
                raise BackendError.of_desired(e)
            held.seqs = self.seqs.copy()
            fresh.desired = Optional[DesiredHeld](held^)
        elif self.part == Part.OPS:
            var ops: OpsState
            try:
                ops = ops_of(self.tables)
            except e:
                raise BackendError.of_ops(e)
            ops.audit = self.ring.copy()
            fresh.ops = Optional[OpsFresh](OpsFresh(ops^, self.facts.copy()))
        elif self.part == Part.ACCOUNTS:
            try:
                fresh.accounts = Optional[Accounts](accounts_of(self.tables))
            except e:
                raise BackendError.of_accounts(e)
        elif self.part == Part.LAYOUT:
            try:
                fresh.layout = Optional[Layout](layout_of(self.tables))
            except e:
                raise BackendError.of_layout(e)
        else:
            try:
                fresh.verdicts = Optional[VerdictsHeld](verdicts_of(self.tables))
            except e:
                raise BackendError.of_verdicts(e)
        return fresh^


def _opt_text(rows: PgRows, row: Int, col: Int) raises Fail -> Optional[String]:
    if null_at(rows, row, col):
        return Optional[String]()
    return Optional[String](text_at(rows, row, col))


def _unsigned(n: Int64) -> UInt64:
    """`u64::try_from(n).unwrap_or_default()`."""
    if n < 0:
        return 0
    return UInt64(n)


def logged_of(rows: PgRows, row: Int) raises Fail -> Logged:
    """The audit line of a row of `audit`, its columns in their order (`seq`, `at_unix`, `by_name`, `action`, `service`,
    `node_id`, `reason`, `host_group`, then `api_token`, of `0027`).

    Raises `Fail`: a cell is not what the column says."""
    return AuditLine(
        _unsigned(int8_at(rows, row, 0)),
        _unsigned(int8_at(rows, row, 1)),
        text_at(rows, row, 2),
        text_at(rows, row, 3),
        Detail(
            _opt_text(rows, row, 4),
            _opt_text(rows, row, 5),
            _opt_text(rows, row, 7),
            _opt_text(rows, row, 6),
            Optional[String](),
            Optional[String](),
            _opt_text(rows, row, 8),
        ),
    ).into_logged()


def _ring(mut session: Session) raises Fail -> List[AuditEntry]:
    """The ring of the last changes: the newest audit lines that are not audit-only (the console's stay out of it, as they
    do in memory), oldest first."""
    var params = List[PgValue]()
    params.append(PgValue.int8(Int64(AUDIT_RING)))
    params.append(PgValue.text_array(AUDIT_ONLY()))
    var rows = session.query(
        "SELECT seq, at_unix, by_name, action, service, node_id, reason, host_group, api_token "
        "FROM audit WHERE action <> ALL($2) ORDER BY seq DESC LIMIT $1",
        params^,
    )
    var out = List[AuditEntry]()
    var n = rows.__len__()
    for i in range(n):
        out.append(logged_of(rows, n - 1 - i).entry.copy())
    return out^


def _facts(mut session: Session) raises Fail -> Facts:
    """The facts generation of every host that has one."""
    var rows = session.query(
        "SELECT host_id, facts_generation FROM enrollment_hosts "
        "WHERE facts_generation IS NOT NULL ORDER BY host_id",
        List[PgValue](),
    )
    var out = Facts()
    for i in range(rows.__len__()):
        _ = out.insert(text_at(rows, i, 0), _unsigned(int8_at(rows, i, 1)))
    return out^


def raw(mut session: Session, part: Part) raises Fail -> Raw:
    """Reads `part`'s rows on `session`, in the transaction it is in.

    Raises `Fail`: the client's error."""
    var out = Raw(part)
    for table in tables_of(part):
        var rows = session.query(table.select(), List[PgValue]())
        _ = out.tables.insert(table.name, table.rows_of(rows))
    if part == Part.OPS:
        out.ring = _ring(session)
        out.facts = _facts(session)
    if part == Part.DESIRED:
        out.seqs = read_seqs(session)
    return out^


def versions(mut session: Session) raises Fail -> Versions:
    """The version of every part, by part.

    Raises `Fail`: the client's error."""
    var rows = session.query("SELECT part, version FROM state_versions", List[PgValue]())
    var out = Versions()
    for part in all_parts():
        for i in range(rows.__len__()):
            if text_at(rows, i, 0) == String(part.name()):
                out.set(part, int8_at(rows, i, 1))
                break
    return out^


# =============================================================================
# A snapshot.
# =============================================================================


trait SnapshotRead:
    """What `in_snapshot` reads: it keeps its answer in its fields."""

    def run(mut self, mut session: Session) raises Fail:
        ...


def _rollback(mut session: Session):
    """Ends the failed transaction. A session that cannot roll back is broken, and its caller drops it."""
    try:
        session.batch("ROLLBACK")
    except:
        pass


def in_snapshot[R: SnapshotRead](mut session: Session, mut read: R) raises Fail:
    """Runs `read` in one read-only transaction of one snapshot (`REPEATABLE READ`) on `session`, rolled back when it
    fails.

    Raises `Fail`: the client's error."""
    session.batch("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
    try:
        read.run(session)
    except fail:
        _rollback(session)
        raise fail.copy()
    session.batch("COMMIT")


trait Between(Movable, Deinitable):
    """What a reload runs between the read of a part's version and the read of its rows: nothing, but for a test that
    commits a change of the part there."""

    def run(mut self):
        ...


struct NoBetween(Between):
    """Nothing, between the two reads."""

    def __init__(out self):
        pass

    def run(mut self):
        pass


struct Reread(Copyable, Movable):
    """A part read again: the version it carries and its rows."""

    var version: Int64
    var raw: Raw

    def __init__(out self, version: Int64, var raw: Raw):
        self.version = version
        self.raw = raw^


struct _Reread[B: Between](SnapshotRead):
    var part: Part
    var known: Optional[Int64]
    var between: Self.B
    var answer: Optional[Reread]

    def __init__(out self, part: Part, known: Optional[Int64], var between: Self.B):
        self.part = part
        self.known = known.copy()
        self.between = between^
        self.answer = Optional[Reread]()

    def run(mut self, mut session: Session) raises Fail:
        var params = List[PgValue]()
        params.append(PgValue.text(String(self.part.name())))
        var rows = session.query_one("SELECT version FROM state_versions WHERE part = $1", params^)
        var version = int8_at(rows, 0, 0)
        if self.known and self.known.value() == version:
            return
        self.between.run()
        self.answer = Optional[Reread](Reread(version, raw(session, self.part)))


def reread[B: Between](
    mut session: Session, part: Part, known: Optional[Int64], var between: B
) raises Fail -> Optional[Reread]:
    """`part` read again on `session` when its version is not `known`: rows and version in one snapshot, the version
    first, `between` run between the two reads. None when the version is `known`.

    Raises `Fail`: the client's error."""
    var job = _Reread[B](part, known, between^)
    in_snapshot(session, job)
    if job.answer:
        return Optional[Reread](job.answer.take())
    return Optional[Reread]()


# =============================================================================
# A load.
# =============================================================================


struct _ReadAll(SnapshotRead):
    """What `load` reads: the versions, every part's rows, and the spent ids' rows."""

    var now: Int64
    var versions: Versions
    var raws: List[Raw]
    var spent: List[SpentId]

    def __init__(out self, now: Int64):
        self.now = now
        self.versions = Versions()
        self.raws = List[Raw]()
        self.spent = List[SpentId]()

    def run(mut self, mut session: Session) raises Fail:
        self.versions = versions(session)
        for part in all_parts():
            self.raws.append(raw(session, part))
        var params = List[PgValue]()
        params.append(PgValue.int8(self.now))
        var rows = session.query(
            "SELECT jti, until_unix FROM spent_tokens WHERE until_unix > $1 ORDER BY jti", params^
        )
        for i in range(rows.__len__()):
            self.spent.append(SpentId(text_at(rows, i, 0), _unsigned(int8_at(rows, i, 1))))


struct Loading(Copyable, Movable):
    """What a load read: everything the database holds for the coordinator, and the version of each part."""

    var loaded: Loaded
    var versions: Versions

    def __init__(out self, var loaded: Loaded, var versions: Versions):
        self.loaded = loaded^
        self.versions = versions^


def unwritten(why: String) -> BackendError:
    """What a store refused because the database could not take the write, as a store that cannot write says it: refused
    `store_failed`."""
    return BackendError.of_ops(OpsError.io(StoreError.io(place("database"), IoError.other(why))))


def _now(now: UInt64) raises BackendError -> Int64:
    try:
        return int_of(now)
    except e:
        raise BackendError.of_desired(e)


def load(mut session: Session, now: UInt64) raises BackendError -> Loading:
    """Everything the database holds for the coordinator, read on `session` at start in one snapshot with the version of
    each part, the spent ids past at `now` left out.

    Raises `BackendError`: what is held cannot be read, or holds what this build refuses."""
    var job = _ReadAll(_now(now))
    try:
        in_snapshot(session, job)
    except fail:
        raise unwritten(String(fail))
    return _loaded_of(job^)


def load_here(mut session: Session, now: UInt64) raises BackendError -> Loaded:
    """`load` in the snapshot of the transaction `session` is already in: an export's.

    Raises `BackendError`, as `load`."""
    var job = _ReadAll(_now(now))
    try:
        job.run(session)
    except fail:
        raise unwritten(String(fail))
    var done = _loaded_of(job^)
    return done.loaded.copy()


def _loaded_of(var read: _ReadAll) raises BackendError -> Loading:
    """The state `read` holds, and the versions read with it."""
    var loaded = Loaded()
    for raw in read.raws:
        var fresh = raw.fresh()
        if fresh.desired:
            loaded.desired = fresh.desired.take()
        if fresh.ops:
            var ops = fresh.ops.take()
            loaded.ops = ops.state.copy()
            loaded.facts = Optional[Facts](ops.facts.copy())
        if fresh.accounts:
            loaded.accounts = fresh.accounts.take()
        if fresh.layout:
            loaded.layout = fresh.layout.take()
        if fresh.verdicts:
            loaded.verdicts = fresh.verdicts.take()
    loaded.spent = read.spent.copy()
    return Loading(loaded^, read.versions.copy())


# =============================================================================
# What the store asks of its reading session.
# =============================================================================


def stale_parts(mut session: Session, known: Known) -> List[Part]:
    """`Backend.stale`: the parts whose versions moved on from this coordinator's copies. A read that fails is logged and
    answers none."""
    var out = List[Part]()
    var held: Versions
    try:
        held = versions(session)
    except fail:
        debug["the versions of the parts could not be read", "hostkeeper_coordinator_store.parts"](
            Field("why", ArgStr(String(fail)))
        )
        return out^
    for part in all_parts():
        if not _same(held.get(part), known.get(part)):
            out.append(part)
    return out^


def reload_part[B: Between](
    mut session: Session, known: Known, part: Part, var between: B
) raises BackendError -> Fresh:
    """`Backend.reload` of `part`: the part read again when its version is not the copy's, an empty `Fresh` when it is.

    Raises `BackendError`: the database could not be read, or holds what this build refuses."""
    var found: Optional[Reread]
    try:
        found = reread(session, part, known.get(part), between^)
    except fail:
        raise unwritten(String(fail))
    if not found:
        return Fresh()
    var read = found.take()
    var fresh = read.raw.fresh()
    known.set(part, read.version)
    return fresh^
