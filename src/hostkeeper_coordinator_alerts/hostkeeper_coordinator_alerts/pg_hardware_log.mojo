# =============================================================================
# pg_hardware_log.mojo -- the hardware event log as rows of `hardware_events`: `PgHardwareLog`, the `HardwareLog` over the Postgres store.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/hardware_rows.rs (migration `0033`; docs/design/host-health-alerts.md,
# section 2.3): one row per record, keyed by the host and the record's `event_id`. A write inserts each record on that key in one
# transaction, and a row the table holds already is left as it is (`ON CONFLICT DO NOTHING`), so a record two coordinators receive is
# one row. A page is read on the read-only session, newest first, the keys compared byte by byte (`COLLATE "C"`), as
# `Query.page_of` orders them.
#
# The write runs on a writer of the store's pool and the read on the store's read-only session, as `PgRecords`' do; the statements
# are the Rust's text.
#
# Differences from the Rust:
# - `PgHardwareLog` is generic over the clock of the `Postgres` store it is made over, and holds the store's shared state
#   (`ArcPointer[Core]`), where Rust holds a clone of the store.
# - A write is a struct that keeps its answer in its fields (`_Insert`, a `TxWork`, run by `_WriteJob` on a writer of the pool), and a
#   read a struct that keeps its rows (`_Fetch`, a `ReadJob`), as `pg_records.mojo`'s are.
# - The store's reading session is made again when a read needs it (store_core.read_on), so a read after `Postgres.stop` dials
#   the database anew where the Rust's stopped store refuses it.
# =============================================================================

from std.memory import ArcPointer

from db_postgres.wire.pg_types import PgRows, PgValue

from hostkeeper_oidc.spent import Clock

from hostkeeper_coordinator_store.on_writer import on_writer
from hostkeeper_coordinator_store.pg_error import ends_session
from hostkeeper_coordinator_store.pool import WriterJob
from hostkeeper_coordinator_store.postgres import Postgres
from hostkeeper_coordinator_store.rows import Ty, Val
from hostkeeper_coordinator_store.session import Session, bool_at, int8_at, text_at
from hostkeeper_coordinator_store.store_core import Core, ReadJob, read_on
from hostkeeper_coordinator_store.writer import Tx, TxWork, Writer as StoreWriter
from hostkeeper_coordinator_store.writer_types import Halt, WriteFail

from hostkeeper_coordinator_alerts.hardware_log import HardwareLog, LogFailure
from hostkeeper_coordinator_alerts.hardware_record import Query, Record

comptime COLUMNS: StaticString = (
    "host_id, event_id, machine_serial, time_unix, observed_unix, boot_id, of_previous_boot, component, subject, severity, state,"
    " source, code, message, raw, about, by_name"
)
"""The columns of a row, in the order a page reads them."""

comptime _INSERT: StaticString = (
    "INSERT INTO hardware_events (host_id, event_id, machine_serial, time_unix, observed_unix, boot_id, of_previous_boot, component,"
    " subject, severity, state, source, code, message, raw, about, by_name) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11,"
    " $12, $13, $14, $15, $16, $17) ON CONFLICT (host_id, event_id) DO NOTHING"
)

comptime _PAGE: StaticString = (
    "SELECT host_id, event_id, machine_serial, time_unix, observed_unix, boot_id, of_previous_boot, component, subject, severity,"
    " state, source, code, message, raw, about, by_name FROM hardware_events"
    " WHERE ($1::text IS NULL OR host_id = $1::text)"
    " AND ($2::text IS NULL OR machine_serial = $2::text)"
    " AND time_unix >= $3::bigint"
    " AND ($4::text IS NULL OR component = $4::text)"
    " AND (cardinality($5::text[]) = 0 OR severity = ANY($5::text[]))"
    ' AND ($6::bigint IS NULL OR (time_unix, host_id COLLATE "C", event_id COLLATE "C")'
    ' < ($6::bigint, $7::text COLLATE "C", $8::text COLLATE "C"))'
    ' ORDER BY time_unix DESC, host_id COLLATE "C" DESC, event_id COLLATE "C" DESC'
    " LIMIT $9::bigint"
)


def _int(n: UInt64) raises LogFailure -> Int64:
    """`n` as a `bigint`.

    Raises `LogFailure`: `n` is above the largest time the database keeps."""
    if n > UInt64(9223372036854775807):
        raise LogFailure(String(n) + " is above the largest time the database keeps")
    return Int64(n)


def _secs(n: Int64) -> UInt64:
    """The `bigint` `n` as seconds: 0 for one below (the table refuses those)."""
    if n < 0:
        return 0
    return UInt64(n)


def _text(value: String) -> PgValue:
    return Val.text(value).param(Ty.TEXT)


def _integer(value: Int64) -> PgValue:
    return Val.integer(value).param(Ty.INT)


def _row_params(record: Record, time: Int64, observed: Int64) -> List[PgValue]:
    """The 17 values of the insert of `record`, whose times are `time` and `observed`."""
    var out = List[PgValue]()
    out.append(_text(record.host_id))
    out.append(_text(record.event_id))
    out.append(_text(record.machine_serial))
    out.append(_integer(time))
    out.append(_integer(observed))
    out.append(_text(record.boot_id))
    out.append(Val.boolean(record.of_previous_boot).param(Ty.BOOL))
    out.append(_text(record.component))
    out.append(_text(record.subject))
    out.append(_text(record.severity))
    out.append(_text(record.state))
    out.append(_text(record.source))
    out.append(_text(record.code))
    out.append(_text(record.message))
    out.append(_text(record.raw))
    out.append(_text(record.about))
    out.append(_text(record.by))
    return out^


def _record_of(rows: PgRows, at: Int) raises LogFailure -> Record:
    """The record of the row `at`, read in `COLUMNS`' order."""
    var out = Record()
    try:
        out.host_id = text_at(rows, at, 0)
        out.event_id = text_at(rows, at, 1)
        out.machine_serial = text_at(rows, at, 2)
        out.time_unix = _secs(int8_at(rows, at, 3))
        out.observed_unix = _secs(int8_at(rows, at, 4))
        out.boot_id = text_at(rows, at, 5)
        out.of_previous_boot = bool_at(rows, at, 6)
        out.component = text_at(rows, at, 7)
        out.subject = text_at(rows, at, 8)
        out.severity = text_at(rows, at, 9)
        out.state = text_at(rows, at, 10)
        out.source = text_at(rows, at, 11)
        out.code = text_at(rows, at, 12)
        out.message = text_at(rows, at, 13)
        out.raw = text_at(rows, at, 14)
        out.about = text_at(rows, at, 15)
        out.by = text_at(rows, at, 16)
    except fail:
        raise LogFailure(String(fail))
    return out^


struct _Insert(TxWork):
    """A write: one insert for each record, in one transaction."""

    var rows: List[List[PgValue]]

    def __init__(out self, var rows: List[List[PgValue]]):
        self.rows = rows^

    def run(mut self, mut tx: Tx) raises Halt:
        for i in range(len(self.rows)):
            _ = tx.execute(String(_INSERT), self.rows[i].copy())


struct _WriteJob(WriterJob):
    var body: _Insert
    var fail: Optional[WriteFail]

    def __init__(out self, var body: _Insert):
        self.body = body^
        self.fail = Optional[WriteFail]()

    def run(mut self, mut writer: StoreWriter):
        try:
            writer.transact(Optional[UInt64](), self.body)
        except e:
            self.fail = Optional[WriteFail](e^)


struct _Fetch(ReadJob):
    """One query on the reading session: its rows, or why it failed."""

    var params: List[PgValue]
    var rows: Optional[PgRows]
    var fail: Optional[String]

    def __init__(out self, var params: List[PgValue]):
        self.params = params^
        self.rows = Optional[PgRows]()
        self.fail = Optional[String]()

    def run(mut self, mut session: Session) -> Bool:
        try:
            self.rows = Optional[PgRows](session.query(String(_PAGE), self.params))
        except fail:
            var ends = ends_session(fail.text, fail.closed)
            self.fail = Optional[String](String(fail))
            return not ends
        return True


struct PgHardwareLog[C: Clock & Copyable](HardwareLog, Copyable, Movable, Writable):
    """The hardware event log of a coordinator over a database."""

    var core: ArcPointer[Core]

    def __init__(out self, var core: ArcPointer[Core]):
        self.core = core^

    @staticmethod
    def over(store: Postgres[Self.C]) -> Self:
        """The hardware event log of `store`: it shares its sessions."""
        return Self(store.core())

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PgHardwareLog { .. }")

    def write(self, records: List[Record]) raises LogFailure:
        var rows = List[List[PgValue]]()
        for i in range(len(records)):
            rows.append(_row_params(records[i], _int(records[i].time_unix), _int(records[i].observed_unix)))
        var job = _WriteJob(_Insert(rows^))
        try:
            on_writer(self.core[].pool, self.core[].link, job)
        except fail:
            raise LogFailure(fail.why)
        if job.fail:
            raise LogFailure(job.fail.value().why)

    def page(self, query: Query) raises LogFailure -> List[Record]:
        var params = List[PgValue]()
        params.append(Val.text_or_null(query.host_id).param(Ty.TEXT))
        params.append(Val.text_or_null(query.serial).param(Ty.TEXT))
        params.append(_integer(_int(query.since_unix)))
        params.append(Val.text_or_null(query.component).param(Ty.TEXT))
        params.append(Val.texts(query.severities).param(Ty.TEXTS))
        if query.after:
            ref after = query.after.value()
            params.append(_integer(_int(after.time_unix)))
            params.append(_text(after.host_id))
            params.append(_text(after.event_id))
        else:
            params.append(Val.null().param(Ty.INT))
            params.append(Val.null().param(Ty.TEXT))
            params.append(Val.null().param(Ty.TEXT))
        params.append(_integer(Int64(query.limit)))
        var job = _Fetch(params^)
        var unread = read_on(self.core, job)
        if unread:
            raise LogFailure(unread.value())
        if job.fail:
            raise LogFailure(job.fail.value())
        var rows = job.rows.take()
        var out = List[Record]()
        for i in range(rows.__len__()):
            out.append(_record_of(rows, i))
        return out^
