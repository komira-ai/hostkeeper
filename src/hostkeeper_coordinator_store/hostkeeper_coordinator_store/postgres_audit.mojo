# =============================================================================
# postgres_audit.mojo -- the audit lines of the Postgres store: the statement that writes one, and the reads of the log.
# =============================================================================
#
# The port of `audit_insert` and of `Backend::audit_page`, `audit_each` and `audit_pruned_before` of
# crates/hostkeeper-coordinator/src/store/postgres/mod.rs. The reads run on the store's reading session (`read_on`), so a long
# list never holds a commit; they see committed rows. A line is read by `logged_of` of `parts.mojo`.
#
# Differences from the Rust code: `audit_each` hands each line to a `LoggedVisitor` (a struct that keeps what it collects),
# and the page and the batch are jobs on the reading session (`ReadJob`) that keep their rows in their fields.
# =============================================================================

from std.memory import ArcPointer

from db_postgres.wire.pg_types import PgValue

from hostkeeper_coordinator_store.at import int_of
from hostkeeper_coordinator_store.audit import Actor, AuditLine, Logged, Query
from hostkeeper_coordinator_store.backend import LoggedVisitor
from hostkeeper_coordinator_store.errors import StoreError
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.parts import logged_of, unwritten
from hostkeeper_coordinator_store.pg_error import Fail, ends_session
from hostkeeper_coordinator_store.rows import Stmt, Ty, Val, null_at
from hostkeeper_coordinator_store.session import Session, int8_at
from hostkeeper_coordinator_store.store_core import Core, ReadJob, read_on

comptime BATCH: Int = 1024
"""How many lines `audit_each` reads at a time."""


def audit_insert(line: AuditLine) raises StoreError -> Stmt:
    """The statement that writes the audit line `line`.

    Raises `StoreError`'s `IO`: a number of the line is above what the database keeps."""
    var params = List[PgValue]()
    params.append(PgValue.int8(int_of(line.seq)))
    params.append(PgValue.int8(int_of(line.at_unix)))
    params.append(PgValue.text(line.by.copy()))
    params.append(PgValue.text(line.action.copy()))
    params.append(Val.text_or_null(line.detail.service).param(Ty.TEXT))
    params.append(Val.text_or_null(line.detail.node_id).param(Ty.TEXT))
    params.append(Val.text_or_null(line.detail.reason).param(Ty.TEXT))
    params.append(Val.text_or_null(line.detail.host_group).param(Ty.TEXT))
    params.append(Val.text_or_null(line.detail.api_token).param(Ty.TEXT))
    return Stmt(
        String(
            "INSERT INTO audit (seq, at_unix, by_name, action, service, node_id, reason, host_group, api_token) "
            "VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)"
        ),
        params^,
    )


struct _LinesJob(ReadJob):
    """A select of audit lines on the reading session, with what it read or why it failed."""

    var sql: String
    var params: List[PgValue]
    var page: List[Logged]
    var fail: Optional[Fail]

    def __init__(out self, var sql: String, var params: List[PgValue]):
        self.sql = sql^
        self.params = params^
        self.page = List[Logged]()
        self.fail = Optional[Fail]()

    def run(mut self, mut session: Session) -> Bool:
        try:
            var rows = session.query(self.sql, self.params)
            for i in range(rows.__len__()):
                self.page.append(logged_of(rows, i))
        except fail:
            var ends = ends_session(fail.text, fail.closed)
            self.fail = Optional[Fail](fail^)
            return not ends
        return True


def _lines(core: ArcPointer[Core], var sql: String, var params: List[PgValue]) raises BackendError -> List[Logged]:
    """The lines `sql` selects on the reading session."""
    var job = _LinesJob(sql^, params^)
    var unread = read_on(core, job)
    if unread:
        raise unwritten(unread.value())
    if job.fail:
        raise unwritten(String(job.fail.value()))
    return job.page.copy()


def _int(n: UInt64) raises BackendError -> Int64:
    try:
        return int_of(n)
    except e:
        raise BackendError.of_desired(e)


def _actor(actor: Optional[Actor]) -> Optional[String]:
    if not actor:
        return Optional[String]()
    if actor.value() == Actor.OPERATOR:
        return Optional[String]("operator")
    if actor.value() == Actor.CI:
        return Optional[String]("ci")
    return Optional[String]("coordinator")


def audit_page(core: ArcPointer[Core], query: Query) raises BackendError -> List[Logged]:
    """`Backend.audit_page`: the lines numbered above `query.since_seq` that its filter keeps, at most `query.limit` (at
    least one), the oldest or with `newest` the newest, oldest first either way.

    Raises `BackendError`: the database could not be read."""
    ref filter = query.filter
    var limit = Int64(query.limit)
    if query.limit < 1:
        limit = 1
    var params = List[PgValue]()
    params.append(PgValue.int8(_int(query.since_seq)))
    params.append(Val.text_or_null(_actor(filter.actor)).param(Ty.TEXT))
    params.append(Val.text_or_null(filter.by_name).param(Ty.TEXT))
    params.append(PgValue.text_array(filter.actions.copy()))
    params.append(Val.text_or_null(filter.service).param(Ty.TEXT))
    params.append(Val.text_or_null(filter.node_id).param(Ty.TEXT))
    params.append(Val.text_or_null(filter.host_group).param(Ty.TEXT))
    params.append(PgValue.int8(limit))
    var order = String("ASC")
    if query.newest:
        order = String("DESC")
    var sql = (
        String(
            "SELECT seq, at_unix, by_name, action, service, node_id, reason, host_group, api_token "
            "FROM audit WHERE seq > $1 "
            "AND ($2::text IS NULL OR CASE $2::text WHEN 'operator' "
            "THEN by_name NOT IN ('coordinator', 'ci') ELSE by_name = $2::text END) "
            "AND ($3::text IS NULL OR by_name = $3::text) "
            "AND (cardinality($4::text[]) = 0 OR action = ANY($4::text[])) "
            "AND ($5::text IS NULL OR service = $5::text) "
            "AND ($6::text IS NULL OR node_id = $6::text) "
            "AND ($7::text IS NULL OR host_group = $7::text) "
            "ORDER BY seq "
        )
        + order
        + " LIMIT $8"
    )
    var page = _lines(core, sql^, params^)
    if query.newest:
        var flipped = List[Logged]()
        for i in range(len(page)):
            flipped.append(page[len(page) - 1 - i].copy())
        return flipped^
    return page^


def audit_each[V: LoggedVisitor](core: ArcPointer[Core], mut visit: V) raises BackendError:
    """`Backend.audit_each`: every line, oldest first, read `BATCH` at a time.

    Raises `BackendError`: the database could not be read."""
    var after = Int64(0)
    while True:
        var params = List[PgValue]()
        params.append(PgValue.int8(after))
        var page = _lines(
            core,
            String(
                "SELECT seq, at_unix, by_name, action, service, node_id, reason, host_group, api_token FROM audit "
                "WHERE seq > $1 ORDER BY seq LIMIT 1024"
            ),
            params^,
        )
        if len(page) == 0:
            return
        after = _int(page[len(page) - 1].entry.seq)
        for line in page:
            visit.visit(line.copy())


struct _PrunedJob(ReadJob):
    """The mark of the audit's pruning on the reading session."""

    var before: Optional[Int64]
    var fail: Optional[Fail]

    def __init__(out self):
        self.before = Optional[Int64]()
        self.fail = Optional[Fail]()

    def run(mut self, mut session: Session) -> Bool:
        try:
            var rows = session.query_opt(
                "SELECT audit_pruned_before FROM imports ORDER BY id DESC LIMIT 1", List[PgValue]()
            )
            if rows.__len__() == 1 and not null_at(rows, 0, 0):
                self.before = Optional[Int64](int8_at(rows, 0, 0))
        except fail:
            var ends = ends_session(fail.text, fail.closed)
            self.fail = Optional[Fail](fail^)
            return not ends
        return True


def audit_pruned_before(core: ArcPointer[Core]) raises BackendError -> Optional[UInt64]:
    """`Backend.audit_pruned_before`: the number the audit was pruned before by the last import, if there was one.

    Raises `BackendError`: the database could not be read."""
    var job = _PrunedJob()
    var unread = read_on(core, job)
    if unread:
        raise unwritten(unread.value())
    if job.fail:
        raise unwritten(String(job.fail.value()))
    if job.before and job.before.value() >= 0:
        return Optional[UInt64](UInt64(job.before.value()))
    return Optional[UInt64]()
