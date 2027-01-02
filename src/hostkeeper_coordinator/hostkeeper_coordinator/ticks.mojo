# =============================================================================
# ticks.mojo -- the stop, the timer of the three periodic threads, and the instance beat, the reload and the periodic jobs they run.
# =============================================================================
#
# The port of the three tokio tickers of crates/hostkeeper-coordinator: the instance beat (`instance::beat_every` of store/postgres/instance.rs), the reload
# (`reload_every` of listen.rs) and the claiming of the periodic jobs (`claim_every` of jobs.rs), which each ran `tokio::time::interval` with
# `MissedTickBehavior::Delay`. Here each is one `Every`, the body of a `NamedThread` of the lane that runs it (`hk-instance`, `hk-reload`, `hk-jobs`: one thread
# each, docs/design/mojo-hostkeeper.md section 3.2), which runs a `Tick` at once and then every `every_ns` of its clock until the `Stop`.
#
#   Stop          the shared stop: a flag and a signal, `request` for every copy; a wait that ends at it (`wait_until`).
#   Schedule      when the next tick is due: the Delay rule, a tick that is late is not made up for, the next one is a period after it was made.
#   Every         the timer: `step` waits for the next tick and runs it, `run` steps until the stop. `first_at_once` false swallows the first tick (the reload's).
#   InstanceBeat  the tick that upserts this instance's row of `instances`.
#   Reload        the tick that looks at the files again: the enrollment's server certificate, each TLS source, the tokens, the operator keys, the console files,
#                 the host prerequisites and the initial-admin file.
#   Jobs          the tick that claims the periodic jobs and runs the ones this instance got (jobs.mojo).
#   start_ticks   makes the three threads and keeps their handles; `TickThreads.finish` stops and joins them.
#
# Differences from the Rust, stated:
#   * A tick is a `Tick` struct on a thread of its own, where Rust awaited it on the runtime; a tick that is late (its body ran over the period) is followed by
#     the next one at once, and the one after it a period later, which is what `Delay` does.
#   * The initial-admin look is part of the reload tick (Rust ran `watch_every` as a ticker of its own at the same interval, `parts.reload`, with its first look
#     left to the start); the two looks are in one thread, one after the other, and the first tick of the thread is swallowed as the Rust `reload_every`'s is.
#   * The enrollment's server certificate is looked at FIRST in the tick, before the TLS sources are, as the Rust `reload_all` does it: a certificate renewed in
#     this tick is then the one the source reads in the same tick. It is the `ServerRenewal` of the tick (`NoRenewal` without enrollment); the request expiry of the
#     Rust tick is the claimed job `request-expiry` here, as the Rust does over a database (jobs.mojo).
#   * `Reload` is generic over a `ReloadTarget`, and `Jobs` over `RequestExpiry` (jobs.mojo), so that a test drives them with a fake; `SharedApi` (shared_api.mojo)
#     is the target in the program (it must name `ReloadTarget` and `RequestExpiry` among its traits).
#   * The stop ends a wait within `LOOK_NS` at most: the three threads wait on one signal, which wakes one of them at once; the others look again at their next slice.
# =============================================================================

from std.memory import ArcPointer

from async_rt.runtime.named_thread import NamedThread, ThreadBody
from atomic_alias import AtomicI64
from clock import Clock
from log import ArgStr, Field, debug
from sync import Condvar

from hostkeeper_coordinator_api.reload import ReloadReport
from hostkeeper_coordinator_api.tls_source import TlsSource
from hostkeeper_coordinator_store.postgres import Postgres
from hostkeeper_oidc.spent import Clock as SpentClock

from hostkeeper_coordinator.jobs import PgJobs, RequestExpiry, run_claimed

comptime _MODULE = "hostkeeper_coordinator.ticks"

comptime LOOK_NS: UInt64 = 100_000_000
"""The longest a wait of a tick's thread goes without looking at the stop again: 100 ms."""

comptime INSTANCE_THREAD: StaticString = "hk-instance"
"""The name of the instance beat's thread."""
comptime RELOAD_THREAD: StaticString = "hk-reload"
"""The name of the reload thread."""
comptime JOBS_THREAD: StaticString = "hk-jobs"
"""The name of the periodic jobs' thread."""

comptime NS_PER_SEC: UInt64 = 1_000_000_000
"""Nanoseconds in a second, for the flags that count seconds."""


def _saturating_add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, or the greatest `UInt64` where the sum would wrap."""
    if b > UInt64.MAX - a:
        return UInt64.MAX
    return a + b


def secs_ns(secs: UInt64) -> UInt64:
    """`secs` seconds in nanoseconds, the greatest `UInt64` where they do not fit."""
    if secs > UInt64.MAX // NS_PER_SEC:
        return UInt64.MAX
    return secs * NS_PER_SEC


# =============================================================================
# The stop.
# =============================================================================


struct _StopCell(Movable):
    var flag: AtomicI64
    var signal: Condvar

    def __init__(out self):
        self.flag = AtomicI64(Int64(0))
        self.signal = Condvar()


struct Stop(Copyable, Movable):
    """The stop of the periodic threads: every copy of the handle is the one stop."""

    var _cell: ArcPointer[_StopCell]

    def __init__(out self):
        """A stop that is not requested."""
        self._cell = ArcPointer[_StopCell](_StopCell())

    def request(self):
        """Requests the stop, for every copy of the handle, and wakes a thread that waits; a second request changes nothing."""
        _ = self._cell[].flag.fetch_add(Int64(1))
        self._cell[].signal.notify()

    def requested(self) -> Bool:
        """Whether the stop is requested."""
        return self._cell[].flag.load() != Int64(0)

    def wait_until[C: Clock](self, clock: C, deadline_ns: UInt64) -> Bool:
        """Waits until `clock` reads `deadline_ns` or the stop is requested: True when the stop is requested (at once, when
        it already was), False when the time came. A wait looks at the stop again at least every `LOOK_NS`."""
        while True:
            if self.requested():
                return True
            var now = clock.now_ns()
            if now >= deadline_ns:
                return False
            var limit = _saturating_add(now, LOOK_NS)
            if limit > deadline_ns:
                limit = deadline_ns
            _ = self._cell[].signal.wait_until(clock, limit)


# =============================================================================
# The timer.
# =============================================================================


trait Tick(Movable, Deinitable):
    """What a periodic thread does at each of its ticks."""

    def tick(mut self):
        """Runs one tick. It does not raise: a tick that fails says so itself and the next one tries again."""
        ...


struct Schedule(Copyable, Movable):
    """When the next tick of a timer is due: `tokio::time::interval` with `MissedTickBehavior::Delay`. The first tick is due at the start; each tick
    sets the next a period after the time it was made at, so a tick that came late is not made up for by ticks in a burst."""

    var every_ns: UInt64
    """The period, at least 1 ns."""
    var _due: UInt64
    var _swallow: Bool

    def __init__(out self, start_ns: UInt64, every_ns: UInt64, first_at_once: Bool):
        """A schedule whose first tick is due at `start_ns`; with `first_at_once` false that tick is made and swallowed (its body does not run)."""
        self.every_ns = every_ns if every_ns > 0 else UInt64(1)
        self._due = start_ns
        self._swallow = not first_at_once

    def due_ns(self) -> UInt64:
        """The time the next tick is due."""
        return self._due

    def fired(mut self, now_ns: UInt64) -> Bool:
        """The tick is made at `now_ns`: the next is due a period later. True when its body is to run, false for the swallowed first tick."""
        self._due = _saturating_add(now_ns, self.every_ns)
        if self._swallow:
            self._swallow = False
            return False
        return True


struct Every[T: Tick, C: Clock & Copyable](ThreadBody):
    """A `Tick` run at once, then every period of its clock, until the stop: the body of a periodic thread."""

    var _body: Self.T
    var _clock: Self.C
    var _stop: Stop
    var _schedule: Schedule

    def __init__(out self, var body: Self.T, var clock: Self.C, stop: Stop, every_ns: UInt64, first_at_once: Bool):
        """`body` ticking every `every_ns` nanoseconds of `clock` from now, its first tick now (`first_at_once`) or swallowed (the reload's)."""
        self._schedule = Schedule(clock.now_ns(), every_ns, first_at_once)
        self._body = body^
        self._clock = clock^
        self._stop = stop.copy()

    def due_ns(self) -> UInt64:
        """The time the next tick is due."""
        return self._schedule.due_ns()

    def step(mut self) -> Bool:
        """Waits for the next tick and makes it: its body runs, unless it is the swallowed first. False, with no tick made, when the stop is requested
        before the tick is due or while it is waited for."""
        if self._stop.wait_until(self._clock, self._schedule.due_ns()):
            return False
        if self._schedule.fired(self._clock.now_ns()):
            self._body.tick()
        return True

    def run(mut self) raises:
        while self.step():
            pass


# =============================================================================
# The three ticks.
# =============================================================================


struct InstanceBeat[C: SpentClock & Copyable](Tick):
    """The instance beat: this instance's row of `instances` upserted (`Postgres.beat_instance`). A beat that is not written is the store's own alert
    (a lost session) and the next beat writes the row, so a failure is not raised (the Rust `let _ = beat(..)`)."""

    var _store: Postgres[Self.C]

    def __init__(out self, store: Postgres[Self.C]):
        self._store = store.copy()

    def tick(mut self):
        try:
            self._store.beat_instance()
        except why:
            debug["the instance's row was not beaten", _MODULE](Field("why", ArgStr(String(why))))


trait ReloadTarget(Movable, Deinitable):
    """What the reload tick looks at through the shared api (`SharedApi`): each look takes the api's lock for its own duration."""

    def reload(self, mut sources: List[TlsSource]) -> ReloadReport:
        """Looks at each TLS source, the tokens file, the operator keys file and the console files (`reload_all`)."""
        ...

    def reload_prerequisites(self):
        """Looks at the host prerequisites file."""
        ...

    def look_at_initial_admin(self):
        """Looks at the initial-admin file (a look that fails is logged by it, and the next tick tries again)."""
        ...


trait ServerRenewal(Movable, Deinitable):
    """What the reload tick does before it looks at the TLS sources: renews the enrollment's own server certificate when it is due (the file the
    heartbeat source then reads). A failure is logged by it."""

    def renew_server(mut self):
        ...


struct NoRenewal(ServerRenewal):
    """No enrollment: there is no server certificate to renew."""

    def __init__(out self):
        pass

    def renew_server(mut self):
        pass


struct Reload[T: ReloadTarget, R: ServerRenewal](Tick):
    """The reload tick: the enrollment's server certificate, then each TLS source, the tokens, the operator keys and the console files, then the host
    prerequisites and the initial-admin file."""

    var _target: Self.T
    var _sources: List[TlsSource]
    var _renewal: Self.R

    def __init__(out self, var target: Self.T, var sources: List[TlsSource], var renewal: Self.R):
        self._target = target^
        self._sources = sources^
        self._renewal = renewal^

    def tick(mut self):
        self._renewal.renew_server()
        _ = self._target.reload(self._sources)
        self._target.reload_prerequisites()
        self._target.look_at_initial_admin()


struct Jobs[C: SpentClock & Copyable, E: RequestExpiry](Tick):
    """The claim of the periodic jobs: the jobs that are due are claimed for this instance and run (`run_claimed`); none of it raises."""

    var _jobs: PgJobs[Self.C]
    var _expiry: Self.E
    var _enrolled: Bool

    def __init__(out self, var jobs: PgJobs[Self.C], var expiry: Self.E, enrolled: Bool):
        """The jobs of `jobs`; `expiry` is asked to expire the enrollment requests when the job `request-expiry` is claimed and `enrolled` (enrollment is on)."""
        self._jobs = jobs^
        self._expiry = expiry^
        self._enrolled = enrolled

    def tick(mut self):
        _ = run_claimed(self._jobs, self._expiry, self._enrolled)


# =============================================================================
# The threads.
# =============================================================================


struct TickThreads[A: Tick, B: Tick, J: Tick, C: Clock & Copyable](Movable):
    """The three periodic threads, and the stop that ends them."""

    var stop: Stop
    var _instance: NamedThread[Every[Self.A, Self.C]]
    var _reload: NamedThread[Every[Self.B, Self.C]]
    var _jobs: NamedThread[Every[Self.J, Self.C]]

    def __init__(
        out self,
        var stop: Stop,
        var instance: NamedThread[Every[Self.A, Self.C]],
        var reload: NamedThread[Every[Self.B, Self.C]],
        var jobs: NamedThread[Every[Self.J, Self.C]],
    ):
        self.stop = stop^
        self._instance = instance^
        self._reload = reload^
        self._jobs = jobs^

    def finish(mut self):
        """Requests the stop and waits for each thread to end."""
        self.stop.request()
        try:
            _ = self._instance.join()
        except:
            pass
        try:
            _ = self._reload.join()
        except:
            pass
        try:
            _ = self._jobs.join()
        except:
            pass


def start_ticks[
    A: Tick, B: Tick, J: Tick, C: Clock & Copyable
](
    stop: Stop,
    var beat: A,
    beat_every_ns: UInt64,
    var reload: B,
    reload_every_ns: UInt64,
    var jobs: J,
    jobs_every_ns: UInt64,
    clock: C,
) raises -> TickThreads[A, B, J, C]:
    """Makes the three threads, `hk-instance` running `beat` every `beat_every_ns`, `hk-reload` running `reload` every `reload_every_ns` (its first tick
    swallowed) and `hk-jobs` running `jobs` every `jobs_every_ns`, each on a copy of `clock` and the stop `stop`. Raises when a thread cannot be started; the
    threads already started are then told to stop."""
    var instance = NamedThread[Every[A, C]](
        String(INSTANCE_THREAD), Every[A, C](beat^, clock.copy(), stop, beat_every_ns, True)
    )
    var reloading: NamedThread[Every[B, C]]
    try:
        reloading = NamedThread[Every[B, C]](
            String(RELOAD_THREAD), Every[B, C](reload^, clock.copy(), stop, reload_every_ns, False)
        )
    except why:
        stop.request()
        raise why^
    var claiming: NamedThread[Every[J, C]]
    try:
        claiming = NamedThread[Every[J, C]](
            String(JOBS_THREAD), Every[J, C](jobs^, clock.copy(), stop, jobs_every_ns, True)
        )
    except why:
        stop.request()
        raise why^
    return TickThreads[A, B, J, C](stop.copy(), instance^, reloading^, claiming^)
