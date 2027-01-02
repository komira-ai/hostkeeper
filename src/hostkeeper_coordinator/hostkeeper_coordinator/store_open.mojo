# =============================================================================
# store_open.mojo -- how the program opens the Postgres store: the options its flags make, the address text of its row, the halt marker, and the open.
# =============================================================================
#
# The port of the database arm of `open_store` of crates/hostkeeper-coordinator/src/config_state.rs (the halt marker read before the database is touched, the
# connection string read, the holder, the listen text, the options, the open, and the settling of a marker that lists changes), of `DatabaseFlags::options`
# and `listen_of` of config_database.rs, and of the system clock the store's spent ids are judged by (`wall_clock`, `oidc_clock`).
#
#   store_options       `Options` of the store from the flags: the pool (`--database-pool`, the store lane), the migration's waits, the beat, the gate's wait, the
#                       fleet's timing (`--beat-reorder-secs`, `--quiet-secs`), the release and the listen text.
#   listen_text         `heartbeat=<hb> private=<priv>[ lan=<lan>]`: the addresses the instance's row of `instances` says it listens on.
#   holder_of           the holder the store's epoch is recorded with: the first `--server-name`, else `coordinator`.
#   WallClock           the wall clock, as `hostkeeper_oidc.Clock` (the store and CI's spent ids take one).
#   open_database       the marker, the connection string, `open_store`, and the marker settled against the audit table; a `StartError` for each refusal.
#
# Differences from the Rust, stated:
#   * The open runs on the calling thread (`open_store` of the store package does), where Rust runs it on a blocking thread of its own.
#   * A marker that lists changes and whose epoch is not the one the database held before this start, or whose changes are not in the audit table, refuses the start
#     with the Rust text of `ChangesUnwritten` as an io `StartError` (the text is the Rust's; there is no `StartError` kind of its own for it in this build).
#   * The audit numbers are looked for by `seq = ANY($1::text[]::bigint[])` over a text array (komira's client binds no `bigint[]`); the Rust sends a `bigint[]`.
#   * `store_options` takes the flags' values as `Int`s and saturates a count of seconds whose milliseconds do not fit an `Int`; a `--migrate-attempts` below 1 (the
#     flag refuses it) is taken as 1, because a migration is tried at least once.
# =============================================================================

from std.os import remove

from clock import now_unix_ms
from db_postgres.wire.pg_types import PgValue
from log import ArgStr, Field, warn

from hostkeeper_coordinator_store.database_error import DatabaseError
from hostkeeper_coordinator_store.dsn import Dsn
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry
from hostkeeper_coordinator_store.ops_pending import Marker
from hostkeeper_coordinator_store.pg_error import ends_session
from hostkeeper_coordinator_store.postgres import Postgres, Started, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Session, int8_at
from hostkeeper_coordinator_store.store_core import ReadJob, read_on
from hostkeeper_oidc.spent import Clock

from hostkeeper_coordinator.start_error import StartError

comptime _MODULE = "hostkeeper_coordinator.store_open"

comptime DEFAULT_HOLDER: StaticString = "coordinator"
"""The holder a start without a `--server-name` records its epoch with."""

comptime _MAX_SECS_IN_MS: Int = 9_223_372_036_854_775
"""The most seconds whose milliseconds fit an `Int`."""

comptime _I64_MAX: UInt64 = 9_223_372_036_854_775_807


struct WallClock(Clock, Copyable, Movable):
    """The wall clock, as unix seconds: what the store judges CI's spent ids by, and the time its start is made at. It reads 0 before the epoch."""

    def __init__(out self):
        pass

    def now_unix(self) -> UInt64:
        return UInt64(max(now_unix_ms(), 0)) // 1000


def _ms(secs: Int) -> Int:
    """`secs` seconds in milliseconds; 0 for a negative count, and the greatest count that fits for one that does not."""
    if secs < 0:
        return 0
    if secs > _MAX_SECS_IN_MS:
        return _MAX_SECS_IN_MS * 1000
    return secs * 1000


def _secs(secs: Int) -> UInt64:
    """A count of seconds as the unsigned number `Timing.of` takes: 0 for a negative one."""
    if secs < 0:
        return 0
    return UInt64(secs)


def store_options(
    database_pool: Int,
    instance_beat_secs: Int,
    migrate_retry_secs: Int,
    migrate_attempts: Int,
    migrate_ddl_lock_timeout_ms: Int,
    operator_gate_wait_ms: Int,
    beat_reorder_secs: Int,
    quiet_secs: Int,
    release: String,
    listen: String,
) -> Options:
    """The store's options of the flags (`DatabaseFlags::options`): `--database-pool` writing sessions, a migration that waits `--migrate-ddl-lock-timeout-ms` for
    a lock and is tried `--migrate-attempts` times `--migrate-retry-secs` apart, the instance's row beaten every `--instance-beat-secs`, an edit that waits
    `--operator-gate-wait-ms` for the gate, the fleet's timing of `--beat-reorder-secs` and `--quiet-secs`, for an instance that runs `release` and listens
    on `listen`."""
    var retry = Retry(defaults=True)
    try:
        retry = Retry(migrate_ddl_lock_timeout_ms, _ms(migrate_retry_secs), migrate_attempts if migrate_attempts >= 1 else 1)
    except:
        pass  # attempts is at least 1 here, which is the only thing `Retry` refuses
    return Options(
        database_pool,
        retry,
        _ms(instance_beat_secs),
        release.copy(),
        listen.copy(),
        operator_gate_wait_ms,
        Timing.of(_secs(beat_reorder_secs), _secs(quiet_secs)),
    )


def listen_text(heartbeat: String, private: String, lan: Optional[String]) -> String:
    """The addresses an instance listens on, as its row of `instances` says them (`listen_of`): the heartbeat listener's, the private one's, and the LAN
    listener's when there is one: `heartbeat=<hb> private=<priv>[ lan=<lan>]`."""
    var text = "heartbeat=" + heartbeat + " private=" + private
    if lan:
        text += " lan=" + lan.value()
    return text^


def holder_of(server_names: List[String]) -> String:
    """The holder the epoch of the database is recorded with: the first `--server-name`, else `coordinator`."""
    if len(server_names) > 0:
        return server_names[0].copy()
    return String(DEFAULT_HOLDER)


# =============================================================================
# The marker of changes not yet written, settled against the audit table.
# =============================================================================


def _unwritten_text(marker: String, numbers: List[UInt64]) -> String:
    """The refusal of a marker whose changes are not held (`StartError::ChangesUnwritten`)."""
    var listed = String()
    for i in range(len(numbers)):
        if i > 0:
            listed += ", "
        listed += String(numbers[i])
    return (
        marker
        + ": the changes numbered "
        + listed
        + " were in memory and not yet written to the ops file when the coordinator stopped, and it does not hold them; look each up by its number in the"
        " coordinator's log (target hostkeeper_coordinator::audit), make it again by hand if it still matters (a halt is raised again by the host's next report"
        " while the host is up), and remove this file to start"
    )


struct _Held(ReadJob):
    """Which of the audit numbers a marker lists are rows of `audit`."""

    var wanted: List[String]
    var held: List[Int64]
    var fail: Optional[String]

    def __init__(out self, var wanted: List[String]):
        self.wanted = wanted^
        self.held = List[Int64]()
        self.fail = Optional[String]()

    def run(mut self, mut session: Session) -> Bool:
        try:
            var params = List[PgValue]()
            params.append(PgValue.text_array(self.wanted))
            var rows = session.query("SELECT seq FROM audit WHERE seq = ANY($1::text[]::bigint[])", params^)
            for i in range(rows.__len__()):
                self.held.append(int8_at(rows, i, 0))
        except fail:
            var ends = ends_session(fail.text, fail.closed)
            self.fail = Optional[String](String(fail))
            return not ends
        return True


def settle_in_database[
    C: Clock & Copyable
](store: Postgres[C], marker: String, numbers: List[UInt64]) raises StartError:
    """Settles the marker at `marker`, which lists the audit `numbers`, against the `audit` table of `store`: every change a memory-first commit holds has its
    audit row in the same transaction, so a number in the table is a change that landed. A marker whose every number is there is logged and removed; one with a
    number that is not refuses the start, naming it. A marker of another epoch than the one the database held before this start refuses it naming every number:
    another coordinator led since, and a number in the table may be its change.

    Raises `StartError`: a change it lists did not land, the table could not be read, or the marker could not be removed."""
    var epoch = store.epoch()
    var now = epoch.value() if epoch else UInt64(0)
    var before = now - 1 if now > 0 else UInt64(0)
    var written_at = Marker.epoch_at(marker)
    if written_at and written_at.value() != before:
        raise StartError.io(_unwritten_text(marker, numbers))
    var wanted = List[String]()
    for i in range(len(numbers)):
        wanted.append(String(min(numbers[i], _I64_MAX)))
    var job = _Held(wanted^)
    var unread = read_on(store.core(), job)
    if unread:
        raise StartError.database(String(DatabaseError.load(unread.value())))
    if job.fail:
        raise StartError.database(String(DatabaseError.load(job.fail.value())))
    var missing = List[UInt64]()
    for i in range(len(numbers)):
        var found = False
        for h in range(len(job.held)):
            if job.held[h] >= 0 and UInt64(job.held[h]) == numbers[i]:
                found = True
        if not found:
            missing.append(numbers[i])
    if len(missing) > 0:
        raise StartError.io(_unwritten_text(marker, missing))
    try:
        remove(marker)
    except e:
        raise StartError.io(String(e))
    warn["the changes the marker listed landed before the coordinator stopped: the marker is removed", _MODULE](
        Field("path", ArgStr(marker.copy()))
    )


# =============================================================================
# The open.
# =============================================================================


def open_database_with[
    C: Clock & Copyable
](
    dsn_file: String, halt_marker_file: String, options: Options, holder: String, unix: UInt64, var clock: C
) raises StartError -> Started[C]:
    """Opens the store of the connection string in `dsn_file` (`--database-dsn-file`) as the start does, at the second `unix`, CI's spent ids judged by `clock`:
    a marker at `halt_marker_file` (`--halt-marker-file`) that lists nothing this build reads refuses the start before the database is touched, then the
    connection string is read, the store is opened (the lock, the migrations, the epoch, the load) and a marker that lists changes is settled against the
    audit table.

    Raises `StartError`: the marker is `halt_write_unfinished` (nothing it lists is readable), the string or the database is refused (`database`), or the marker's
    changes did not land (`io`)."""
    var listed = Optional[List[UInt64]]()
    var marker = Marker.read(halt_marker_file)
    if marker:
        if marker.value().kind == Marker.UNLISTED:
            raise StartError.halt_write_unfinished(halt_marker_file)
        listed = Optional[List[UInt64]](marker.value().numbers.copy())
    var dsn: Dsn
    try:
        dsn = Dsn.read(dsn_file)
    except e:
        raise StartError.database(String(DatabaseError.of_dsn(e)))
    var started: Started[C]
    try:
        started = open_store(dsn, options, holder, unix, clock^)
    except e:
        raise StartError.database(String(e))
    if listed:
        try:
            settle_in_database(started.store, halt_marker_file, listed.value())
        except refused:
            started.store.stop()
            raise refused^
    return started^


def open_database(
    dsn_file: String, halt_marker_file: String, options: Options, holder: String
) raises StartError -> Started[WallClock]:
    """`open_database_with` at the wall clock's second, with the wall clock judging CI's spent ids."""
    var at = WallClock().now_unix()
    return open_database_with(dsn_file, halt_marker_file, options, holder, at, WallClock())
