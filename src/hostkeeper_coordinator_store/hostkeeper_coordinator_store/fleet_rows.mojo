# =============================================================================
# fleet_rows.mojo -- the fleet's rows: a heartbeat kept as the host's row, its bakes and the orders it settles.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/fleet_rows.rs (docs/design/coordinator-multi-instance.md,
# sections 5.1 and 5.2; migration `0024`): a heartbeat this coordinator answers is kept as the host's row of `fleet_hosts`,
# with its bakes and the orders its report settles, in one statement (`BEAT`) run on a writing session outside a
# transaction (`Writer.once`), so any instance that hears a host's next beat finds the rows where the last one left them.
#
# The statement, in its parts, each seeing the rows as they were before it:
#
# - The gap rule. The newest `seen_unix` of `fleet_hosts`, read before the beat's own upsert: when it is `Timing.down_after`
#   old or older, or there is no row, the whole fleet is stale (a database restart, an outage, a first start) and
#   `cluster_quiet.until_unix` is raised to the beat's moment plus `Timing.quiet`, with `greatest`, so it never goes back
#   and two beats that both see the gap write the same time.
# - The ordered upsert. The host's row is replaced only by a beat whose `sent_unix` (the host's clock) is not older than
#   the stored one, or when the stored row is older than `Timing.reorder` by the database's clock (a host whose clock
#   stepped back is believed again then). An agent dials a new connection per beat, so two instances can write one host's
#   beats out of order; a dropped beat changes nothing below, and the heartbeat is answered all the same. The upsert takes
#   the host's row lock, so two beats of one host are applied one after the other, the second judged against the first.
# - The bake, only when the beat was applied: for each service of a beat that counts, one more beat when the stored bake is
#   at the same version and its last beat is younger than `Timing.down_after`, else one; the row deleted for a service whose
#   beat does not count (`bake::Bake::after` as a `CASE`).
# - The release of slots, only when the beat was applied: an update or install order of a service whose version the beat
#   reports running is done, and its row is deleted. An uninstall's is not: it ends at its verdict, which the deciding
#   transaction reads.
#
# Every time is the database's `now()`; none is the coordinator's. Nothing here decides.
#
# Differences from the Rust code:
# - komira's client has no `bool[]` parameter: the two arrays of flags are bound as `text[]` of `true` and `false` and cast
#   in the statement (`$11::text[]::bool[]`), which gives the server the same arrays. This is the one place `BEAT` differs
#   from the Rust text.
# - `DOWN_AFTER` of fleet.rs (45 seconds) is `DOWN_AFTER_SECS` here: the fleet is not ported yet.
# - `keep` answers what became of the beat (`KeepOutcome`) as well as logging it, and runs on a pool and a link it is
#   given, not on the store.
# =============================================================================

from db_postgres.wire.pg_types import PgValue
from log import ArgStr, Field, debug, warn

from hostkeeper_coordinator_store.beat import HostBeat
from hostkeeper_coordinator_store.link import Link
from hostkeeper_coordinator_store.on_writer import on_writer
from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.pool import Pool, WriterJob
from hostkeeper_coordinator_store.rows import Ty, Val
from hostkeeper_coordinator_store.session import Session, bool_at
from hostkeeper_coordinator_store.writer import OnceStatement, Writer as StoreWriter
from hostkeeper_coordinator_store.writer_types import WriteFail

comptime DOWN_AFTER_SECS: Int = 45
"""How long a host may be silent before it is down (`fleet::DOWN_AFTER`)."""

comptime MAX_QUIET_SECS: Int = 4_294_967_295
"""The longest quiet time the beat statement sets, in seconds: `u32::MAX`, about 136 years."""


@fieldwise_init
struct Timing(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The times of the beat statement, in seconds (section 12 of the design)."""

    var down_after: Int64
    """How long a host may be silent before it is down: a bake whose last beat is this old starts again, and a fleet whose
    newest beat is this old is in a gap."""
    var reorder: Int64
    """How old the stored beat must be before a beat older by the host's clock replaces it (`--beat-reorder-secs`)."""
    var quiet: Int64
    """How long after a gap in the beats nothing is decided (`--quiet-secs`)."""

    @staticmethod
    def of(reorder_secs: UInt64, quiet_secs: UInt64) -> Timing:
        """The times of `--beat-reorder-secs` and `--quiet-secs`, with `DOWN_AFTER_SECS`. A quiet time past
        `MAX_QUIET_SECS` is that many seconds, more than a century: the statement adds it to the database's clock in a
        `bigint`, which a larger one would overflow at every gap."""
        var quiet = _secs(quiet_secs)
        if quiet > Int64(MAX_QUIET_SECS):
            quiet = Int64(MAX_QUIET_SECS)
        return Timing(Int64(DOWN_AFTER_SECS), _secs(reorder_secs), quiet)

    def __eq__(self, other: Self) -> Bool:
        return self.down_after == other.down_after and self.reorder == other.reorder and self.quiet == other.quiet

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "Timing { down_after: ", self.down_after, ", reorder: ", self.reorder, ", quiet: ", self.quiet, " }"
        )


def _secs(secs: UInt64) -> Int64:
    """`i64::try_from(secs).unwrap_or(i64::MAX)`."""
    if secs > UInt64(Int64.MAX):
        return Int64.MAX
    return Int64(secs)


def BEAT() -> String:
    """The beat statement: `$1` host, `$2` role, `$3` beat, `$4` the host's clock, `$5` instance, `$6`
    `Timing.down_after`, `$7` `Timing.reorder`, `$8` `Timing.quiet`, and the services the beat names as four arrays: name,
    version, whether the beat counts toward its bake, whether the host runs that version (the last two as `text[]`
    of `true` and `false`). It answers whether the beat was applied. A column whose name is a word of the hygiene lint is
    quoted after a dot."""
    return String(
        "WITH clock AS (SELECT extract(epoch FROM now())::bigint AS now), "
        "gap AS (SELECT coalesce(max(seen_unix), 0) AS newest FROM fleet_hosts), "
        "quiet AS (UPDATE cluster_quiet SET until_unix = greatest(until_unix, (SELECT now FROM clock) + $8) "
        "WHERE id = 1 AND (SELECT newest FROM gap) <= (SELECT now FROM clock) - $6 RETURNING 1), "
        "written AS (INSERT INTO fleet_hosts AS f (host_id, role, beat, seen_unix, sent_unix, instance) "
        "SELECT $1, $2, $3, now, $4, $5 FROM clock "
        'ON CONFLICT (host_id) DO UPDATE SET "role" = excluded."role", beat = excluded."beat", '
        "seen_unix = excluded.seen_unix, sent_unix = excluded.sent_unix, "
        '"instance" = excluded."instance" '
        "WHERE excluded.sent_unix >= f.sent_unix OR f.seen_unix < excluded.seen_unix - $7 "
        "RETURNING 1), "
        "said AS (SELECT * FROM unnest($9::text[], $10::text[], $11::text[]::bool[], $12::text[]::bool[]) "
        "AS s(said_service, said_version, said_counts, said_runs)), "
        'baked AS (INSERT INTO fleet_bakes AS b (host_id, service, "target", "beats", at_unix) '
        "SELECT $1, said_service, said_version, 1, (SELECT now FROM clock) FROM said "
        "WHERE said_counts AND EXISTS (SELECT 1 FROM written) "
        "ON CONFLICT (host_id, service) DO UPDATE SET "
        '"beats" = CASE WHEN b."target" = excluded."target" AND b.at_unix > excluded.at_unix - $6 '
        'THEN least(b."beats", 2147483646) + 1 ELSE 1 END, '
        '"target" = excluded."target", at_unix = excluded.at_unix '
        "RETURNING 1), "
        "unbaked AS (DELETE FROM fleet_bakes b USING said "
        'WHERE b.host_id = $1 AND b."service" = said_service AND NOT said_counts '
        "AND EXISTS (SELECT 1 FROM written) RETURNING 1), "
        "freed AS (DELETE FROM fleet_orders o USING said "
        'WHERE o.host_id = $1 AND o."service" = said_service AND o."target" = said_version '
        "AND said_runs AND o.uninstall_id IS NULL AND EXISTS (SELECT 1 FROM written) RETURNING 1) "
        "SELECT EXISTS (SELECT 1 FROM written)"
    )


def _flag(on: Bool) -> String:
    if on:
        return String("true")
    return String("false")


def beat(mut session: Session, b: HostBeat, instance: String, timing: Timing) raises Fail -> Bool:
    """Runs the beat statement for `b`, heard by the instance `instance`, on `session`: true when the beat was applied,
    false when it was dropped as older than the stored one.

    Raises `Fail`: the client's error."""
    var services = List[String]()
    var versions = List[String]()
    var counts = List[String]()
    var runs = List[String]()
    for said in b.services:
        services.append(said.service.copy())
        versions.append(said.version.copy())
        counts.append(_flag(said.counts))
        runs.append(_flag(said.runs))
    var params = List[PgValue]()
    params.append(PgValue.text(b.host_id.copy()))
    params.append(PgValue.text(b.role.copy()))
    params.append(Val.bytes(b.beat.copy()).param(Ty.TEXT))
    params.append(PgValue.int8(b.sent_unix))
    params.append(PgValue.text(instance.copy()))
    params.append(PgValue.int8(timing.down_after))
    params.append(PgValue.int8(timing.reorder))
    params.append(PgValue.int8(timing.quiet))
    params.append(PgValue.text_array(services))
    params.append(PgValue.text_array(versions))
    params.append(PgValue.text_array(counts))
    params.append(PgValue.text_array(runs))
    var row = session.query_one(BEAT(), params^)
    return bool_at(row, 0, 0)


struct _BeatStatement(OnceStatement):
    """The beat statement as the one statement of `Writer.once`."""

    var beat: HostBeat
    var instance: String
    var timing: Timing
    var applied: Bool

    def __init__(out self, var beat: HostBeat, var instance: String, timing: Timing):
        self.beat = beat^
        self.instance = instance^
        self.timing = timing
        self.applied = False

    def run(mut self, mut session: Session) raises Fail:
        self.applied = beat(session, self.beat, self.instance, self.timing)


struct _KeepJob(WriterJob):
    """The beat statement on a writer, with what became of it."""

    var statement: _BeatStatement
    var fail: Optional[WriteFail]

    def __init__(out self, var statement: _BeatStatement):
        self.statement = statement^
        self.fail = Optional[WriteFail]()

    def run(mut self, mut writer: StoreWriter):
        try:
            writer.once(self.statement)
        except e:
            self.fail = Optional[WriteFail](e^)


struct KeepOutcome(Copyable, Equatable, Movable, Writable):
    """What became of a beat `keep` was given: `KEPT` (applied), `OLDER` (dropped as older than the stored one), `LOST`
    (the store says it is lost, or was lost by the beat) or `REFUSED` (the server refused it, or its outcome is not
    known)."""

    var kind: UInt8
    var why: String

    comptime KEPT: UInt8 = 0
    comptime OLDER: UInt8 = 1
    comptime LOST: UInt8 = 2
    comptime REFUSED: UInt8 = 3

    def __init__(out self, kind: UInt8, var why: String):
        self.kind = kind
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.KEPT:
            writer.write("Kept")
        elif self.kind == Self.OLDER:
            writer.write("Older")
        elif self.kind == Self.LOST:
            writer.write("Lost(", self.why, ")")
        else:
            writer.write("Refused(", self.why, ")")


def keep(pool: Pool, link: Link, var beat: HostBeat, instance: String, timing: Timing) -> KeepOutcome:
    """Keeps `beat` in the fleet's rows, on a writing session of `pool`. A beat dropped as older, or one that cannot be
    written, is logged; the heartbeat is answered all the same."""
    var host = beat.host_id.copy()
    var job = _KeepJob(_BeatStatement(beat^, instance.copy(), timing))
    try:
        on_writer(pool, link, job)
    except e:
        job.fail = Optional[WriteFail](e^)
    if not job.fail:
        if job.statement.applied:
            return KeepOutcome(KeepOutcome.KEPT, String())
        debug["a beat older than the stored one is not kept", "hostkeeper_coordinator_store.fleet_rows"](
            Field("node_id", ArgStr(host))
        )
        return KeepOutcome(KeepOutcome.OLDER, String())
    var fail = job.fail.take()
    if fail.kind == WriteFail.LOST:
        # The store says it is lost, and a heartbeat revives it: no word for each beat.
        debug["a beat is not kept: the store is lost", "hostkeeper_coordinator_store.fleet_rows"](
            Field("node_id", ArgStr(host)), Field("why", ArgStr(fail.why))
        )
        return KeepOutcome(KeepOutcome.LOST, fail.why.copy())
    warn["a beat is not kept", "hostkeeper_coordinator_store.fleet_rows"](
        Field("node_id", ArgStr(host)), Field("why", ArgStr(fail.why))
    )
    return KeepOutcome(KeepOutcome.REFUSED, fail.why.copy())
