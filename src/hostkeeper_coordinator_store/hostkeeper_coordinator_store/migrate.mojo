# =============================================================================
# migrate.mojo -- the migrations: the shipped set, its checks and the runner.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/migrate.rs (the lint is in `migrate_lint.mojo`):
# numbered SQL files embedded in the program (`_migrations_a/b/c.mojo`), each run once, at start, after the
# coordinator holds its lock and before it loads anything, in its own transaction with its `schema_version` row, so a
# migration that fails is rolled back whole and the start is refused, naming it.
#
# The first line of each file says what an older release may do on a database that holds it:
# `-- older-releases: refuse` or `-- older-releases: may-run`. A database that holds a migration this program does not
# know is refused when any such migration says `refuse`, and taken when every one says `may-run`.
#
# Each migration's transaction runs with its own `lock_timeout` (`Retry`): a statement that cannot have its lock in
# that time, behind a running coordinator's transaction, rolls the whole migration back, and the runner tries again
# after a pause, a bounded number of times, then refuses the start (`ApplyError.BUSY`).
#
# The runner works through a `MigrationSession` (the Postgres session of the store implements it): one connection
# whose `search_path` is the schema `hostkeeper`, in read committed isolation, that holds the coordinator's lock.
# =============================================================================

from std.time import sleep

from log import ArgI64, ArgStr, Field, warn

from hostkeeper_coordinator_store._migrations_a import (
    MIGRATION_0001,
    MIGRATION_0002,
    MIGRATION_0003,
    MIGRATION_0004,
    MIGRATION_0005,
    MIGRATION_0006,
    MIGRATION_0007,
    MIGRATION_0008,
    MIGRATION_0009,
    MIGRATION_0010,
    MIGRATION_0011,
    MIGRATION_0012,
)
from hostkeeper_coordinator_store._migrations_b import (
    MIGRATION_0013,
    MIGRATION_0014,
    MIGRATION_0015,
    MIGRATION_0016,
    MIGRATION_0017,
    MIGRATION_0018,
    MIGRATION_0019,
    MIGRATION_0020,
    MIGRATION_0021,
    MIGRATION_0022,
    MIGRATION_0023,
    MIGRATION_0024,
)
from hostkeeper_coordinator_store._migrations_c import (
    MIGRATION_0025,
    MIGRATION_0026,
    MIGRATION_0027,
    MIGRATION_0028,
    MIGRATION_0029,
    MIGRATION_0030,
    MIGRATION_0031,
    MIGRATION_0032,
    MIGRATION_0033,
    MIGRATION_0034,
    MIGRATION_0035,
)
from hostkeeper_coordinator_store.migrate_lint import hot, lint

comptime SCHEMA = "hostkeeper"
"""The schema every table lives in: the session's `search_path`; no migration names it."""

comptime MIGRATE_KEY: Int = 0x686B6D696772
"""The key of the advisory lock that serializes the runners of several coordinators that start at once: not the
coordinator's own lock, which every coordinator holds together. It is taken for the length of `apply` only."""

comptime LOCK_NOT_AVAILABLE = "55P03"
"""The SQLSTATE of a statement that could not have its lock within the `lock_timeout`."""


struct OlderReleases(Copyable, Equatable, Movable, Writable):
    """What an older release may do on a database that holds a migration."""

    var kind: Int

    comptime REFUSE: Int = 0
    """Refuse to start: the migration adds what an older release would act wrongly without."""
    comptime MAY_RUN: Int = 1
    """Run: the migration only adds what an older release can ignore."""

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def as_str(self) -> String:
        """The spelling of the header line and of `schema_version.older_releases`."""
        if self.kind == Self.REFUSE:
            return String("refuse")
        return String("may-run")

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Migration(Copyable, Movable):
    """One migration."""

    var version: Int
    """Its number, from 1, one more than the one before."""
    var name: String
    """Its name: the file's name after the number."""
    var older: OlderReleases
    """What an older release may do."""
    var sql: String
    """The statements."""

    def __init__(out self, version: Int, name: String, older: OlderReleases, sql: String):
        self.version = version
        self.name = name.copy()
        self.older = older.copy()
        self.sql = sql.copy()


struct Shipped(Copyable, Movable):
    """A migration as it is embedded: its number, its name and its text, not yet checked."""

    var version: Int
    var name: String
    var sql: String

    def __init__(out self, version: Int, name: String, sql: String):
        self.version = version
        self.name = name.copy()
        self.sql = sql.copy()


struct MigrationError(Copyable, Equatable, Movable, Writable):
    """Why a migration, or the set of them, is refused before it runs."""

    var kind: Int
    var version: Int
    var name: String
    var what: String
    """What the lint refuses (`REFUSED`, `HOT`)."""
    var table: String
    """The hot table (`HOT`)."""
    var before: Int
    """The number before the one found (`NUMBERING`)."""
    var found: Int
    """The number found (`NUMBERING`)."""

    comptime NO_RULE: Int = 0
    """The first line names no rule for older releases."""
    comptime REFUSED: Int = 1
    """A statement takes something away or ends the transaction."""
    comptime NUMBERING: Int = 2
    """The numbers do not run 1, 2, 3 and on."""
    comptime HOT: Int = 3
    """A statement rewrites, or builds an index on, a table every heartbeat uses that the migration did not create."""

    def __init__(
        out self,
        kind: Int,
        version: Int = 0,
        name: String = "",
        what: String = "",
        table: String = "",
        before: Int = 0,
        found: Int = 0,
    ):
        self.kind = kind
        self.version = version
        self.name = name.copy()
        self.what = what.copy()
        self.table = table.copy()
        self.before = before
        self.found = found

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.version == other.version
            and self.name == other.name
            and self.what == other.what
            and self.table == other.table
            and self.before == other.before
            and self.found == other.found
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        var head = String("migration ") + String(self.version) + " (" + self.name + "): "
        if self.kind == Self.NO_RULE:
            writer.write(
                head,
                "its first line is not `-- older-releases: refuse` or `-- older-releases: may-run`",
            )
        elif self.kind == Self.REFUSED:
            writer.write(head, self.what, " is refused; a migration only adds")
        elif self.kind == Self.NUMBERING:
            writer.write(
                "migration ",
                self.found,
                " follows ",
                self.before,
                ": the numbers run 1, 2, 3 and on",
            )
        else:
            writer.write(
                head,
                self.what,
                " the table ",
                self.table,
                (
                    " is refused; a migration on a table a running coordinator uses only adds a column with no"
                    " default or a constant one"
                ),
            )


def _first_line(sql: String) -> String:
    """The first line of `sql`, trimmed: up to the first newline."""
    var bytes = sql.as_bytes()
    var end = 0
    while end < len(bytes) and bytes[end] != UInt8(10):
        end += 1
    return String(String(sql[byte=0:end]).strip())


def migration(version: Int, name: String, sql: String) raises MigrationError -> Migration:
    """The migration `version`, `name` and `sql`, its rule read and its statements linted."""
    var line = _first_line(sql)
    var older: OlderReleases
    if line == "-- older-releases: refuse":
        older = OlderReleases(OlderReleases.REFUSE)
    elif line == "-- older-releases: may-run":
        older = OlderReleases(OlderReleases.MAY_RUN)
    else:
        raise MigrationError(MigrationError.NO_RULE, version=version, name=name)
    var refused = lint(sql)
    if refused:
        raise MigrationError(MigrationError.REFUSED, version=version, name=name, what=refused.value())
    var refused_hot = hot(sql)
    if refused_hot:
        raise MigrationError(
            MigrationError.HOT,
            version=version,
            name=name,
            what=refused_hot.value().what,
            table=refused_hot.value().table,
        )
    return Migration(version, name, older, sql)


def checked(set: List[Shipped]) raises MigrationError -> List[Migration]:
    """Every migration of `set`, checked, in order: refused when one is, or the numbers are not 1, 2, 3 and on."""
    var out = List[Migration]()
    for entry in set:
        var before = 0
        if len(out) > 0:
            before = out[len(out) - 1].version
        if entry.version != before + 1:
            raise MigrationError(MigrationError.NUMBERING, before=before, found=entry.version)
        out.append(migration(entry.version, entry.name, entry.sql))
    return out^


def shipped() -> List[Shipped]:
    """The migrations this build ships, 1 to 35, in order, each file's bytes."""
    var out = List[Shipped]()
    out.append(Shipped(1, "state", String(MIGRATION_0001)))
    out.append(Shipped(2, "first_serving", String(MIGRATION_0002)))
    out.append(Shipped(3, "generations", String(MIGRATION_0003)))
    out.append(Shipped(4, "releases", String(MIGRATION_0004)))
    out.append(Shipped(5, "mdm_devices", String(MIGRATION_0005)))
    out.append(Shipped(6, "host_running", String(MIGRATION_0006)))
    out.append(Shipped(7, "repositories", String(MIGRATION_0007)))
    out.append(Shipped(8, "host_groups", String(MIGRATION_0008)))
    out.append(Shipped(9, "service_repository", String(MIGRATION_0009)))
    out.append(Shipped(10, "accounts", String(MIGRATION_0010)))
    out.append(Shipped(11, "mdm", String(MIGRATION_0011)))
    out.append(Shipped(12, "mdm_setup", String(MIGRATION_0012)))
    out.append(Shipped(13, "host_group_all", String(MIGRATION_0013)))
    out.append(Shipped(14, "trusted_publishers", String(MIGRATION_0014)))
    out.append(Shipped(15, "lab_layout", String(MIGRATION_0015)))
    out.append(Shipped(16, "lab_devices", String(MIGRATION_0016)))
    out.append(Shipped(17, "lab_sleds", String(MIGRATION_0017)))
    out.append(Shipped(18, "remove_host_group_all", String(MIGRATION_0018)))
    out.append(Shipped(19, "tx_ledger", String(MIGRATION_0019)))
    out.append(Shipped(20, "ssh_certs", String(MIGRATION_0020)))
    out.append(Shipped(21, "ssh_tunnels", String(MIGRATION_0021)))
    out.append(Shipped(22, "instances", String(MIGRATION_0022)))
    out.append(Shipped(23, "state_versions", String(MIGRATION_0023)))
    out.append(Shipped(24, "fleet", String(MIGRATION_0024)))
    out.append(Shipped(25, "sessions_and_jobs", String(MIGRATION_0025)))
    out.append(Shipped(26, "decisions", String(MIGRATION_0026)))
    out.append(Shipped(27, "audit_api_token", String(MIGRATION_0027)))
    out.append(Shipped(28, "xcode_releases", String(MIGRATION_0028)))
    out.append(Shipped(29, "maintenance_runs", String(MIGRATION_0029)))
    out.append(Shipped(30, "maintenance_turns", String(MIGRATION_0030)))
    out.append(Shipped(31, "maintenance_operator", String(MIGRATION_0031)))
    out.append(Shipped(32, "maintenance_xcode_check", String(MIGRATION_0032)))
    out.append(Shipped(33, "hardware_events", String(MIGRATION_0033)))
    out.append(Shipped(34, "host_baselines", String(MIGRATION_0034)))
    out.append(Shipped(35, "service_unhealthy", String(MIGRATION_0035)))
    return out^


# -----------------------------------------------------------------------------
# The session the runner works through.
# -----------------------------------------------------------------------------


struct SessionError(Copyable, Movable, Writable):
    """A statement the session could not run: the text that says why (the session's `describe`, which never holds the
    connection's secrets) and the SQLSTATE the server gave, or empty when it gave none (a lost connection)."""

    var why: String
    var sqlstate: String

    def __init__(out self, why: String, sqlstate: String = ""):
        self.why = why.copy()
        self.sqlstate = sqlstate.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


struct SqlParam(Copyable, Movable):
    """A parameter of a statement: an `int4`, an `int8` or `text`, sent to the server by its type."""

    var kind: Int
    var number: Int
    var text: String

    comptime INT4: Int = 0
    comptime INT8: Int = 1
    comptime TEXT: Int = 2

    def __init__(out self, kind: Int, number: Int = 0, text: String = ""):
        self.kind = kind
        self.number = number
        self.text = text.copy()

    @staticmethod
    def int4(value: Int) -> Self:
        return Self(Self.INT4, number=value)

    @staticmethod
    def int8(value: Int) -> Self:
        return Self(Self.INT8, number=value)

    @staticmethod
    def of_text(value: String) -> Self:
        return Self(Self.TEXT, text=value)


trait MigrationSession:
    """What the runner needs of the Postgres session: the one connection of the coordinator, whose `search_path` is
    `SCHEMA`, in read committed isolation, that holds the coordinator's lock. Each method raises `SessionError`."""

    def batch(mut self, sql: String) raises SessionError:
        """Runs `sql`, one or many statements, as one simple query."""
        ...

    def execute(mut self, sql: String, params: List[SqlParam]) raises SessionError:
        """Runs the one statement `sql` with `params` bound to `$1`, `$2` and on, and drops its result."""
        ...

    def query_text(mut self, sql: String) raises SessionError -> List[List[String]]:
        """Runs `sql` and answers its rows, each column as the server's text of it."""
        ...


trait Pause:
    """What the runner does between attempts."""

    def pause(mut self, millis: Int):
        ...


struct SleepPause(Pause):
    """Pauses the program for the time asked."""

    def __init__(out self):
        pass

    def pause(mut self, millis: Int):
        sleep(Float64(millis) / 1000.0)


struct RetryError(Copyable, Movable, Writable):
    """A retry that tries a migration no time."""

    var attempts: Int

    def __init__(out self, attempts: Int):
        self.attempts = attempts

    def write_to(self, mut writer: Some[Writer]):
        writer.write("a migration is tried at least once: attempts is ", self.attempts)


struct Retry(Copyable, Equatable, Movable):
    """How a migration waits for the locks of its statements, and how often it is tried again when it cannot have
    them (`--migrate-ddl-lock-timeout-ms`, `--migrate-retry-secs`, `--migrate-attempts`)."""

    var lock_timeout_ms: Int
    """The `lock_timeout` of each migration's transaction: a statement that waits longer for a lock rolls the whole
    migration back, so a running coordinator's statements queued behind it wait no longer than this."""
    var pause_ms: Int
    """The pause between an attempt that was rolled back so and the next one."""
    var attempts: Int
    """How many attempts are made in all before the start is refused: at least 1."""

    def __init__(out self, lock_timeout_ms: Int, pause_ms: Int, attempts: Int) raises RetryError:
        if attempts < 1:
            raise RetryError(attempts)
        self.lock_timeout_ms = lock_timeout_ms
        self.pause_ms = pause_ms
        self.attempts = attempts

    def __init__(out self, *, defaults: Bool):
        """The defaults: a lock waited for 3 seconds, six attempts 5 seconds apart."""
        self.lock_timeout_ms = 3000
        self.pause_ms = 5000
        self.attempts = 6

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lock_timeout_ms == other.lock_timeout_ms
            and self.pause_ms == other.pause_ms
            and self.attempts == other.attempts
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Applied(Copyable, Equatable, Movable, Writable):
    """A row of `schema_version`."""

    var version: Int
    var name: String
    var older: String

    def __init__(out self, version: Int, name: String, older: String):
        self.version = version
        self.name = name.copy()
        self.older = older.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.version == other.version and self.name == other.name and self.older == other.older

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ApplyError(Copyable, Movable, Writable):
    """Why the migrations could not be brought up to date."""

    var kind: Int
    var version: Int
    var name: String
    var why: String
    var attempts: Int
    var shipped: Optional[MigrationError]

    comptime SHIPPED: Int = 0
    """A migration this program ships is refused before it runs (`shipped`)."""
    comptime NEWER: Int = 1
    """The database holds a migration this program does not know, which an older release must not run on."""
    comptime FAILED: Int = 2
    """A migration failed, and was rolled back whole."""
    comptime DATABASE: Int = 3
    """The bookkeeping of the migrations could not be read or written (`why`)."""
    comptime BUSY: Int = 4
    """A migration could not have the locks it needs within its lock timeout at any of its attempts."""

    def __init__(
        out self,
        kind: Int,
        version: Int = 0,
        name: String = "",
        why: String = "",
        attempts: Int = 0,
        shipped: Optional[MigrationError] = None,
    ):
        self.kind = kind
        self.version = version
        self.name = name.copy()
        self.why = why.copy()
        self.attempts = attempts
        self.shipped = shipped.copy()

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SHIPPED:
            writer.write(self.shipped.value())
        elif self.kind == Self.NEWER:
            writer.write(
                "the database's schema is newer than this coordinator (migration ",
                self.version,
                ", ",
                self.name,
                ")",
            )
        elif self.kind == Self.FAILED:
            writer.write(
                "migration ",
                self.version,
                " (",
                self.name,
                ") failed and was rolled back: ",
                self.why,
            )
        elif self.kind == Self.DATABASE:
            writer.write("the schema's migrations could not be read: ", self.why)
        else:
            writer.write(
                "migration ",
                self.version,
                " (",
                self.name,
                ") could not have its locks within its lock timeout in ",
                self.attempts,
                " attempts, each rolled back: ",
                self.why,
            )


def _read_rows[S: MigrationSession](mut session: S) raises SessionError -> List[List[String]]:
    session.batch(
        "CREATE SCHEMA IF NOT EXISTS " + SCHEMA + "; "
        "CREATE TABLE IF NOT EXISTS schema_version (version integer PRIMARY KEY, "
        "name text NOT NULL, "
        "older_releases text NOT NULL CHECK (older_releases IN ('refuse', 'may-run')), "
        "applied_unix bigint NOT NULL DEFAULT extract(epoch FROM now()))"
    )
    return session.query_text("SELECT version, name, older_releases FROM schema_version ORDER BY version")


def _parse_version(text: String) -> Optional[Int]:
    try:
        return Optional[Int](atol(text))
    except:
        return Optional[Int]()


def _applied[S: MigrationSession](mut session: S) raises ApplyError -> List[Applied]:
    """The rows of `schema_version`, in order: none on a fresh database."""
    var rows = List[List[String]]()
    try:
        rows = _read_rows(session)
    except e:
        raise ApplyError(ApplyError.DATABASE, why=e.why)
    var out = List[Applied]()
    for row in rows:
        if len(row) != 3:
            raise ApplyError(
                ApplyError.DATABASE,
                why="a schema_version row has " + String(len(row)) + " columns, not 3",
            )
        var version = _parse_version(row[0])
        if not version:
            raise ApplyError(ApplyError.DATABASE, why="a schema_version row has the version " + row[0])
        out.append(Applied(version.value(), row[1], row[2]))
    return out^


def _newer(rows: List[Applied], set: List[Migration]) raises ApplyError:
    """Refuses the migrations `rows` a database holds when one of them is newer than `set` and says `refuse`."""
    var newest = 0
    if len(set) > 0:
        newest = set[len(set) - 1].version
    for row in rows:
        if row.version > newest and row.older != "may-run":
            raise ApplyError(ApplyError.NEWER, version=row.version, name=row.name)


struct Stop(Copyable, Movable, Writable):
    """Why `_apply_held` stopped: a migration that could not have a lock within its lock timeout and was rolled
    back (`busy`, with `version`, `name` and `why`), or anything else (`error`)."""

    var busy: Bool
    var version: Int
    var name: String
    var why: String
    var error: ApplyError

    def __init__(out self, error: ApplyError):
        self.busy = False
        self.version = 0
        self.name = String()
        self.why = String()
        self.error = error.copy()

    def __init__(out self, version: Int, name: String, why: String):
        self.busy = True
        self.version = version
        self.name = name.copy()
        self.why = why.copy()
        self.error = ApplyError(ApplyError.BUSY)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.error)


def _run_one[S: MigrationSession](mut session: S, migration: Migration, lock_timeout_ms: Int) raises SessionError:
    """One migration in its own transaction with its `schema_version` row; the caller rolls back on a failure."""
    session.batch("BEGIN")
    session.batch("SET LOCAL lock_timeout = " + String(lock_timeout_ms))
    session.batch(migration.sql)
    var params = List[SqlParam]()
    params.append(SqlParam.int4(migration.version))
    params.append(SqlParam.of_text(migration.name))
    params.append(SqlParam.of_text(migration.older.as_str()))
    session.execute(
        "INSERT INTO schema_version (version, name, older_releases) VALUES ($1, $2, $3)",
        params,
    )
    session.batch("COMMIT")


def _rows_and_newer[S: MigrationSession](mut session: S, set: List[Migration]) raises ApplyError -> List[Applied]:
    var rows = _applied(session)
    _newer(rows, set)
    return rows^


def _apply_held[S: MigrationSession](
    mut session: S,
    set: List[Migration],
    lock_timeout_ms: Int,
    mut ran: List[Int],
) raises Stop:
    """`apply_with`'s one attempt while the runners' lock is held: the numbers it ran are added to `ran`."""
    var rows = List[Applied]()
    try:
        rows = _rows_and_newer(session, set)
    except e:
        raise Stop(e)
    for migration in set:
        var present = False
        for row in rows:
            if row.version == migration.version:
                present = True
        if present:
            continue
        try:
            _run_one(session, migration, lock_timeout_ms)
        except e:
            # A failed transaction is rolled back; a lost session took it with it.
            try:
                session.batch("ROLLBACK")
            except:
                pass
            if e.sqlstate == LOCK_NOT_AVAILABLE:
                raise Stop(migration.version, migration.name, e.why)
            raise Stop(ApplyError(ApplyError.FAILED, version=migration.version, name=migration.name, why=e.why))
        ran.append(migration.version)


def apply[S: MigrationSession](mut session: S, set: List[Migration]) raises ApplyError -> List[Int]:
    """Brings the database of `session`, which holds the coordinator's lock, up to `set` with the lock timeout and the
    attempts of `Retry(defaults=True)`, pausing the program between attempts."""
    var pause = SleepPause()
    return apply_with(session, set, Retry(defaults=True), pause)


def apply_with[
    S: MigrationSession, P: Pause
](mut session: S, set: List[Migration], retry: Retry, mut pause: P) raises ApplyError -> List[Int]:
    """Brings the database of `session`, which holds the coordinator's lock, up to `set`: refuses a database that
    holds a migration `set` does not know and that says `refuse`, then runs each migration it lacks, in order, each in
    its own transaction with its `schema_version` row and with `retry`'s lock timeout. Answers the numbers it ran. The
    runner holds `MIGRATE_KEY` while it works, so coordinators that start together run each migration once: the one
    that waits finds it applied and runs nothing.

    A migration that could not have a lock within `retry.lock_timeout_ms` is rolled back whole; the runner lets go of
    `MIGRATE_KEY`, calls `pause` with `retry.pause_ms`, and tries again from the migration it stopped at, up to
    `retry.attempts` attempts in all. Raises `ApplyError`: a newer schema, a migration that failed (rolled back), a
    migration that could not have its locks at any attempt (`BUSY`), the bookkeeping could not be read, or the
    runners' lock could not be had.
    """
    var ran = List[Int]()
    var attempt = 1
    while True:
        var lock = List[SqlParam]()
        lock.append(SqlParam.int8(MIGRATE_KEY))
        try:
            session.execute("SELECT pg_advisory_lock($1)", lock)
        except e:
            raise ApplyError(ApplyError.DATABASE, why=e.why)
        var stop = Optional[Stop]()
        try:
            _apply_held(session, set, retry.lock_timeout_ms, ran)
        except caught:
            stop = Optional[Stop](caught^)
        # A session that cannot unlock is broken, and the server frees the lock as it ends it.
        var unlock = List[SqlParam]()
        unlock.append(SqlParam.int8(MIGRATE_KEY))
        try:
            session.execute("SELECT pg_advisory_unlock($1)", unlock)
        except:
            pass
        if not stop:
            return ran^
        var halt = stop.take()
        if not halt.busy:
            raise halt.error.copy()
        if attempt < retry.attempts:
            warn[
                "a migration could not have its locks within its lock timeout and was rolled back: it is tried again",
                "hostkeeper_coordinator_store.migrate",
            ](
                Field("version", ArgI64(Int64(halt.version))),
                Field("name", ArgStr(halt.name)),
                Field("attempt", ArgI64(Int64(attempt))),
                Field("why", ArgStr(halt.why)),
            )
            pause.pause(retry.pause_ms)
            attempt += 1
        else:
            raise ApplyError(
                ApplyError.BUSY,
                version=halt.version,
                name=halt.name,
                why=halt.why,
                attempts=retry.attempts,
            )
