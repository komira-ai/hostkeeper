# =============================================================================
# session.mojo -- one session of the database, checked when it connects.
# =============================================================================
#
# The port of `Session`, `Session::connect`, `Session::require_durable`, `batch`, `execute`, `query`, `query_one`
# and `query_opt` of crates/hostkeeper-coordinator/src/store/postgres/session.rs (the error words of the client are
# `pg_error.mojo`, the thread each session lives on is `pool.mojo`).
#
# A session is checked when it connects: the server must make a commit durable before it acknowledges it (`fsync`,
# `synchronous_commit` and `full_page_writes` not `off`), and every table name resolves through `search_path` to the
# store's schema (`SCHEMA`, held by `migrate.mojo`).
#
# Differences from the Rust code:
# - komira's `PgConnection` owns no runtime: a `Session` owns a `BlockingRuntime[NoopSink]` and passes its reactor to
#   every call, as jobscheduler's `Conn` does. No tokio runtime exists here, so a session is not tied to a thread.
# - A failed call raises `Fail` (`pg_error.mojo`): the text of komira's error and whether the connection is now closed,
#   which the Rust code asks the typed error.
# - Parameters are komira's `PgValue`, and komira encodes each by the type the value carries: the caller makes a value
#   of the type the statement's parameter has (an `int8` for a `bigint`, a `text` for `$1::text::uuid`). Results of
#   `query`, `query_one` and `query_opt` are komira's `PgRows`, read with `text_at`, `int8_at`, `int4_at`, `bool_at`.
# - `query_opt` answers the rows themselves (none or one); the caller reads `rows.__len__()`.
# - The three connect timeouts komira has no field for (`SessionWaits`) are not applied, except
#   `idle_in_transaction_session_timeout`, which is `SET` with the other session settings after the checks.
# - The Rust `postgres::Config` is a `Dial`: the `PgConfig` of the connection string and its `SessionWaits`.
# - A session implements the runner's `MigrationSession` through `MigrateSession`, which owns it for the run: the runner's
#   methods raise `SessionError`, and the session's raise `Fail`, and a method cannot be both.
# =============================================================================

from std.memory import ArcPointer

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from db_postgres.wire import PgConfig, PreparedStatement
from db_postgres.wire.connection import PgConnection
from db_postgres.wire.pg_types import PgRows, PgValue
from sync import SpinMutex

from hostkeeper_coordinator_store.dsn import Dsn, DsnError, SessionWaits, Timeouts
from hostkeeper_coordinator_store.migrate import MigrationSession, SCHEMA, SessionError, SqlParam
from hostkeeper_coordinator_store.pg_error import Fail, server_error

# The runtime a session drives komira's client with.
comptime _Rt = BlockingRuntime[NoopSink]


struct _Tally(Movable):
    """The count and the lock that guards it."""

    var mutex: SpinMutex
    var count: UInt64

    def __init__(out self):
        self.mutex = SpinMutex()
        self.count = 0


struct StatementCount(Copyable, Movable):
    """The count of statements the sessions of one store have run, shared by all of them: a test counts a call that
    wrote nothing by it. A copy is another handle to the same count."""

    var _tally: ArcPointer[_Tally]

    def __init__(out self):
        self._tally = ArcPointer[_Tally](_Tally())

    def add(self):
        """Counts one statement."""
        self._tally[].mutex.lock()
        self._tally[].count += 1
        self._tally[].mutex.unlock()

    def value(self) -> UInt64:
        """How many statements the sessions sharing this count have run."""
        self._tally[].mutex.lock()
        var count = self._tally[].count
        self._tally[].mutex.unlock()
        return count


def _unexpected_rows() -> Fail:
    """The error of a `query_one` or `query_opt` that got the wrong number of rows, as the client words it."""
    return Fail.pg("query returned an unexpected number of rows", False)


def _cell_error(what: String, row: Int, col: Int) -> Fail:
    """The store's refusal of an answer that is not what the statement asks for: the cell cannot be read as `what`."""
    return Fail.refused(
        String("the database answered a cell that is not ") + what + " (row " + String(row) + ", column " + String(col) + ")"
    )


def text_at(rows: PgRows, row: Int, col: Int) raises Fail -> String:
    """The text of the cell of `rows`, a text column."""
    try:
        return rows.row(row).get_text(col)
    except:
        raise _cell_error("text", row, col)


def int8_at(rows: PgRows, row: Int, col: Int) raises Fail -> Int64:
    """The cell of `rows`, a `bigint` column."""
    try:
        return rows.row(row).get_int8(col)
    except:
        raise _cell_error("a bigint", row, col)


def int4_at(rows: PgRows, row: Int, col: Int) raises Fail -> Int32:
    """The cell of `rows`, an `integer` column."""
    try:
        return rows.row(row).get_int4(col)
    except:
        raise _cell_error("an integer", row, col)


def bool_at(rows: PgRows, row: Int, col: Int) raises Fail -> Bool:
    """The cell of `rows`, a `boolean` column."""
    try:
        return rows.row(row).get_bool(col)
    except:
        raise _cell_error("a boolean", row, col)


struct Session(Movable):
    """A session: a client connected and checked, and the count of statements the store has run, shared by every
    session of one store. Every call that fails raises a `Fail`, which says whether the connection is now closed."""

    var _rt: _Rt
    var _pg: PgConnection
    var _statements: StatementCount

    def __init__(out self, config: PgConfig, statements: StatementCount) raises Fail:
        try:
            self._rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
        except e:
            raise Fail.pg(String(e), False)  # cov: unreachable BlockingRuntime's new with a no-op sink does not fail on this host
        self._statements = statements.copy()
        ref reactor = self._rt.reactor()
        try:
            self._pg = PgConnection.connect[_Rt](reactor, config.copy())
        except e:
            # No session was made: `closed` is False, as a refusal of the server (a role that does not exist) is told
            # by its SQLSTATE and only a failure that is not the server's reads as a lost connection.
            raise Fail.pg(String(e), False)

    @staticmethod
    def connect(
        config: PgConfig, waits: SessionWaits, statements: StatementCount, read_only: Bool
    ) raises Fail -> Session:
        """Connects by `config`, refuses a server that does not make commits durable, and sets the search path to the
        store's schema; with `read_only`, every transaction is read-only.

        Raises `Fail`: the connect failed, or the server's settings are refused."""
        var session = Session(config, statements)
        session._require_durable()
        var mode = String("off")
        if read_only:
            mode = String("on")
        session.batch(
            String("SET search_path TO ")
            + String(SCHEMA)
            + "; SET default_transaction_isolation = 'read committed'; SET default_transaction_read_only = "
            + mode
            + "; SET idle_in_transaction_session_timeout = "
            + String(waits.idle_in_transaction_timeout_ms)
        )
        return session^

    def _require_durable(mut self) raises Fail:
        """Refuses a server where a commit may be acknowledged before it is on disk."""
        var settings = List[String]()
        settings.append("fsync")
        settings.append("synchronous_commit")
        settings.append("full_page_writes")
        for setting in settings:
            var rows = self.query_one(String("SHOW ") + setting, List[PgValue]())
            if text_at(rows, 0, 0) == "off":
                raise Fail.refused(
                    String("the database has ") + setting + " off; the coordinator acknowledges what is committed, so a commit"
                    " must be on disk when it returns"
                )

    def _prepare(mut self, sql: String) raises Fail -> PreparedStatement:
        ref reactor = self._rt.reactor()
        try:
            return self._pg.prepare[_Rt](reactor, sql)
        except e:
            raise Fail.pg(String(e), self._pg.closed())

    def _release(mut self, statement: PreparedStatement):
        """Frees a prepared statement on the server. A connection that cannot say so is broken, and the next call says
        it, so this one does not."""
        ref reactor = self._rt.reactor()
        try:
            self._pg.close_prepared[_Rt](reactor, statement)
        except:
            pass  # cov: unreachable a connection that answered the statement and fails the close that follows cannot be made on purpose

    def batch(mut self, sql: String) raises Fail:
        """Runs statements that take no parameters, as one simple query."""
        self._statements.add()
        ref reactor = self._rt.reactor()
        try:
            _ = self._pg.execute[_Rt](reactor, sql)
        except e:
            raise Fail.pg(String(e), self._pg.closed())

    def execute(mut self, sql: String, params: List[PgValue]) raises Fail -> UInt64:
        """Runs a statement; the number of rows it changed."""
        self._statements.add()
        var statement = self._prepare(sql)
        ref reactor = self._rt.reactor()
        try:
            var changed = self._pg.execute_prepared[_Rt](reactor, statement, params)
            self._release(statement)
            return changed
        except e:
            var closed = self._pg.closed()
            self._release(statement)
            raise Fail.pg(String(e), closed)

    def query(mut self, sql: String, params: List[PgValue]) raises Fail -> PgRows:
        """Runs a statement; its rows."""
        self._statements.add()
        var statement = self._prepare(sql)
        ref reactor = self._rt.reactor()
        try:
            var rows = self._pg.query_prepared[_Rt](reactor, statement, params)
            self._release(statement)
            return rows^
        except e:
            var closed = self._pg.closed()
            self._release(statement)
            raise Fail.pg(String(e), closed)

    def query_one(mut self, sql: String, params: List[PgValue]) raises Fail -> PgRows:
        """Runs a statement that returns exactly one row. Raises `Fail` when it returns none or more than one."""
        var rows = self.query(sql, params)
        if rows.__len__() != 1:
            raise _unexpected_rows()
        return rows^

    def query_opt(mut self, sql: String, params: List[PgValue]) raises Fail -> PgRows:
        """Runs a statement that returns at most one row; the rows, none or one. Raises `Fail` when it returns more
        than one."""
        var rows = self.query(sql, params)
        if rows.__len__() > 1:
            raise _unexpected_rows()
        return rows^

    def query_text(mut self, sql: String) raises Fail -> List[List[String]]:
        """Runs `sql` as one simple query and answers its rows, each column as the server's text of it (a NULL as the
        empty string)."""
        self._statements.add()
        ref reactor = self._rt.reactor()
        var out = List[List[String]]()
        try:
            var rows = self._pg.query[_Rt](reactor, sql)
            for r in range(rows.__len__()):
                var cells = List[String]()
                for c in range(rows.row(r).col_count()):
                    if rows.row(r).is_null(c):
                        cells.append(String())
                    else:
                        cells.append(rows.row(r).get_text(c))
                out.append(cells^)
        except e:
            raise Fail.pg(String(e), self._pg.closed())
        return out^

    def backend_pid(mut self) raises Fail -> Int:
        """The server's process id of this session: what a test ends it by."""
        var rows = self.query_one("SELECT pg_backend_pid()", List[PgValue]())
        return Int(int4_at(rows, 0, 0))

    def closed(self) -> Bool:
        """Whether the connection is closed (the server ended it, the network failed under a call, or it was closed)."""
        return self._pg.closed()

    def close(mut self):
        """Ends the session."""
        self._pg.close()

    def __deinit__(deinit self):
        self._pg.close()


struct Dial(Copyable, Movable):
    """What a session is made from again and again: the client's configuration of one host of the connection string
    and the waits it sets over the string's own (`Dsn.config_at` and `Dsn.waits`)."""

    var config: PgConfig
    var waits: SessionWaits

    def __init__(out self, var config: PgConfig, var waits: SessionWaits):
        self.config = config^
        self.waits = waits^

    @staticmethod
    def of(dsn: Dsn, timeouts: Timeouts) raises DsnError -> Dial:
        """The dial of the first host of `dsn` with the bounded waits of `timeouts`."""
        return Dial(dsn.config(timeouts), dsn.waits(timeouts))

    def connect(self, statements: StatementCount, read_only: Bool) raises Fail -> Session:
        """`Session.connect` with this dial."""
        return Session.connect(self.config, self.waits, statements, read_only)


def _values(params: List[SqlParam]) -> List[PgValue]:
    """The parameters of the runner as komira's values, each of the type it names."""
    var out = List[PgValue]()
    for p in params:
        if p.kind == SqlParam.INT4:
            out.append(PgValue.int4(Int32(p.number)))
        elif p.kind == SqlParam.INT8:
            out.append(PgValue.int8(Int64(p.number)))
        else:
            out.append(PgValue.text(p.text.copy()))
    return out^


def _session_error(fail: Fail) -> SessionError:
    """What the runner is told of a failed statement: the text of `describe`, and the SQLSTATE when the server gave one
    (`55P03` is what makes the runner try again)."""
    var parsed = server_error(fail.text)
    if parsed:
        return SessionError(String(fail), parsed.value().code)
    return SessionError(String(fail), "")


struct MigrateSession(MigrationSession, Movable):
    """A session as the migration runner takes it (`MigrationSession`): the runner's three statements, each raising
    `SessionError`, whose `sqlstate` is the server's code (`55P03` for a lock that was not available). It owns the
    session for the run, and `into_session` gives it back."""

    var session: Session

    def __init__(out self, var session: Session):
        self.session = session^

    def into_session(deinit self) -> Session:
        """The session, after the run."""
        return self.session^

    def batch(mut self, sql: String) raises SessionError:
        try:
            self.session.batch(sql)
        except fail:
            raise _session_error(fail)

    def execute(mut self, sql: String, params: List[SqlParam]) raises SessionError:
        try:
            _ = self.session.execute(sql, _values(params))
        except fail:
            raise _session_error(fail)

    def query_text(mut self, sql: String) raises SessionError -> List[List[String]]:
        try:
            return self.session.query_text(sql)
        except fail:
            raise _session_error(fail)
