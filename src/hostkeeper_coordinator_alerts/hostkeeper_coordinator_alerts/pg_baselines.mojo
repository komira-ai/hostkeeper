# =============================================================================
# pg_baselines.mojo -- the hosts' capacity baselines as rows of `host_baselines`: `PgBaselines`, the `BaselineStore` over the Postgres
# store.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/baseline_rows.rs (migration `0034`; docs/design/host-health-alerts.md,
# sections 4.3 and 9): one row per host, keyed by the host (compared byte by byte, `COLLATE "C"`), holding the host's `HostBaseline`
# as one JSON document (`HostBaseline.to_json`). A write is an upsert on the host in one transaction, so the row holds the last
# baseline written, whichever coordinator wrote it; a read is made on the read-only session. A row whose document is not a baseline
# fails the read of it, naming the host.
#
# The write runs on a writer of the store's pool and the read on the store's read-only session, as `PgHardwareLog`'s do; the
# statements are the Rust's text.
#
# Differences from the Rust:
# - `PgBaselines` is generic over the clock of the `Postgres` store it is made over, and holds the store's shared state
#   (`ArcPointer[Core]`), where Rust holds a clone of the store.
# - The store's reading session is made again when a read needs it (store_core.read_on), so a read after `Postgres.stop` dials the
#   database anew where the Rust's stopped store refuses it.
# - The words of a document that is not a baseline are komira's JSON reader's after the host's name, not serde's.
# =============================================================================

from std.memory import ArcPointer

from db_postgres.wire.pg_types import PgRows, PgValue

from hostkeeper_oidc.spent import Clock

from hostkeeper_coordinator_store.on_writer import on_writer
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.pg_error import ends_session
from hostkeeper_coordinator_store.pool import WriterJob
from hostkeeper_coordinator_store.postgres import Postgres
from hostkeeper_coordinator_store.rows import Ty, Val
from hostkeeper_coordinator_store.session import Session, text_at
from hostkeeper_coordinator_store.store_core import Core, ReadJob, read_on
from hostkeeper_coordinator_store.writer import Tx, TxWork, Writer as StoreWriter
from hostkeeper_coordinator_store.writer_types import Halt, WriteFail

from hostkeeper_coordinator_alerts.baseline import HostBaseline
from hostkeeper_coordinator_alerts.baseline_store import BaselineFailure, BaselineStore

comptime _GET: StaticString = "SELECT doc FROM host_baselines WHERE host_id = $1"
comptime _ALL: StaticString = "SELECT host_id, doc FROM host_baselines"
comptime _PUT: StaticString = (
    "INSERT INTO host_baselines (host_id, doc) VALUES ($1, $2) ON CONFLICT (host_id) DO UPDATE SET doc = excluded.doc"
)


def _baseline_of(host: String, doc: String) raises BaselineFailure -> HostBaseline:
    """The baseline the document `doc` of `host` holds.

    Raises `BaselineFailure`: the document is not a baseline, naming the host."""
    try:
        return HostBaseline.from_json(doc)
    except why:
        raise BaselineFailure("the baseline of " + host + " in the database is not a baseline: " + String(why))


struct _Upsert(TxWork):
    """A write: the upsert of one host's document, in one transaction."""

    var params: List[PgValue]

    def __init__(out self, var params: List[PgValue]):
        self.params = params^

    def run(mut self, mut tx: Tx) raises Halt:
        _ = tx.execute(String(_PUT), self.params.copy())


struct _WriteJob(WriterJob):
    var body: _Upsert
    var fail: Optional[WriteFail]

    def __init__(out self, var body: _Upsert):
        self.body = body^
        self.fail = Optional[WriteFail]()

    def run(mut self, mut writer: StoreWriter):
        try:
            writer.transact(Optional[UInt64](), self.body)
        except e:
            self.fail = Optional[WriteFail](e^)


struct _Fetch(ReadJob):
    """One query on the reading session: its rows, or why it failed."""

    var sql: String
    var params: List[PgValue]
    var rows: Optional[PgRows]
    var fail: Optional[String]

    def __init__(out self, sql: String, var params: List[PgValue]):
        self.sql = sql.copy()
        self.params = params^
        self.rows = Optional[PgRows]()
        self.fail = Optional[String]()

    def run(mut self, mut session: Session) -> Bool:
        try:
            self.rows = Optional[PgRows](session.query(self.sql, self.params))
        except fail:
            var ends = ends_session(fail.text, fail.closed)
            self.fail = Optional[String](String(fail))
            return not ends
        return True


struct PgBaselines[C: Clock & Copyable](BaselineStore, Copyable, Movable, Writable):
    """The baselines of a coordinator over a database."""

    var core: ArcPointer[Core]

    def __init__(out self, var core: ArcPointer[Core]):
        self.core = core^

    @staticmethod
    def over(store: Postgres[Self.C]) -> Self:
        """The baselines of `store`: they share its sessions."""
        return Self(store.core())

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PgBaselines { .. }")

    def _read(self, sql: String, var params: List[PgValue]) raises BaselineFailure -> PgRows:
        """The rows of `sql` on the reading session."""
        var job = _Fetch(sql, params^)
        var unread = read_on(self.core, job)
        if unread:
            raise BaselineFailure(unread.value())
        if job.fail:
            raise BaselineFailure(job.fail.value())
        return job.rows.take()

    def get(self, host: String) raises BaselineFailure -> Optional[HostBaseline]:
        var params = List[PgValue]()
        params.append(Val.text(host).param(Ty.TEXT))
        var rows = self._read(String(_GET), params^)
        if rows.__len__() == 0:
            return Optional[HostBaseline]()
        var doc: String
        try:
            doc = text_at(rows, 0, 0)
        except fail:
            raise BaselineFailure(String(fail))
        return Optional[HostBaseline](_baseline_of(host, doc))

    def all(self) raises BaselineFailure -> OrderedMap[HostBaseline]:
        var rows = self._read(String(_ALL), List[PgValue]())
        var out = OrderedMap[HostBaseline]()
        for i in range(rows.__len__()):
            var host: String
            var doc: String
            try:
                host = text_at(rows, i, 0)
                doc = text_at(rows, i, 1)
            except fail:
                raise BaselineFailure(String(fail))
            _ = out.insert(host, _baseline_of(host, doc))
        return out^

    def put(self, host: String, baseline: HostBaseline) raises BaselineFailure:
        var params = List[PgValue]()
        params.append(Val.text(host).param(Ty.TEXT))
        params.append(Val.text(baseline.to_json()).param(Ty.TEXT))
        var job = _WriteJob(_Upsert(params^))
        try:
            on_writer(self.core[].pool, self.core[].link, job)
        except fail:
            raise BaselineFailure(fail.why)
        if job.fail:
            raise BaselineFailure(job.fail.value().why)
