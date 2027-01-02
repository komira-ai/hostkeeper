# =============================================================================
# test_jobs.mojo -- the periodic jobs over a server: `--job-every`, the periods, the claim of the jobs that are due, `prune`, and the run of the jobs claimed.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/tests/periodic.rs (over the server of hostkeeper_testdb, a copy of the migrated template for each
# test), of the `--job-every` tests of config_database.rs, and of the `run_claimed` tests of jobs.rs.
#
# Differences from the Rust tests, stated:
#   * The clock is a `UnixClock` a test moves (`PgJobs.with_clock`); the coordinators that claim "at once" are threads of `fork_join` that meet at a counter, with a
#     bound of looks for the meeting; no assertion reads a time.
#   * `prune` has no sessions or login failures to delete here (they are in memory in the Mojo api), so the Rust test of them is cut to the instances and the orders.
#   * The Rust `seed(tx, names, Some(2000))` is `seed_made` of a jobs value whose clock reads 2000.
#   * The jobs of a build run `request-expiry` and `prune` (`job_periods`), the Rust tests' three jobs are `job_periods_of` with no feed.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true
from std.time import sleep

from fork_join import ForkJoinBody, fork_join
from sync import SpinMutex

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.on_writer import STOPPED_TEXT
from hostkeeper_coordinator_store.postgres import Postgres, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount
from hostkeeper_coordinator_store.unix_clock import UnixClock

from hostkeeper_coordinator.jobs import (
    JobEvery,
    JobPeriod,
    PgJobs,
    Pruned,
    RequestExpiry,
    job_every,
    job_periods,
    job_periods_of,
    run_claimed,
)

comptime _TRIES = 60000
comptime _NAP = 0.002
comptime AT: UInt64 = 1_900_000_000
comptime SPENT_NOW: UInt64 = 150


# ---- the server -----------------------------------------------------------------------------------------------------------------------------------------


def _dsn(server: TestServer, db: String) raises -> Dsn:
    return Dsn.parse(
        "host=127.0.0.1 port="
        + String(Int(server.port))
        + " user="
        + String(USER)
        + " password="
        + String(PASSWORD)
        + " dbname="
        + db
        + " sslmode=disable application_name="
        + db
    )


def _options() -> Options:
    return Options(
        2, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", 30_000, Timing.of(30, 30)
    )


def _template(server: TestServer) raises:
    """The database `tpl` with every migration applied, which each test copies."""
    server.create_database("tpl")
    var session = Dial.of(_dsn(server, "tpl"), TIMEOUTS).connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


def _clone(server: TestServer, db: String) raises:
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _stores(server: TestServer, db: String, n: Int) raises -> List[Postgres[SettableClock]]:
    """A copy of the template named `db`, and `n` coordinators started on it, each with its own instance row."""
    _clone(server, db)
    var out = List[Postgres[SettableClock]]()
    for i in range(n):
        var started = open_store(_dsn(server, db), _options(), "claimer-" + String(i), AT, SettableClock(SPENT_NOW))
        out.append(started.store.copy())
    return out^


def _stop(stores: List[Postgres[SettableClock]]):
    for i in range(len(stores)):
        stores[i].stop()


def _periods() -> List[JobPeriod]:
    """The three jobs of the Rust tests: the flags' defaults with no feed."""
    return job_periods_of(List[JobEvery](), False)


def _one(name: String, secs: Int64) -> List[JobPeriod]:
    var out = List[JobPeriod]()
    out.append(JobPeriod(name.copy(), secs))
    return out^


def _jobs_of(
    server: TestServer, db: String, store: Postgres[SettableClock], var periods: List[JobPeriod], clock: UnixClock
) raises -> PgJobs[SettableClock]:
    """The jobs of `periods` on `store`, judged by `clock`. A start seeds by the database's own clock, so the rows it made are dropped and made again at the test's
    second."""
    var jobs = PgJobs[SettableClock].start(store, periods)
    server.execute(db, "DELETE FROM periodic_jobs")
    var held = jobs^.with_clock(clock)
    held.seed()
    return held^


def _row(server: TestServer, db: String, name: String) raises -> String:
    """A row of `periodic_jobs` as `next|last|instance`, `-` for a value that is not there."""
    var rows = server.column(
        db,
        "SELECT concat_ws('|', next_run_unix::text, coalesce(last_run_unix::text, '-'), coalesce(last_instance, '-')) "
        "FROM periodic_jobs WHERE name = '" + name + "'",
    )
    assert_equal(len(rows), 1, "the job " + name + " has a row")
    return rows[0]


def _joined(list: List[String]) -> String:
    var out = String()
    for i in range(len(list)):
        if i > 0:
            out += ","
        out += list[i]
    return out^


def _column(server: TestServer, db: String, sql: String) raises -> String:
    return _joined(server.column(db, sql))


def _claims(jobs: PgJobs[SettableClock]) raises -> String:
    """What `jobs` claims, as text; the claim must not fail."""
    return _joined(jobs.claim())


# ---- the claimers that claim at once --------------------------------------------------------------------------------------------------------------------


struct _Round(Movable):
    """What the claimers of a round tell: how many have come, and what each got."""

    var mutex: SpinMutex
    var arrived: Int
    var got: List[String]

    def __init__(out self, n: Int):
        self.mutex = SpinMutex()
        self.arrived = 0
        self.got = List[String]()
        for _ in range(n):
            self.got.append(String())

    def arrive(mut self):
        self.mutex.lock()
        self.arrived += 1
        self.mutex.unlock()

    def here(mut self) -> Int:
        self.mutex.lock()
        var n = self.arrived
        self.mutex.unlock()
        return n

    def put(mut self, tid: Int, var text: String):
        self.mutex.lock()
        self.got[tid] = text^
        self.mutex.unlock()

    def of(mut self, tid: Int) -> String:
        self.mutex.lock()
        var out = self.got[tid].copy()
        self.mutex.unlock()
        return out^


struct _Claimers(ForkJoinBody):
    """Every jobs value claims once, all of them after all have come."""

    var jobs: List[PgJobs[SettableClock]]
    var round: ArcPointer[_Round]

    def __init__(out self, var jobs: List[PgJobs[SettableClock]], var round: ArcPointer[_Round]):
        self.jobs = jobs^
        self.round = round^

    def run(self, tid: Int) raises:
        self.round[].arrive()
        var met = False
        for _ in range(_TRIES):
            if self.round[].here() >= len(self.jobs):
                met = True
                break
            sleep(_NAP)
        if not met:
            raise Error("the claimers never met")
        try:
            self.round[].put(tid, _joined(self.jobs[tid].claim()))
        except e:
            raise Error(String(e))


def _claim_together(jobs: List[PgJobs[SettableClock]]) raises -> List[String]:
    """What each of `jobs` claimed when they all claimed at once, as comma-joined names."""
    var round = ArcPointer[_Round](_Round(len(jobs)))
    var body = _Claimers(jobs.copy(), round.copy())
    fork_join(body, len(jobs))
    var out = List[String]()
    for i in range(len(jobs)):
        out.append(round[].of(i))
    return out^


def _holders(claimed: List[String], job: String) -> List[Int]:
    """The claimers whose claim has the job `job`."""
    var out = List[Int]()
    for i in range(len(claimed)):
        var names = claimed[i].split(",")
        for n in range(len(names)):
            if String(names[n]) == job:
                out.append(i)
    return out^


def _claimed_count(claimed: List[String]) -> Int:
    var n = 0
    for i in range(len(claimed)):
        if claimed[i] != "":
            n += len(claimed[i].split(","))
    return n


# ---- `--job-every` and the periods ----------------------------------------------------------------------------------------------------------------------


def _refused(text: String) -> String:
    """Why `job_every` refuses `text`; empty when it does not."""
    try:
        _ = job_every(text)
    except e:
        return String(e)
    return String()


def _listed(periods: List[JobPeriod]) -> String:
    var out = String()
    for i in range(len(periods)):
        if i > 0:
            out += ","
        out += periods[i].name + "=" + String(periods[i].secs)
    return out^


# Proves: `NAME=SECS` is read as the job and its period, and a `+` sign and a name with the period after the first `=` are as Rust's parse reads them.
# Catches: a reader that takes the second `=`, or refuses what `NonZeroU64::from_str` takes.
def test_job_every_reads_a_job_and_its_period() raises:
    assert_true(job_every("prune=30") == JobEvery("prune", 30))
    assert_true(job_every("request-expiry=1") == JobEvery("request-expiry", 1))
    assert_true(job_every("alerts=+7") == JobEvery("alerts", 7))
    assert_true(job_every("xcode-feed=18446744073709551615") == JobEvery("xcode-feed", UInt64.MAX))


# Proves: a text with no `=`, a name that is no job, and a period that is not a number of seconds of at least 1 (empty, zero, a sign, a letter, a second `=`,
# one past a u64) are each refused with the Rust words, the quoted parts as Rust's `{:?}` writes them.
# Catches: a refusal that names the wrong part, a zero period (a timer that never waits), and an overflow that wraps.
def test_job_every_refuses_what_is_not_a_job_and_a_period_in_the_rust_words() raises:
    assert_equal(_refused("prune"), '"prune" is not NAME=SECS')
    assert_equal(_refused(""), '"" is not NAME=SECS')
    assert_equal(
        _refused("nap=5"), 'no job is named "nap": one of alerts, request-expiry, prune, xcode-feed'
    )
    assert_equal(_refused("=5"), 'no job is named "": one of alerts, request-expiry, prune, xcode-feed')
    assert_equal(_refused("prune="), '"" is not a number of seconds of at least 1')
    assert_equal(_refused("prune=0"), '"0" is not a number of seconds of at least 1')
    assert_equal(_refused("prune=-1"), '"-1" is not a number of seconds of at least 1')
    assert_equal(_refused("prune=+"), '"+" is not a number of seconds of at least 1')
    assert_equal(_refused("prune=x"), '"x" is not a number of seconds of at least 1')
    assert_equal(_refused("prune=1=2"), '"1=2" is not a number of seconds of at least 1')
    assert_equal(
        _refused("prune=18446744073709551616"), '"18446744073709551616" is not a number of seconds of at least 1'
    )


# Proves: with no `--job-every` the jobs have the defaults (15, 15, 3600) and the job `xcode-feed` (a day) only with a feed; the last `--job-every` of a name wins;
# a period past an i64 is the greatest i64; this build's jobs are `request-expiry` and `prune` alone.
# Catches: a feed job that is claimed with no feed set, a first `--job-every` that wins, and a period that wraps negative.
def test_the_periods_are_the_defaults_the_last_job_every_of_a_name_and_the_jobs_of_the_build() raises:
    assert_equal(_listed(job_periods_of(List[JobEvery](), False)), "alerts=15,request-expiry=15,prune=3600")
    assert_equal(
        _listed(job_periods_of(List[JobEvery](), True)), "alerts=15,request-expiry=15,prune=3600,xcode-feed=86400"
    )
    var every = List[JobEvery]()
    every.append(JobEvery("prune", 10))
    every.append(JobEvery("alerts", 5))
    every.append(JobEvery("prune", 20))
    assert_equal(_listed(job_periods_of(every, False)), "alerts=5,request-expiry=15,prune=20")
    var huge = List[JobEvery]()
    huge.append(JobEvery("prune", UInt64.MAX))
    assert_equal(_listed(job_periods_of(huge, False)), "alerts=15,request-expiry=15,prune=9223372036854775807")
    assert_equal(_listed(job_periods(List[JobEvery]())), "request-expiry=15,prune=3600")
    assert_equal(_listed(job_periods(every)), "request-expiry=15,prune=20")


# ---- the claim ------------------------------------------------------------------------------------------------------------------------------------------


# Proves: of three coordinators claiming at once, in every one of twenty periods, each due job goes to exactly one of them, `last_instance` names the
# coordinator that got it, and the job `prune` (an hour) is claimed in the first round alone.
# Catches: two coordinators that both run a job in a period, a job no one gets, and a claim that does not say who holds it.
def test_three_sessions_claim_the_same_due_job_and_one_runs(server: TestServer) raises:
    var stores = _stores(server, "jobs_race", 3)
    var at = UnixClock.fixed(1000)
    var jobs = List[PgJobs[SettableClock]]()
    var ids = List[String]()
    for i in range(len(stores)):
        jobs.append(_jobs_of(server, "jobs_race", stores[i], _periods(), at))
        ids.append(stores[i].instance().id.copy())
    for round in range(20):
        at.set(1000 + UInt64(round) * 15)
        var claimed = _claim_together(jobs)
        var names = List[String]()
        names.append("alerts")
        names.append("request-expiry")
        for n in range(len(names)):
            var winners = _holders(claimed, names[n])
            assert_equal(len(winners), 1, "round " + String(round) + ", " + names[n] + ": " + _joined(claimed))
            assert_true(
                _row(server, "jobs_race", names[n]).endswith("|" + ids[winners[0]]),
                "round " + String(round) + ", " + names[n] + " names its claimer",
            )
        assert_equal(len(_holders(claimed, "prune")), 1 if round == 0 else 0, "round " + String(round))
    _stop(stores)


# Proves: with 1, 2 or 3 coordinators claiming, a job is claimed once at its due time, not again for the rest of its period (to its last second), and once
# again when the period has passed, the due time moving by the period from the claim.
# Catches: a claim that does not move the due time on, one that moves it by the wrong period, and a claim count that grows with the coordinators.
def test_a_periodic_job_runs_once_per_period_with_n_claimers(server: TestServer) raises:
    for n in range(1, 4):
        var db = "jobs_once_" + String(n)
        var stores = _stores(server, db, n)
        var at = UnixClock.fixed(5000)
        var jobs = List[PgJobs[SettableClock]]()
        for i in range(n):
            jobs.append(_jobs_of(server, db, stores[i], _one("alerts", 15), at))
        assert_equal(_claimed_count(_claim_together(jobs)), 1, String(n) + " claimers at t")
        assert_equal(String(_row(server, db, "alerts").split("|")[0]), "5015")
        var inside = List[UInt64]()
        inside.append(5001)
        inside.append(5014)
        for i in range(len(inside)):
            at.set(inside[i])
            assert_equal(_claimed_count(_claim_together(jobs)), 0, String(n) + " claimers at " + String(inside[i]))
        at.set(5015)
        assert_equal(_claimed_count(_claim_together(jobs)), 1, String(n) + " claimers at t+period")
        var last = _row(server, db, "alerts").split("|")
        assert_equal(String(last[0]), "5030")
        assert_equal(String(last[1]), "5015")
        _stop(stores)


# Proves: a claim whose job is never run (the claimer stopped) costs one run: the job is not due again for any claimer until one period later, and then any
# claimer gets it, and the row names that claimer.
# Catches: a claim held for good by a dead coordinator, and a job due again at once so that a lost claim is run twice.
def test_a_claimer_that_dies_loses_one_run_only(server: TestServer) raises:
    var stores = _stores(server, "jobs_death", 2)
    var at = UnixClock.fixed(100)
    var dying = _jobs_of(server, "jobs_death", stores[0], _periods(), at)
    var other = _jobs_of(server, "jobs_death", stores[1], _periods(), at)
    assert_equal(_claims(dying), "alerts,prune,request-expiry")
    stores[0].stop()
    at.set(114)
    assert_equal(_claims(other), "")
    at.set(115)
    assert_equal(_claims(other), "alerts,request-expiry")
    assert_true(_row(server, "jobs_death", "alerts").endswith("|" + stores[1].instance().id))
    stores[1].stop()


# Proves: seeding again keeps the due time of a job that has a row (a job claimed and not due is not made due by a coordinator that starts later), and makes a
# row, due at the second given and never run, for a job that has none; the rows made are counted.
# Catches: a start that makes every job due again and so runs it in every restart, and a new job that is never run.
def test_a_seed_keeps_the_due_time_of_a_job_that_has_a_row(server: TestServer) raises:
    var stores = _stores(server, "jobs_seed", 1)
    var at = UnixClock.fixed(1000)
    var jobs = _jobs_of(server, "jobs_seed", stores[0], _one("alerts", 15), at)
    assert_equal(_claims(jobs), "alerts")
    at.set(1001)
    jobs.seed()
    assert_equal(_row(server, "jobs_seed", "alerts"), "1015|1000|" + stores[0].instance().id)
    assert_equal(_claims(jobs), "")
    var two = List[JobPeriod]()
    two.append(JobPeriod("alerts", 15))
    two.append(JobPeriod("prune", 3600))
    var later = PgJobs[SettableClock](stores[0].copy(), two^).with_clock(UnixClock.fixed(2000))
    assert_equal(later.seed_made(), 1)
    assert_true(_row(server, "jobs_seed", "alerts").startswith("1015|1000|"))
    assert_equal(_row(server, "jobs_seed", "prune"), "2000|-|-")
    _stop(stores)


# Proves: a start seeds the rows by the database's own clock, each job is then due, and a claim on the database's clock (no clock given) gets all of them in name
# order.
# Catches: a start that leaves the rows for a first claim to make, and a claim that is judged by a clock the start did not use.
def test_a_start_seeds_by_the_database_clock_and_the_jobs_are_due(server: TestServer) raises:
    var stores = _stores(server, "jobs_start", 1)
    var jobs = PgJobs[SettableClock].start(stores[0], _periods())
    assert_equal(_column(server, "jobs_start", "SELECT name FROM periodic_jobs ORDER BY name"), "alerts,prune,request-expiry")
    assert_equal(_claims(jobs), "alerts,prune,request-expiry")
    _stop(stores)


# Proves: jobs that are due together are claimed together, in name order, each row naming the same claimer and second, and the due time moved by each job's own
# period.
# Catches: a claim that returns one job per tick, or an order that depends on the rows' storage.
def test_jobs_due_together_are_claimed_together_in_name_order(server: TestServer) raises:
    var stores = _stores(server, "jobs_together", 1)
    var jobs = _jobs_of(server, "jobs_together", stores[0], _periods(), UnixClock.fixed(7000))
    assert_equal(_claims(jobs), "alerts,prune,request-expiry")
    var id = stores[0].instance().id
    assert_equal(_row(server, "jobs_together", "alerts"), "7015|7000|" + id)
    assert_equal(_row(server, "jobs_together", "request-expiry"), "7015|7000|" + id)
    assert_equal(_row(server, "jobs_together", "prune"), "10600|7000|" + id)
    _stop(stores)


# Proves: a claimer claims only the jobs of its own list: a due job it does not name keeps its due time and has no claimer, for a coordinator that does name it.
# Catches: a claim that takes every due row and so loses the jobs a coordinator does not run.
def test_a_job_not_in_the_claimers_list_is_not_claimed(server: TestServer) raises:
    var stores = _stores(server, "jobs_list", 2)
    var at = UnixClock.fixed(300)
    var some = _jobs_of(server, "jobs_list", stores[1], _one("alerts", 15), at)
    var _all = _jobs_of(server, "jobs_list", stores[0], _periods(), at)
    assert_equal(_claims(some), "alerts")
    assert_equal(_row(server, "jobs_list", "prune"), "300|-|-")
    assert_equal(_row(server, "jobs_list", "request-expiry"), "300|-|-")
    _stop(stores)


# Proves: the job `xcode-feed` with a feed set is claimed by one of 1, 2 or 3 coordinators, is not due for the rest of its day, and is due again a day later.
# Catches: a feed read by every coordinator, and one that is read at every tick.
def test_the_xcode_feed_job_is_claimed_by_one_and_is_due_again_a_day_later(server: TestServer) raises:
    for n in range(1, 4):
        var db = "jobs_feed_" + String(n)
        var stores = _stores(server, db, n)
        var at = UnixClock.fixed(9000)
        var jobs = List[PgJobs[SettableClock]]()
        for i in range(n):
            jobs.append(_jobs_of(server, db, stores[i], job_periods_of(List[JobEvery](), True), at))
        var claimed = _claim_together(jobs)
        var winners = _holders(claimed, "xcode-feed")
        assert_equal(len(winners), 1, String(n) + " claimers at t: " + _joined(claimed))
        assert_equal(String(_row(server, db, "xcode-feed").split("|")[0]), "95400")
        assert_true(_row(server, db, "xcode-feed").endswith("|" + stores[winners[0]].instance().id))
        at.set(9000 + 86_399)
        assert_equal(len(_holders(_claim_together(jobs), "xcode-feed")), 0, String(n) + " claimers at t+86399")
        at.set(9000 + 86_400)
        assert_equal(len(_holders(_claim_together(jobs), "xcode-feed")), 1, String(n) + " claimers at t+86400")
        assert_equal(String(_row(server, db, "xcode-feed").split("|")[0]), "181800")
        _stop(stores)


# Proves: without a feed no row of the job `xcode-feed` is made or claimed.
# Catches: a feed job that is run with no URL to read.
def test_without_a_feed_no_xcode_feed_row_is_made_or_claimed(server: TestServer) raises:
    var stores = _stores(server, "jobs_nofeed", 1)
    var jobs = _jobs_of(server, "jobs_nofeed", stores[0], _periods(), UnixClock.fixed(500))
    assert_equal(_claims(jobs), "alerts,prune,request-expiry")
    assert_equal(_column(server, "jobs_nofeed", "SELECT name FROM periodic_jobs WHERE name = 'xcode-feed'"), "")
    _stop(stores)


# ---- prune ----------------------------------------------------------------------------------------------------------------------------------------------


def _order(server: TestServer, db: String, host: String, at: Int64) raises:
    server.execute(
        db,
        "INSERT INTO fleet_orders (host_id, service, target, at_unix, try) VALUES ('"
        + host
        + "', 'web', '1.0', "
        + String(at)
        + ", 1)",
    )


# Proves: the job `prune` deletes the instances unseen for a day (not the one seen exactly a day ago, and not the running instance's own row) and the orders aged
# out (`ORDER_AGE` or more since given, not one a second younger), counts each, keeps what is live, and deletes nothing on a second run.
# Catches: a prune that deletes a running instance or an order that still holds its slot, one that keeps what is past its deadline, and a boundary second judged
# the wrong way.
def test_prune_deletes_unseen_instances_and_aged_orders(server: TestServer) raises:
    var stores = _stores(server, "jobs_prune", 1)
    var now: Int64 = 10_000_000
    var jobs = _jobs_of(server, "jobs_prune", stores[0], _periods(), UnixClock.fixed(UInt64(now)))
    var seen = List[Int64]()
    seen.append(now - 86_400)
    seen.append(now - 86_401)
    seen.append(now)
    for i in range(len(seen)):
        server.execute(
            "jobs_prune",
            "INSERT INTO instances (id, started_unix, seen_unix, release, listen) VALUES ('00000000-0000-0000-0000-00000000000"
            + String(i + 1)
            + "', 0, "
            + String(seen[i])
            + ", 'r', 'l')",
        )
    _order(server, "jobs_prune", "young", now - 119)
    _order(server, "jobs_prune", "aged", now - 120)
    _order(server, "jobs_prune", "old", now - 5000)
    var pruned = jobs.prune()
    assert_equal(pruned, Pruned(1, 2))
    assert_equal(_column(server, "jobs_prune", "SELECT host_id FROM fleet_orders ORDER BY host_id"), "young")
    assert_equal(
        _column(server, "jobs_prune", "SELECT id::text FROM instances WHERE id::text LIKE '00000000%' ORDER BY id"),
        "00000000-0000-0000-0000-000000000001,00000000-0000-0000-0000-000000000003",
    )
    assert_equal(
        _column(
            server, "jobs_prune", "SELECT count(*)::text FROM instances WHERE id = '" + stores[0].instance().id + "'"
        ),
        "1",
    )
    assert_equal(jobs.prune(), Pruned(0, 0))
    _stop(stores)


# Proves: the job `prune` keeps the aged order of a host gone silent (its row of `fleet_hosts` seen `DOWN_AFTER` (45) or more ago, the boundary second included)
# and deletes the aged order of a host seen within it (a second inside the bound) and of a host with no row.
# Catches: a prune that frees the slot of a host that heard its order and went silent, or one that keeps for ever the order of a host that still beats.
def test_prune_keeps_the_aged_order_of_a_silent_host(server: TestServer) raises:
    var stores = _stores(server, "jobs_silent", 1)
    var now: Int64 = 10_000_000
    var jobs = _jobs_of(server, "jobs_silent", stores[0], _periods(), UnixClock.fixed(UInt64(now)))
    var hosts = List[String]()
    hosts.append("gone")
    hosts.append("long-gone")
    hosts.append("beating")
    var seen = List[Int64]()
    seen.append(now - 45)
    seen.append(now - 5000)
    seen.append(now - 44)
    for i in range(len(hosts)):
        server.execute(
            "jobs_silent",
            "INSERT INTO fleet_hosts (host_id, role, beat, seen_unix, sent_unix, instance) VALUES ('"
            + hosts[i]
            + "', 'daemon', '\\x7b7d', "
            + String(seen[i])
            + ", "
            + String(seen[i])
            + ", 'another')",
        )
    hosts.append("unheard")
    for i in range(len(hosts)):
        _order(server, "jobs_silent", hosts[i], now - 5000)
    var pruned = jobs.prune()
    assert_equal(pruned.fleet_orders, 2)
    assert_equal(_column(server, "jobs_silent", "SELECT host_id FROM fleet_orders ORDER BY host_id"), "gone,long-gone")
    _stop(stores)


# ---- a lost store ---------------------------------------------------------------------------------------------------------------------------------------


def _claim_fails(jobs: PgJobs[SettableClock]) -> String:
    try:
        _ = jobs.claim()
    except e:
        return e.why.copy()
    return String("claimed")


def _seed_fails(jobs: PgJobs[SettableClock]) -> String:
    try:
        jobs.seed()
    except e:
        return e.why.copy()
    return String("seeded")


def _prune_fails(jobs: PgJobs[SettableClock]) -> String:
    try:
        _ = jobs.prune()
    except e:
        return e.why.copy()
    return String("pruned")


# Proves: on a store that was stopped, `claim`, `seed` and `prune` each fail at once with the store's words ("the writing session stopped") and write nothing.
# Catches: a job that waits for a session that is gone, or that reports success with nothing written.
def test_a_lost_store_claims_seeds_and_prunes_nothing(server: TestServer) raises:
    var stores = _stores(server, "jobs_lost", 1)
    var jobs = _jobs_of(server, "jobs_lost", stores[0], _periods(), UnixClock.fixed(1))
    stores[0].stop()
    assert_equal(STOPPED_TEXT, "the writing session stopped")
    assert_equal(_claim_fails(jobs), String(STOPPED_TEXT))
    assert_equal(_seed_fails(jobs), String(STOPPED_TEXT))
    assert_equal(_prune_fails(jobs), String(STOPPED_TEXT))
    var started = False
    try:
        _ = PgJobs[SettableClock].start(stores[0], _periods())
        started = True
    except e:
        assert_equal(e.why, String(STOPPED_TEXT))
    assert_false(started)


# ---- the run of the jobs claimed ------------------------------------------------------------------------------------------------------------------------


struct _Count(Movable):
    var mutex: SpinMutex
    var n: Int

    def __init__(out self):
        self.mutex = SpinMutex()
        self.n = 0

    def raise_by_one(mut self):
        self.mutex.lock()
        self.n += 1
        self.mutex.unlock()

    def get(mut self) -> Int:
        self.mutex.lock()
        var n = self.n
        self.mutex.unlock()
        return n


struct _Expiry(RequestExpiry):
    """The program's request expiry of a test: counts how often it is asked."""

    var count: ArcPointer[_Count]

    def __init__(out self, count: ArcPointer[_Count]):
        self.count = count.copy()

    def expire_requests(self):
        self.count[].raise_by_one()


# Proves: one tick claims what is due and runs it: with enrollment on, `request-expiry` asks the program to expire the requests (once), and `prune` deletes the
# rows it reads; the names run are returned; a second tick in the same second claims and runs nothing; a tick a period on asks again for `request-expiry`
# only; with enrollment off the job is claimed and asks for nothing.
# Catches: a request expiry run twice in a period, one run when enrollment is off, and a prune that is claimed and not run.
def test_run_claimed_runs_the_jobs_it_claimed_and_no_others(server: TestServer) raises:
    var stores = _stores(server, "jobs_run", 1)
    var now: Int64 = 5_000_000
    var at = UnixClock.fixed(UInt64(now))
    var jobs = _jobs_of(server, "jobs_run", stores[0], job_periods(List[JobEvery]()), at)
    server.execute(
        "jobs_run",
        "INSERT INTO instances (id, started_unix, seen_unix, release, listen) VALUES ('00000000-0000-0000-0000-000000000002', 0, "
        + String(now - 86_401)
        + ", 'r', 'l')",
    )
    var count = ArcPointer[_Count](_Count())
    var expiry = _Expiry(count)
    assert_equal(_joined(run_claimed(jobs, expiry, True)), "prune,request-expiry")
    assert_equal(count[].get(), 1)
    assert_equal(_column(server, "jobs_run", "SELECT count(*)::text FROM instances WHERE id::text LIKE '00000000%'"), "0")
    assert_equal(_joined(run_claimed(jobs, expiry, True)), "")
    assert_equal(count[].get(), 1)
    at.set(UInt64(now) + 15)
    assert_equal(_joined(run_claimed(jobs, expiry, True)), "request-expiry")
    assert_equal(count[].get(), 2)
    at.set(UInt64(now) + 30)
    assert_equal(_joined(run_claimed(jobs, expiry, False)), "request-expiry")
    assert_equal(count[].get(), 2)
    _stop(stores)


# Proves: a tick on a lost store claims nothing, runs nothing and does not raise (it is logged), so the thread of the jobs goes on ticking.
# Catches: a tick that raises on a failed claim and ends the jobs thread, and one that runs a job it did not claim.
def test_run_claimed_on_a_lost_store_runs_nothing_and_does_not_raise(server: TestServer) raises:
    var stores = _stores(server, "jobs_run_lost", 1)
    var jobs = _jobs_of(server, "jobs_run_lost", stores[0], job_periods(List[JobEvery]()), UnixClock.fixed(10))
    stores[0].stop()
    var count = ArcPointer[_Count](_Count())
    assert_equal(_joined(run_claimed(jobs, _Expiry(count), True)), "")
    assert_equal(count[].get(), 0)


def main() raises:
    test_job_every_reads_a_job_and_its_period()
    test_job_every_refuses_what_is_not_a_job_and_a_period_in_the_rust_words()
    test_the_periods_are_the_defaults_the_last_job_every_of_a_name_and_the_jobs_of_the_build()
    var server = TestServer.start()
    _template(server)
    test_three_sessions_claim_the_same_due_job_and_one_runs(server)
    test_a_periodic_job_runs_once_per_period_with_n_claimers(server)
    test_a_claimer_that_dies_loses_one_run_only(server)
    test_a_seed_keeps_the_due_time_of_a_job_that_has_a_row(server)
    test_a_start_seeds_by_the_database_clock_and_the_jobs_are_due(server)
    test_jobs_due_together_are_claimed_together_in_name_order(server)
    test_a_job_not_in_the_claimers_list_is_not_claimed(server)
    test_the_xcode_feed_job_is_claimed_by_one_and_is_due_again_a_day_later(server)
    test_without_a_feed_no_xcode_feed_row_is_made_or_claimed(server)
    test_prune_deletes_unseen_instances_and_aged_orders(server)
    test_prune_keeps_the_aged_order_of_a_silent_host(server)
    test_a_lost_store_claims_seeds_and_prunes_nothing(server)
    test_run_claimed_runs_the_jobs_it_claimed_and_no_others(server)
    test_run_claimed_on_a_lost_store_runs_nothing_and_does_not_raise(server)
    server.stop()
