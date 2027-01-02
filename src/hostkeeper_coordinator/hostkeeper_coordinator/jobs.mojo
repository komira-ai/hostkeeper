# =============================================================================
# jobs.mojo -- the periodic jobs of a coordinator over a database: their names and periods, the claim of the jobs that are due, and the run of the ones claimed.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/periodic.rs (`seed`, `claim`, `prune_instances`, `prune_orders`, `PgJobs`, `Pruned`), of the job
# names and the `--job-every` and `--job-tick-secs` rules of config_database.rs (`job_every`, `JOB_DEFAULTS`, `job_periods`) and of `run_claimed` and `run` of
# jobs.rs (docs/design/coordinator-multi-instance.md, section 9): every coordinator ticks, and a job that is due goes to one of them for the period. The claim
# is one statement: the rows of `periodic_jobs` that are due and that no other claimer holds (`FOR UPDATE SKIP LOCKED`) have `next_run_unix` moved on by the
# job's period. It is not a lease: a coordinator that dies after claiming loses that run, and the job is due again one period later for any coordinator. Time is
# the database's `now()`, or the fixed clock a test gives (`with_clock`).
#
# Differences from the Rust, stated:
#   * The jobs of this build are `request-expiry` and `prune` (`served_jobs`, `job_periods`): the alerts are not observed and the Xcode feed is not read (the flag parser
#     refuses `--job-every alerts=..` and `xcode-feed=..` by name). `job_every` still reads the four names of the Rust `JOBS`, and `job_periods_of` is the Rust
#     `job_periods` for all four.
#   * `prune` deletes the instances unseen for a day and the aged fleet orders. The sessions and the login failures are held in memory by the Mojo api (step H11),
#     so they are not rows to prune: `Pruned` has `instances` and `fleet_orders` only, and `PgJobs` holds no login rules.
#   * The job's write is a `TxWork` run on a writer of the store's pool (`on_writer`), as the Rust `store.write(|tx| ..)`; a failure is a `JobsError` whose text
#     is the write's (`WriteFail.why`), the Rust `Err(String)`.
#   * The periods reach `claim` as a second text array and `want` selects `name, period::bigint AS period` from the two, where the Rust selects `*` of a `text[]`
#     and a `bigint[]`: komira's client binds a parameter by its own type and has no `bigint[]` value. The rest of every statement is the Rust's text.
#   * `run_claimed` runs the claimed jobs one after another on the calling thread (the jobs thread of the lane table), and the request expiry through a
#     `RequestExpiry` (the shared api, which takes its lock for it). The job `xcode-feed` and the job `alerts` are not run (no period of them is given).
#   * `job_periods` takes the `--job-every` list, not the flags, so that it does not depend on the flag parser; `--xcode-feed-url` is never set in this build, so
#     the xcode feed's default period (a day, FEED_EVERY of the Rust xcode_feed.rs) is a constant here.
# =============================================================================

from std.memory import ArcPointer

from db_postgres.wire.pg_types import OID_INT8, PgValue
from log import ArgStr, ArgU64, Field, error, info, warn

from hostkeeper_config.debug_text import debug_str
from hostkeeper_coordinator_store.on_writer import on_writer
from hostkeeper_coordinator_store.pool import WriterJob
from hostkeeper_coordinator_store.postgres import Postgres
from hostkeeper_coordinator_store.session import text_at
from hostkeeper_coordinator_store.store_core import Core
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_coordinator_store.writer import Tx, TxWork, Writer as StoreWriter
from hostkeeper_coordinator_store.writer_types import Halt, WriteFail
from hostkeeper_decide.consts import DOWN_AFTER, ORDER_AGE
from hostkeeper_oidc.spent import Clock

comptime _MODULE = "hostkeeper_coordinator.jobs"

comptime ALERTS: StaticString = "alerts"
"""The job that observes the alerts and logs each new one (not run by this build)."""
comptime REQUEST_EXPIRY: StaticString = "request-expiry"
"""The job that expires the enrollment requests no operator approved in time."""
comptime PRUNE: StaticString = "prune"
"""The job that deletes rows no rule reads any more."""
comptime XCODE_FEED: StaticString = "xcode-feed"
"""The job that reads the list of Xcode releases (not run by this build)."""

comptime INSTANCE_KEEP_SECS: Int64 = 86_400
"""How long an instance's row of `instances` stays after it was last seen: a day."""

comptime DEFAULT_ALERTS_SECS: UInt64 = 15
"""The default period of the job `alerts`."""
comptime DEFAULT_REQUEST_EXPIRY_SECS: UInt64 = 15
"""The default period of the job `request-expiry`."""
comptime DEFAULT_PRUNE_SECS: UInt64 = 3600
"""The default period of the job `prune`."""
comptime DEFAULT_XCODE_FEED_SECS: UInt64 = 86_400
"""The default period of the job `xcode-feed`: a day."""

comptime I64_MAX: UInt64 = 9_223_372_036_854_775_807


def all_jobs() -> List[String]:
    """Every job, as `--job-every` names them, in the Rust order."""
    var out = List[String]()
    out.append(String(ALERTS))
    out.append(String(REQUEST_EXPIRY))
    out.append(String(PRUNE))
    out.append(String(XCODE_FEED))
    return out^


def served_jobs() -> List[String]:
    """The jobs this build runs: `request-expiry` and `prune`."""
    var out = List[String]()
    out.append(String(REQUEST_EXPIRY))
    out.append(String(PRUNE))
    return out^


def default_secs(name: String) -> UInt64:
    """The default period of the job `name` in seconds (`JOB_DEFAULTS`); 0 for a name that is no job."""
    if name == ALERTS:
        return DEFAULT_ALERTS_SECS
    if name == REQUEST_EXPIRY:
        return DEFAULT_REQUEST_EXPIRY_SECS
    if name == PRUNE:
        return DEFAULT_PRUNE_SECS
    if name == XCODE_FEED:
        return DEFAULT_XCODE_FEED_SECS
    return 0


# =============================================================================
# `--job-every` and the periods.
# =============================================================================


struct JobEvery(Copyable, Equatable, Movable, Writable):
    """One `--job-every NAME=SECS`: a job and its period."""

    var name: String
    """The job, one of `all_jobs()`."""
    var secs: UInt64
    """Its period, at least 1."""

    def __init__(out self, var name: String, secs: UInt64):
        self.name = name^
        self.secs = secs

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.secs == other.secs

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("JobEvery { name: ", debug_str(self.name), ", secs: ", self.secs, " }")


def _nonzero_secs(digits: List[UInt8]) -> Optional[UInt64]:
    """The text as Rust's `str::parse::<NonZeroU64>` reads it: one optional `+`, then decimal digits only, at least one, not all zero, in a `u64`."""
    var at = 0
    if len(digits) > 0 and digits[0] == 43:
        at = 1
    if at >= len(digits):
        return Optional[UInt64]()
    var value: UInt64 = 0
    while at < len(digits):
        var digit = digits[at]
        if digit < 48 or digit > 57:
            return Optional[UInt64]()
        var d = UInt64(digit - 48)
        if value > (UInt64.MAX - d) // 10:
            return Optional[UInt64]()
        value = value * 10 + d
        at += 1
    if value == 0:
        return Optional[UInt64]()
    return Optional[UInt64](value)


def job_every(text: String) raises -> JobEvery:
    """Reads `NAME=SECS` of `--job-every`: the job and its period, at least 1 second.

    Raises: `text` has no `=` (`"<text>" is not NAME=SECS`), its name is no job (`no job is named "<name>": one of alerts, request-expiry, prune,
    xcode-feed`), or its period is not a number of seconds of at least 1 (`"<secs>" is not a number of seconds of at least 1`), each as the Rust words it (the
    text of a string in double quotes is Rust's `{:?}` of it)."""
    var bytes = text.as_bytes()
    var cut = -1
    for i in range(len(bytes)):
        if bytes[i] == 61:
            cut = i
            break
    if cut < 0:
        raise Error(debug_str(text) + " is not NAME=SECS")
    var name_bytes = List[UInt8]()
    for i in range(cut):
        name_bytes.append(bytes[i])
    var secs_bytes = List[UInt8]()
    for i in range(cut + 1, len(bytes)):
        secs_bytes.append(bytes[i])
    var name = String(unsafe_from_utf8=Span(name_bytes))
    var known = all_jobs()
    var found = False
    for i in range(len(known)):
        if known[i] == name:
            found = True
    if not found:
        var listed = String()
        for i in range(len(known)):
            if i > 0:
                listed += ", "
            listed += known[i]
        raise Error("no job is named " + debug_str(name) + ": one of " + listed)
    var secs = _nonzero_secs(secs_bytes)
    if not secs:
        raise Error(debug_str(String(unsafe_from_utf8=Span(secs_bytes))) + " is not a number of seconds of at least 1")
    return JobEvery(name^, secs.value())


struct JobPeriod(Copyable, Equatable, Movable, Writable):
    """A job and its period in seconds, as `claim` takes them."""

    var name: String
    var secs: Int64

    def __init__(out self, var name: String, secs: Int64):
        self.name = name^
        self.secs = secs

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.secs == other.secs

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("(", debug_str(self.name), ", ", self.secs, ")")


def _period_of(name: String, every: List[JobEvery]) -> JobPeriod:
    """The period of the job `name`: the last `--job-every` of it, else its default; a period past an `i64` is the greatest one."""
    var secs = default_secs(name)
    var i = len(every)
    while i > 0:
        i -= 1
        if every[i].name == name:
            secs = every[i].secs
            break
    if secs > I64_MAX:
        secs = I64_MAX
    return JobPeriod(name.copy(), Int64(secs))


def job_periods_of(every: List[JobEvery], xcode_feed: Bool) -> List[JobPeriod]:
    """Every job with its period: the default, or the last `--job-every` of it, in the order of `all_jobs()`; the job `xcode-feed` only with `xcode_feed` (a feed
    URL is set), so that no row of it is seeded or claimed without one (the Rust `job_periods`)."""
    var out = List[JobPeriod]()
    var all = all_jobs()
    for i in range(len(all)):
        if all[i] == XCODE_FEED and not xcode_feed:
            continue
        out.append(_period_of(all[i], every))
    return out^


def job_periods(every: List[JobEvery]) -> List[JobPeriod]:
    """The periods of the jobs this build runs (`request-expiry` and `prune`, in that order): the default, or the last `--job-every` of the job."""
    var out = List[JobPeriod]()
    var served = served_jobs()
    for i in range(len(served)):
        out.append(_period_of(served[i], every))
    return out^


# =============================================================================
# The statements (periodic.rs).
# =============================================================================


def _now_of(n: Int) -> String:
    """The database's second, or the caller's `$n` when it gives one."""
    return "coalesce($" + String(n) + "::bigint, extract(epoch FROM now())::bigint)"


def _seed_sql() -> String:
    return (
        "INSERT INTO periodic_jobs (name, next_run_unix) SELECT name, "
        + _now_of(2)
        + " FROM unnest($1::text[]) AS name ON CONFLICT (name) DO NOTHING"
    )


def _claim_sql() -> String:
    return (
        "WITH t AS (SELECT "
        + _now_of(4)
        + ' AS now), want AS (SELECT name, period::bigint AS period FROM unnest($1::text[], $2::text[]) AS w(name, period)),'
        ' due AS (SELECT j."name" FROM periodic_jobs j, t WHERE j."name" IN (SELECT name FROM want) AND j.next_run_unix <= t."now"'
        ' ORDER BY j.next_run_unix, j."name" FOR UPDATE OF j SKIP LOCKED) UPDATE periodic_jobs j SET next_run_unix = t."now" + want.period,'
        ' last_run_unix = t."now", last_instance = $3 FROM due, want, t WHERE j."name" = due."name" AND want."name" = j."name"'
        ' RETURNING j."name"'
    )


def _prune_instances_sql() -> String:
    return "DELETE FROM instances WHERE seen_unix < " + _now_of(1) + " - $2"


def _prune_orders_sql() -> String:
    var now = _now_of(1)
    return (
        "DELETE FROM fleet_orders o WHERE o.at_unix <= "
        + now
        + " - $2 AND NOT EXISTS (SELECT 1 FROM fleet_hosts h WHERE h.host_id = o.host_id AND h.seen_unix <= "
        + now
        + " - $3)"
    )


def _at_param(at: Optional[Int64]) -> PgValue:
    """The second the statements judge by, or `NULL` for the database's own."""
    if at:
        return PgValue.int8(at.value())
    return PgValue.null(OID_INT8)


struct _Seed(TxWork):
    """Makes a row for each job of `names` that has none, due at once; one that has a row keeps its due time."""

    var names: List[String]
    var at: Optional[Int64]
    var made: UInt64

    def __init__(out self, var names: List[String], at: Optional[Int64]):
        self.names = names^
        self.at = at
        self.made = 0

    def run(mut self, mut tx: Tx) raises Halt:
        var params = List[PgValue]()
        params.append(PgValue.text_array(self.names))
        params.append(_at_param(self.at))
        self.made = tx.execute(_seed_sql(), params^)


struct _Claim(TxWork):
    """Claims for an instance the jobs of `periods` that are due and that no other claimer holds, moving each one's due time on by its period: the names
    of the jobs it got, in name order."""

    var names: List[String]
    var periods: List[String]
    var instance: String
    var at: Optional[Int64]
    var claimed: List[String]

    def __init__(out self, var names: List[String], var periods: List[String], instance: String, at: Optional[Int64]):
        self.names = names^
        self.periods = periods^
        self.instance = instance.copy()
        self.at = at
        self.claimed = List[String]()

    def run(mut self, mut tx: Tx) raises Halt:
        var params = List[PgValue]()
        params.append(PgValue.text_array(self.names))
        params.append(PgValue.text_array(self.periods))
        params.append(PgValue.text(self.instance.copy()))
        params.append(_at_param(self.at))
        var rows = tx.query(_claim_sql(), params^)
        var got = List[String]()
        for i in range(rows.__len__()):
            try:
                got.append(text_at(rows, i, 0))
            except fail:
                raise Halt.pg(fail)
        _sort(got)
        self.claimed = got^


def _sort(mut names: List[String]):
    """Puts `names` in byte order."""
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            var held = names[j].copy()
            names[j] = names[j - 1].copy()
            names[j - 1] = held^
            j -= 1


struct Pruned(Copyable, Equatable, Movable, Writable):
    """What one run of the job `prune` deleted."""

    var instances: UInt64
    """Rows of instances not seen for a day."""
    var fleet_orders: UInt64
    """Orders that aged out, of hosts that still heartbeat."""

    def __init__(out self, instances: UInt64, fleet_orders: UInt64):
        self.instances = instances
        self.fleet_orders = fleet_orders

    def __eq__(self, other: Self) -> Bool:
        return self.instances == other.instances and self.fleet_orders == other.fleet_orders

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Pruned { instances: ", self.instances, ", fleet_orders: ", self.fleet_orders, " }")


struct _Prune(TxWork):
    """The job `prune` in one transaction: the instances unseen for a day and the orders that aged out, of a host that still heartbeats or none."""

    var at: Optional[Int64]
    var pruned: Pruned

    def __init__(out self, at: Optional[Int64]):
        self.at = at
        self.pruned = Pruned(0, 0)

    def run(mut self, mut tx: Tx) raises Halt:
        var instances = List[PgValue]()
        instances.append(_at_param(self.at))
        instances.append(PgValue.int8(INSTANCE_KEEP_SECS))
        var gone = tx.execute(_prune_instances_sql(), instances^)
        var orders = List[PgValue]()
        orders.append(_at_param(self.at))
        orders.append(PgValue.int8(Int64(ORDER_AGE)))
        orders.append(PgValue.int8(Int64(DOWN_AFTER)))
        var freed = tx.execute(_prune_orders_sql(), orders^)
        self.pruned = Pruned(gone, freed)


struct _Write[W: TxWork & Movable & Deinitable](WriterJob):
    """A `TxWork` as the job of a writer: its transaction, and what failed."""

    var body: Self.W
    var fail: Optional[WriteFail]

    def __init__(out self, var body: Self.W):
        self.body = body^
        self.fail = Optional[WriteFail]()

    def run(mut self, mut writer: StoreWriter):
        try:
            writer.transact(Optional[UInt64](), self.body)
        except e:
            self.fail = Optional[WriteFail](e^)


# =============================================================================
# PgJobs.
# =============================================================================


struct JobsError(Copyable, Equatable, Movable, Writable):
    """Why a job's write did not land: the store's words (`WriteFail.why`), as the Rust `Err(String)`."""

    var why: String

    def __init__(out self, var why: String):
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


def _written[W: TxWork & Movable & Deinitable](core: ArcPointer[Core], mut job: _Write[W]) raises JobsError:
    """Runs `job` on a writer of the store, unless the store is lost."""
    try:
        on_writer(core[].pool, core[].link, job)
    except fail:
        raise JobsError(fail.why.copy())
    if job.fail:
        raise JobsError(job.fail.value().why.copy())


struct PgJobs[C: Clock & Copyable](Copyable, Movable):
    """The periodic jobs of a coordinator over a database."""

    var _store: Postgres[Self.C]
    var _periods: List[JobPeriod]
    var _clock: Optional[UnixClock]
    """A fixed clock in place of the database's, for a test."""

    def __init__(out self, var store: Postgres[Self.C], var periods: List[JobPeriod]):
        """The jobs of `periods` on `store`, judged by the database's clock; no row is made (`seed`)."""
        self._store = store^
        self._periods = periods^
        self._clock = Optional[UnixClock]()

    @staticmethod
    def start(store: Postgres[Self.C], periods: List[JobPeriod]) raises JobsError -> Self:
        """The jobs of `periods` on `store`, each made due at once if the table has no row for it.

        Raises `JobsError`: why the rows could not be made."""
        var started = Self(store.copy(), periods.copy())
        started.seed()
        return started^

    def with_clock(var self, clock: UnixClock) -> Self:
        """The same jobs judged by `clock` instead of the database's `now()`; copies of the clock share its second, so a test keeps one to move it."""
        self._clock = Optional[UnixClock](clock.copy())
        return self^

    def _at(self) -> Optional[Int64]:
        if not self._clock:
            return Optional[Int64]()
        return Optional[Int64](Int64(min(self._clock.value().now(), I64_MAX)))

    def seed(self) raises JobsError:
        """Makes the rows of the jobs that have none, due at the clock's second; a job that has a row keeps its due time.

        Raises `JobsError`: why they could not be written."""
        var names = List[String]()
        for i in range(len(self._periods)):
            names.append(self._periods[i].name.copy())
        var job = _Write[_Seed](_Seed(names^, self._at()))
        _written(self._store.core(), job)

    def seed_made(self) raises JobsError -> UInt64:
        """`seed`, and how many rows it made."""
        var names = List[String]()
        for i in range(len(self._periods)):
            names.append(self._periods[i].name.copy())
        var job = _Write[_Seed](_Seed(names^, self._at()))
        _written(self._store.core(), job)
        return job.body.made

    def claim(self) raises JobsError -> List[String]:
        """Claims for this instance the jobs that are due and that no other claimer holds, moving each one's due time on by its period: their names, in name
        order.

        Raises `JobsError`: why the claim could not be written; nothing is claimed."""
        var names = List[String]()
        var periods = List[String]()
        for i in range(len(self._periods)):
            names.append(self._periods[i].name.copy())
            periods.append(String(self._periods[i].secs))
        var job = _Write[_Claim](_Claim(names^, periods^, self._store.instance().id, self._at()))
        _written(self._store.core(), job)
        return job.body.claimed.copy()

    def prune(self) raises JobsError -> Pruned:
        """The job `prune`: the instances unseen for a day and the aged orders of hosts that still heartbeat deleted, in one transaction.

        Raises `JobsError`: why the rows could not be deleted."""
        var job = _Write[_Prune](_Prune(self._at()))
        _written(self._store.core(), job)
        return job.body.pruned.copy()


# =============================================================================
# The run of the jobs claimed.
# =============================================================================


trait RequestExpiry(Movable, Deinitable):
    """What the job `request-expiry` asks of the program: the enrollment's requests that waited longer than the request TTL expired. It does it under the
    shared api's lock and reports its own failures."""

    def expire_requests(self):
        ...


def _run_job[C: Clock & Copyable, E: RequestExpiry](jobs: PgJobs[C], expiry: E, enrolled: Bool, name: String) -> Optional[String]:
    """Runs the job `name`: why it failed, when it did."""
    if name == REQUEST_EXPIRY:
        if enrolled:
            expiry.expire_requests()
        return Optional[String]()
    if name == PRUNE:
        try:
            var pruned = jobs.prune()
            info["the rows no rule reads were pruned", _MODULE](
                Field("instances", ArgU64(pruned.instances)), Field("fleet_orders", ArgU64(pruned.fleet_orders))
            )
        except why:
            return Optional[String](String(why))
        return Optional[String]()
    return Optional[String]("no job is named " + name)


def run_claimed[
    C: Clock & Copyable, E: RequestExpiry
](jobs: PgJobs[C], expiry: E, enrolled: Bool) -> List[String]:
    """One tick: claims the jobs that are due and runs each one this instance got, one after another; the names of the jobs it ran. A claim that fails runs
    nothing (the jobs are due again at the next tick, on any coordinator: `warn` "the periodic jobs could not be claimed") and a job that fails is logged
    (`error` "a periodic job failed", `job` and `why`); it never raises. `request-expiry` asks `expiry` only when `enrolled` (enrollment is on)."""
    var claimed: List[String]
    try:
        claimed = jobs.claim()
    except why:
        warn["the periodic jobs could not be claimed", _MODULE](Field("why", ArgStr(String(why))))
        return List[String]()
    for i in range(len(claimed)):
        var failed = _run_job(jobs, expiry, enrolled, claimed[i])
        if failed:
            error["a periodic job failed", _MODULE](Field("job", ArgStr(claimed[i].copy())), Field("why", ArgStr(failed.value().copy())))
    return claimed^
