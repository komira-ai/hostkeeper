# =============================================================================
# pg_alerts.mojo -- the alerts observed now as rows of `alerts`: `PgAlerts`, the `AlertRows` over the Postgres store.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/alert_rows.rs (migration `0025`; docs/design/coordinator-multi-instance.md,
# section 9, job `alerts`): so that of any number of coordinators exactly one logs an alert when it is first observed, the one whose
# insert made its row. A note deletes the rows of the alerts not found, inserts the ones found (`ON CONFLICT DO NOTHING`, each subject
# once) and reads every row back, in one transaction; the keys made are the ones whose insert returned. A read of the first seconds is
# made on the read-only session and writes nothing. The statements are the Rust's text.
#
# The write runs on a writer of the store's pool and the read on the store's read-only session, as `PgBaselines`' do.
#
# Differences from the Rust:
# - `PgAlerts` is generic over the clock of the `Postgres` store it is made over, and holds the store's shared state
#   (`ArcPointer[Core]`), where Rust holds a clone of the store.
# - The store's reading session is made again when a read needs it (store_core.read_on), so a read after `Postgres.stop` dials the
#   database anew where the Rust's stopped store refuses it.
# - The rows are matched to the keys by `Key.flat`, a text in which no two keys agree, where Rust keys a `BTreeMap` by the array.
# =============================================================================

from std.memory import ArcPointer

from db_postgres.wire.pg_types import PgRows, PgValue

from hostkeeper_oidc.spent import Clock

from hostkeeper_coordinator_store.on_writer import on_writer
from hostkeeper_coordinator_store.pg_error import ends_session
from hostkeeper_coordinator_store.pool import WriterJob
from hostkeeper_coordinator_store.postgres import Postgres
from hostkeeper_coordinator_store.rows import Ty, Val
from hostkeeper_coordinator_store.session import Session, int8_at, text_at
from hostkeeper_coordinator_store.store_core import Core, ReadJob, read_on
from hostkeeper_coordinator_store.writer import Tx, TxWork, Writer as StoreWriter
from hostkeeper_coordinator_store.writer_types import Halt, WriteFail

from hostkeeper_coordinator_alerts.alert_rows import AlertRows, AlertRowsFailure, I64_MAX, Key, Noted

comptime _FOUND: StaticString = (
    "unnest($1::text[], $2::text[], $3::text[], $4::text[], $5::text[], $6::text[]) AS u(kind, service, host, version, request,"
    " other_host)"
)
comptime _HELD: StaticString = "SELECT kind, service, host, version, request, other_host, first_unix FROM alerts"


def _delete_sql() -> String:
    """The statement that deletes the rows of the alerts not found."""
    return (
        "DELETE FROM alerts a WHERE NOT EXISTS (SELECT 1 FROM "
        + String(_FOUND)
        + ' WHERE (u.kind, u.service, u."host", u.version, u.request, u.other_host) = (a.kind, a.service, a."host", a.version,'
        " a.request, a.other_host))"
    )


def _insert_sql() -> String:
    """The statement that inserts the alerts found, each subject once, and answers the keys it made."""
    return (
        "INSERT INTO alerts (kind, service, host, version, request, other_host, first_unix) SELECT DISTINCT u.kind, u.service,"
        ' u."host", u.version, u.request, u.other_host, $7::bigint FROM '
        + String(_FOUND)
        + " ON CONFLICT DO NOTHING RETURNING kind, service, host, version, request, other_host"
    )


def _key_at(rows: PgRows, row: Int) raises Halt -> Key:
    """The key of the row `row` of `rows`: its first six columns."""
    try:
        return Key(
            text_at(rows, row, 0),
            text_at(rows, row, 1),
            text_at(rows, row, 2),
            text_at(rows, row, 3),
            text_at(rows, row, 4),
            text_at(rows, row, 5),
        )
    except fail:
        raise Halt.pg(fail)


def _held_of(rows: PgRows) raises Halt -> Dict[String, Int64]:
    """Every row of `alerts` as its key's `flat` text and its first second."""
    var held = Dict[String, Int64]()
    for i in range(rows.__len__()):
        var first: Int64
        try:
            first = int8_at(rows, i, 6)
        except fail:
            raise Halt.pg(fail)
        held[_key_at(rows, i).flat()] = first
    return held^


def _columns(found: List[Key]) -> List[PgValue]:
    """The six text arrays of the keys, one per column of the key."""
    var columns = List[List[String]]()
    for _ in range(6):
        columns.append(List[String]())
    for i in range(len(found)):
        var parts = found[i].parts()
        for c in range(6):
            columns[c].append(parts[c].copy())
    var out = List[PgValue]()
    for c in range(6):
        out.append(Val.texts(columns[c]).param(Ty.TEXTS))
    return out^


struct _Note(TxWork):
    """A write: the note of one observation, in one transaction, and what it answered."""

    var found: List[Key]
    var at: Int64
    var noted: List[Noted]

    def __init__(out self, var found: List[Key], at: Int64):
        self.found = found^
        self.at = at
        self.noted = List[Noted]()

    def run(mut self, mut tx: Tx) raises Halt:
        _ = tx.execute(_delete_sql(), _columns(self.found))
        var params = _columns(self.found)
        params.append(PgValue.int8(self.at))
        var made_rows = tx.query(_insert_sql(), params^)
        var made = List[String]()
        for i in range(made_rows.__len__()):
            made.append(_key_at(made_rows, i).flat())
        var first = _held_of(tx.query(String(_HELD), List[PgValue]()))
        self.noted = List[Noted]()
        for i in range(len(self.found)):
            var flat = self.found[i].flat()
            # A subject found twice is new once.
            var new = False
            for m in range(len(made)):
                if made[m] == flat:
                    _ = made.pop(m)
                    new = True
                    break
            var held = first.get(flat)
            var at = held.value() if held else self.at
            self.noted.append(Noted(UInt64(at) if at > 0 else UInt64(0), new))


struct _WriteJob(WriterJob):
    var body: _Note
    var fail: Optional[WriteFail]

    def __init__(out self, var body: _Note):
        self.body = body^
        self.fail = Optional[WriteFail]()

    def run(mut self, mut writer: StoreWriter):
        try:
            writer.transact(Optional[UInt64](), self.body)
        except e:
            self.fail = Optional[WriteFail](e^)


struct _Fetch(ReadJob):
    """The read of every row: its rows, or why it failed."""

    var rows: Optional[PgRows]
    var fail: Optional[String]

    def __init__(out self):
        self.rows = Optional[PgRows]()
        self.fail = Optional[String]()

    def run(mut self, mut session: Session) -> Bool:
        try:
            self.rows = Optional[PgRows](session.query(String(_HELD), List[PgValue]()))
        except fail:
            var ends = ends_session(fail.text, fail.closed)
            self.fail = Optional[String](String(fail))
            return not ends
        return True


struct PgAlerts[C: Clock & Copyable](AlertRows, Copyable, Movable, Writable):
    """The alert rows of a coordinator over a database."""

    var core: ArcPointer[Core]

    def __init__(out self, var core: ArcPointer[Core]):
        self.core = core^

    @staticmethod
    def over(store: Postgres[Self.C]) -> Self:
        """The alert rows of `store`: they share its sessions."""
        return Self(store.core())

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PgAlerts { .. }")

    def firsts(self, found: List[Key]) raises AlertRowsFailure -> List[Optional[UInt64]]:
        var job = _Fetch()
        var unread = read_on(self.core, job)
        if unread:
            raise AlertRowsFailure(unread.value())
        if job.fail:
            raise AlertRowsFailure(job.fail.value())
        var held: Dict[String, Int64]
        try:
            held = _held_of(job.rows.take())
        except halt:
            raise AlertRowsFailure(String(halt))
        var out = List[Optional[UInt64]]()
        for i in range(len(found)):
            var first = held.get(found[i].flat())
            if first:
                out.append(Optional[UInt64](UInt64(first.value()) if first.value() > 0 else UInt64(0)))
            else:
                out.append(Optional[UInt64]())
        return out^

    def note(self, found: List[Key], at_unix: UInt64) raises AlertRowsFailure -> List[Noted]:
        var at = Int64(min(at_unix, I64_MAX))
        var job = _WriteJob(_Note(found.copy(), at))
        try:
            on_writer(self.core[].pool, self.core[].link, job)
        except fail:
            raise AlertRowsFailure(fail.why)
        if job.fail:
            raise AlertRowsFailure(job.fail.value().why)
        return job.body.noted.copy()
