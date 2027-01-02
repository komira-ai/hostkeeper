# =============================================================================
# ssh_ledger_pg.mojo -- the SSH ledger in the database: `PgLedger`, and the audit-append the book's rows share.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/ssh.rs: the tables of migration 0020, `ssh_cert`, `ssh_revocation` and
# `ssh_audit`, and the sequence `ssh_cert_serial`.
#
# Each call is one transaction of a writing session. It first takes the transaction-level advisory lock of the audit chain
# (`CHAIN_KEY`, the Rust's single bigint key, so a Rust and a Mojo coordinator on one database serialize the chain), so the row it
# appends is the one after the newest, whichever coordinator instance wrote that. The time is the server's (`now()`), so instances
# need not agree on one. Nothing is written when the transaction does not commit.
#
# `begin`, `lock`, `clock`, `append`, `signed` and `unsigned` are public: the tunnel book's own writes append their lines to the same
# chain with them (the Rust's `store/postgres/ssh_book.rs` uses the same functions), and `run_write` runs any `TxWork` on a writer.
#
# Differences from the Rust code:
# - A write is a struct that keeps its answer in its fields (a `TxWork`, run by `WriteJob` on a writer of the pool) where Rust passes a
#   closure; a read is a struct that keeps its rows (`ReadJob`).
# - The newest hash is read as `encode(..., 'hex')` and decoded, for the client reads a `bytea` as text here; the row written is the
#   same bytes.
# - `PgLedger` is made over the core of a `Postgres[C]` store (`PgLedger.over(store)`) and is generic over nothing else.
# =============================================================================

from std.memory import ArcPointer

from db_postgres.wire.pg_types import PgRows, PgValue
from encoding import hex_decode

from hostkeeper_coordinator_store.on_writer import on_writer
from hostkeeper_coordinator_store.pg_error import ends_session
from hostkeeper_coordinator_store.pg_records_rows import bytes_param
from hostkeeper_coordinator_store.pool import WriterJob
from hostkeeper_coordinator_store.postgres import Postgres
from hostkeeper_coordinator_store.rows import Ty, Val
from hostkeeper_coordinator_store.session import Session, int8_at, text_at
from hostkeeper_coordinator_store.store_core import Core, ReadJob, read_on
from hostkeeper_coordinator_store.writer import Tx, TxWork, Writer as StoreWriter
from hostkeeper_coordinator_store.writer_types import Halt, WriteFail
from hostkeeper_oidc.spent import Clock

from hostkeeper_coordinator_ssh.ssh_ledger import (
    Issue,
    Issued,
    Ledger,
    LedgerError,
    Line,
    Revocation,
    chain_hash,
    denied_line,
    genesis,
    revoke_line,
    signed_line,
)

comptime CHAIN_KEY: Int64 = 0x686B73736861
"""The key of the advisory lock of the audit chain; the coordinator's own lock has another (`LOCK_KEY` of the store's writer)."""


def signed(n: UInt64) -> Int64:
    """A number of ours as the database's `bigint`: at most `Int64.max`."""
    if n > UInt64(Int64.max):
        return Int64.max
    return Int64(n)


def unsigned(n: Int64) -> UInt64:
    """A count or a time of the database as the unsigned number it is: a negative one is 0."""
    if n < 0:
        return 0
    return UInt64(n)


def _int8(rows: PgRows, row: Int, col: Int) raises Halt -> Int64:
    try:
        return int8_at(rows, row, col)
    except fail:
        raise Halt.pg(fail)


def lock(mut tx: Tx) raises Halt:
    """Takes the chain's lock for the rest of the transaction."""
    var params = List[PgValue]()
    params.append(PgValue.int8(CHAIN_KEY))
    _ = tx.query_one("SELECT pg_advisory_xact_lock($1)", params)


def clock(mut tx: Tx) raises Halt -> UInt64:
    """Reads the server's time, in seconds: the transaction's start."""
    var rows = tx.query_one("SELECT floor(extract(epoch FROM now()))::bigint", List[PgValue]())
    return unsigned(_int8(rows, 0, 0))


def begin(mut tx: Tx) raises Halt -> UInt64:
    """Takes the chain's lock for the rest of the transaction, and reads the server's time."""
    lock(tx)
    return clock(tx)


def append(mut tx: Tx, line: Line) raises Halt:
    """Appends `line` to the chain, after the newest row, which the caller's lock keeps from changing."""
    var params = List[PgValue]()
    params.append(bytes_param(genesis()))
    var rows = tx.query_one(
        "SELECT encode(coalesce((SELECT hash FROM ssh_audit ORDER BY seq DESC LIMIT 1), $1::bytea), 'hex')", params
    )
    var prev: List[UInt8]
    try:
        prev = hex_decode(text_at(rows, 0, 0))
    except:
        raise Halt.refuse(String("the newest hash of the audit chain is not hex"))
    var hash = chain_hash(prev, line)
    var insert = List[PgValue]()
    insert.append(PgValue.int8(signed(line.at_unix)))
    insert.append(PgValue.text(line.by.copy()))
    insert.append(PgValue.text(line.action.copy()))
    insert.append(Val.text_or_null(line.subject.copy()).param(Ty.TEXT))
    insert.append(PgValue.text(line.detail.copy()))
    insert.append(bytes_param(prev))
    insert.append(bytes_param(hash))
    _ = tx.execute(
        "INSERT INTO ssh_audit (at_unix, by_name, action, subject, detail, prev_hash, hash) VALUES ($1, $2, $3, $4, $5, $6, $7)",
        insert,
    )


# =============================================================================
# Running a write and a read.
# =============================================================================


struct WriteJob[B: TxWork & Movable & Deinitable](WriterJob):
    """A `TxWork` on a writer of the pool: it keeps the body, whose fields are the answer, and why the write failed."""

    var body: Self.B
    var fail: Optional[WriteFail]

    def __init__(out self, var body: Self.B):
        self.body = body^
        self.fail = Optional[WriteFail]()

    def run(mut self, mut writer: StoreWriter):
        try:
            writer.transact(Optional[UInt64](), self.body)
        except e:
            self.fail = Optional[WriteFail](e^)


def run_write[B: TxWork & Movable & Deinitable](core: ArcPointer[Core], mut job: WriteJob[B]) raises LedgerError:
    """Runs `job` as one transaction of a writing session.

    Raises `LedgerError.UNWRITTEN` with the store's words when the store is lost or stopped, or the write does not commit; the body's
    fields are its answer only when this returns."""
    try:
        on_writer(core[].pool, core[].link, job)
    except lost:
        raise LedgerError.unwritten(lost.why)
    if job.fail:
        raise LedgerError.unwritten(job.fail.value().why)


struct _Read(ReadJob):
    """One query on the reading session: its rows, or why it failed."""

    var sql: String
    var params: List[PgValue]
    var rows: Optional[PgRows]
    var fail: Optional[String]

    def __init__(out self, var sql: String, var params: List[PgValue]):
        self.sql = sql^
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


# =============================================================================
# The writes.
# =============================================================================


struct _Issue(Movable, TxWork):
    var issue: Issue
    var serial: UInt64
    var issued_unix: UInt64

    def __init__(out self, issue: Issue):
        self.issue = issue.copy()
        self.serial = 0
        self.issued_unix = 0

    def run(mut self, mut tx: Tx) raises Halt:
        var now = begin(tx)
        var rows = tx.query_one("SELECT nextval('ssh_cert_serial')", List[PgValue]())
        var serial = unsigned(_int8(rows, 0, 0))
        var expires = now + self.issue.ttl_secs
        if expires < now:
            expires = UInt64.max
        var params = List[PgValue]()
        params.append(PgValue.int8(signed(serial)))
        params.append(PgValue.text(self.issue.operator.copy()))
        params.append(PgValue.text(self.issue.host_id.copy()))
        params.append(PgValue.text(self.issue.fingerprint.copy()))
        params.append(PgValue.int8(signed(now)))
        params.append(PgValue.int8(signed(expires)))
        params.append(PgValue.text(self.issue.reason.copy()))
        _ = tx.execute(
            "INSERT INTO ssh_cert (serial, operator, host_id, key_fingerprint, issued_unix, expires_unix, reason) VALUES ($1, $2, $3, $4, $5, $6, $7)",
            params^,
        )
        append(tx, signed_line(now, serial, self.issue, expires))
        self.serial = serial
        self.issued_unix = now


struct _Revoke(Movable, TxWork):
    var by: String
    var target: Revocation
    var revoked: UInt64
    var unknown: Bool
    """No certificate was made for the target: nothing but the lock and the clock was read."""

    def __init__(out self, by: String, var target: Revocation):
        self.by = by.copy()
        self.target = target^
        self.revoked = 0
        self.unknown = False

    def run(mut self, mut tx: Tx) raises Halt:
        var now = begin(tx)
        var key = List[PgValue]()
        var name = self.target.operator.copy()
        if self.target.by_serial:
            key.append(PgValue.int8(signed(self.target.serial)))
        else:
            key.append(PgValue.text(name^))
        var count_sql = "SELECT count(*) FROM ssh_cert WHERE serial = $1"
        if not self.target.by_serial:
            count_sql = "SELECT count(*) FROM ssh_cert WHERE operator = $1"
        var made = _int8(tx.query_one(count_sql, key.copy()), 0, 0)
        if made == 0:
            self.unknown = True
            return
        var params = List[PgValue]()
        params.append(key[0].copy())
        params.append(PgValue.text(self.by.copy()))
        params.append(PgValue.int8(signed(now)))
        var revoke_sql = (
            "INSERT INTO ssh_revocation (serial, by_name, at_unix) SELECT serial, $2, $3 FROM ssh_cert WHERE serial = $1 AND expires_unix + 1 > $3 ON CONFLICT DO NOTHING"
        )
        if not self.target.by_serial:
            revoke_sql = (
                "INSERT INTO ssh_revocation (serial, by_name, at_unix) SELECT serial, $2, $3 FROM ssh_cert WHERE operator = $1 AND expires_unix + 1 > $3 ON CONFLICT DO NOTHING"
            )
        var revoked = tx.execute(revoke_sql, params)
        append(tx, revoke_line(now, self.by, self.target, revoked))
        self.revoked = revoked


struct _Denied(Movable, TxWork):
    var by: String
    var host_id: String
    var why: String

    def __init__(out self, by: String, host_id: String, why: String):
        self.by = by.copy()
        self.host_id = host_id.copy()
        self.why = why.copy()

    def run(mut self, mut tx: Tx) raises Halt:
        var now = begin(tx)
        append(tx, denied_line(now, self.by, self.host_id, self.why))


struct PgLedger(Copyable, Ledger, Movable, Writable):
    """The ledger over the core of a Postgres store."""

    var core: ArcPointer[Core]

    def __init__(out self, var core: ArcPointer[Core]):
        self.core = core^

    @staticmethod
    def over[C: Clock & Copyable](store: Postgres[C]) -> PgLedger:
        """The ledger of `store`: it shares its sessions."""
        return PgLedger(store.core())

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PgLedger")

    def revoked_serials_at(self, host_id: String, at: Optional[UInt64]) raises LedgerError -> List[UInt64]:
        """The serials `revoked_serials` gives, as of the unix second `at`, or as of the database's clock when `at` is none. A
        certificate is listed through the second `expires_unix` itself, because its `valid_before` is `expires_unix + 1`.

        Raises `LedgerError.UNREAD` with the database's reason."""
        var params = List[PgValue]()
        params.append(PgValue.text(host_id.copy()))
        if at:
            params.append(PgValue.int8(signed(at.value())))
        else:
            params.append(Val.null().param(Ty.TEXT))
        var job = _Read(
            "SELECT c.serial FROM ssh_cert c JOIN ssh_revocation r ON r.serial = c.serial WHERE c.host_id = $1 AND c.expires_unix + 1 > COALESCE($2::bigint, floor(extract(epoch FROM now()))::bigint) ORDER BY c.serial",
            params^,
        )
        var unread = read_on(self.core, job)
        if unread:
            raise LedgerError.unread(unread.value())
        if job.fail:
            raise LedgerError.unread(job.fail.value())
        var rows = job.rows.take()
        var out = List[UInt64]()
        for i in range(rows.__len__()):
            try:
                out.append(unsigned(int8_at(rows, i, 0)))
            except fail:
                raise LedgerError.unread(String(fail))
        return out^

    def issue(self, issue: Issue) raises LedgerError -> Issued:
        var job = WriteJob(_Issue(issue))
        run_write(self.core, job)
        return Issued(job.body.serial, job.body.issued_unix)

    def revoke(self, by: String, target: Revocation) raises LedgerError -> UInt64:
        var job = WriteJob(_Revoke(by, target.copy()))
        run_write(self.core, job)
        if job.body.unknown:
            raise LedgerError.unknown_cert()
        return job.body.revoked

    def denied(self, by: String, host_id: String, why: String) raises LedgerError:
        var job = WriteJob(_Denied(by, host_id, why))
        run_write(self.core, job)

    def revoked_serials(self, host_id: String) raises LedgerError -> List[UInt64]:
        return self.revoked_serials_at(host_id, Optional[UInt64]())
