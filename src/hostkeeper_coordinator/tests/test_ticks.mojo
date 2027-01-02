# =============================================================================
# test_ticks.mojo -- the timer of the periodic threads: a tick at once or swallowed, then one a period later until the stop, and the reload tick's order.
# =============================================================================
#
# The port of the tests of the three tokio tickers of crates/hostkeeper-coordinator (`claim_every` of jobs.rs, `reload_every` of listen.rs, the instance beat of
# store/postgres/instance.rs), which drove `tokio::time::interval` with `MissedTickBehavior::Delay`: the first tick at once (the reload's swallowed), each later one a
# period after the one before, and no tick once the stop is given.
#
# Differences from the Rust tests, stated:
#   * No test waits for a time. `Every.step` is driven in place on the test's thread over komira's `ManualClock`: the body of the tick moves the clock (and requests the
#     stop after some number of ticks), so each wait ends at once by a reading of the clock, and what a test asserts is the reading each tick was made at.
#   * The one test that runs `Every` on a thread (`NamedThread`) and the one that starts the three threads wait by a count of looks for a counter a tick raises, and end
#     the threads by the stop; neither asserts a time.
#   * The tick of the instance beat over a database is in test_store_lane.mojo, and the tick of the jobs in test_jobs.mojo (each needs PostgreSQL).
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from std.time import sleep

from atomic_alias import AtomicI64
from async_rt.runtime.named_thread import NamedThread
from clock import ManualClock, MonotonicClock
from sync import SpinMutex

from hostkeeper_coordinator_api.reload import ReloadReport
from hostkeeper_coordinator_api.tls_source import Outcome, TlsSource
from hostkeeper_coordinator_groups.prerequisites import Reload as PrerequisitesReload

from hostkeeper_coordinator.ticks import (
    Every,
    NoRenewal,
    Reload,
    ReloadTarget,
    Schedule,
    ServerRenewal,
    Stop,
    Tick,
    secs_ns,
    start_ticks,
)

# The bounds of the waits of the threaded tests: a count of looks and the pause between two of them.
comptime _TRIES = 60000
comptime _NAP = 0.002

comptime _EVERY: UInt64 = 1000
"""The period the in-place tests tick at, in nanoseconds of the manual clock."""


struct _Log(Movable):
    """What the ticks of a test write down: a line and the reading of the clock it was made at, in order, under a lock."""

    var mutex: SpinMutex
    var lines: List[String]
    var times: List[UInt64]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.lines = List[String]()
        self.times = List[UInt64]()

    def add(mut self, line: String, at: UInt64):
        self.mutex.lock()
        self.lines.append(line.copy())
        self.times.append(at)
        self.mutex.unlock()

    def count(mut self) -> Int:
        self.mutex.lock()
        var n = len(self.lines)
        self.mutex.unlock()
        return n

    def joined(mut self) -> String:
        self.mutex.lock()
        var out = String()
        for i in range(len(self.lines)):
            if i > 0:
                out += ","
            out += self.lines[i]
        self.mutex.unlock()
        return out^

    def time_at(mut self, i: Int) -> UInt64:
        self.mutex.lock()
        var at = self.times[i]
        self.mutex.unlock()
        return at


struct _Script(Tick):
    """A tick that notes the reading of the clock it was made at, requests the stop once `stop_after` ticks were made (0: never), and moves the clock on."""

    var log: ArcPointer[_Log]
    var clock: ManualClock
    var stop: Stop
    var advance_ns: UInt64
    var stop_after: Int

    def __init__(out self, log: ArcPointer[_Log], clock: ManualClock, stop: Stop, advance_ns: UInt64, stop_after: Int):
        self.log = log.copy()
        self.clock = clock.copy()
        self.stop = stop.copy()
        self.advance_ns = advance_ns
        self.stop_after = stop_after

    def tick(mut self):
        self.log[].add("tick", self.clock.now_ns())
        if self.stop_after > 0 and self.log[].count() >= self.stop_after:
            self.stop.request()
        self.clock.advance_ns(self.advance_ns)


def _scripted(
    log: ArcPointer[_Log], clock: ManualClock, stop: Stop, advance_ns: UInt64, stop_after: Int, first_at_once: Bool
) -> Every[_Script, ManualClock]:
    """The timer of `_EVERY` over a script that moves `clock` by `advance_ns` at each tick."""
    return Every[_Script, ManualClock](
        _Script(log, clock, stop, advance_ns, stop_after), clock.copy(), stop, _EVERY, first_at_once
    )


# Proves: the first tick is made at once, at the reading of the clock the timer was made at, and each later one a period after the one before: a body that lets
# exactly a period pass sees the readings 5000, 6000 and 7000 for a timer of 1000 made at 5000; the run ends after the third, which asked for the stop.
# Catches: a first tick that waits a period, and a period counted from the start instead of from the last tick.
def test_the_first_tick_is_made_at_once_and_each_later_one_a_period_after_the_one_before() raises:
    var clock = ManualClock(5000)
    var stop = Stop()
    var log = ArcPointer[_Log](_Log())
    var every = _scripted(log, clock, stop, _EVERY, 3, True)
    every.run()
    assert_equal(log[].count(), 3)
    assert_equal(log[].time_at(0), 5000)
    assert_equal(log[].time_at(1), 6000)
    assert_equal(log[].time_at(2), 7000)


# Proves: a timer whose first tick is swallowed makes that tick at once and runs no body; the body first runs a period later (at the reading 1000 for a period of
# 1000 made at 0), and then every period.
# Catches: a reload that looks at the files at its start, which the start has just read.
def test_a_swallowed_first_tick_runs_no_body_and_the_next_runs_a_period_later() raises:
    var clock = ManualClock(0)
    var stop = Stop()
    var log = ArcPointer[_Log](_Log())
    var every = _scripted(log, clock, stop, 0, 0, False)
    assert_true(every.step())
    assert_equal(log[].count(), 0)
    assert_equal(every.due_ns(), _EVERY)
    clock.advance_ns(_EVERY)
    assert_true(every.step())
    assert_equal(log[].count(), 1)
    assert_equal(log[].time_at(0), _EVERY)
    assert_equal(every.due_ns(), 2 * _EVERY)


# Proves: a tick that comes late (the body ran two and a half periods) is followed by the next one at once, and the tick after that a period after it was
# made: `Delay`, where the missed ticks are not made up for. The readings are 0, 2500 and 5000, and the next tick is due a period after the last, 6000.
# Catches: a timer that makes the missed ticks in a burst, or keeps its old grid.
def test_a_tick_that_comes_late_is_not_made_up_for() raises:
    var clock = ManualClock(0)
    var stop = Stop()
    var log = ArcPointer[_Log](_Log())
    var every = _scripted(log, clock, stop, 2500, 3, True)
    every.run()
    assert_equal(log[].count(), 3)
    assert_equal(log[].time_at(0), 0)
    assert_equal(log[].time_at(1), 2500)
    assert_equal(log[].time_at(2), 5000)
    assert_equal(every.due_ns(), 6000)


# Proves: the schedule puts the next tick a period after the time the tick was made at (not after the time it was due): made at 2500 when due at 1000, the
# next is due at 3500; and only the first tick of a schedule that swallows it is swallowed.
# Catches: a next tick counted from the due time, which makes a burst of the ticks that were missed.
def test_the_schedule_sets_the_next_tick_a_period_after_the_one_made() raises:
    var at_once = Schedule(0, _EVERY, True)
    assert_equal(at_once.due_ns(), 0)
    assert_true(at_once.fired(0))
    assert_equal(at_once.due_ns(), _EVERY)
    assert_true(at_once.fired(2500))
    assert_equal(at_once.due_ns(), 3500)
    var swallowing = Schedule(10, _EVERY, False)
    assert_false(swallowing.fired(10))
    assert_equal(swallowing.due_ns(), 10 + _EVERY)
    assert_true(swallowing.fired(10 + _EVERY))
    assert_equal(swallowing.due_ns(), 10 + 2 * _EVERY)
    var saturated = Schedule(UInt64.MAX - 5, _EVERY, True)
    assert_true(saturated.fired(UInt64.MAX - 5))
    assert_equal(saturated.due_ns(), UInt64.MAX)
    var never_zero = Schedule(0, 0, True)
    assert_equal(never_zero.every_ns, 1)


# Proves: a stop requested before the run ends it with no tick made, at the first step and at every one after it.
# Catches: a thread that makes its first tick after it was told to stop.
def test_a_stop_requested_before_the_run_makes_no_tick() raises:
    var clock = ManualClock(0)
    var stop = Stop()
    var log = ArcPointer[_Log](_Log())
    var every = _scripted(log, clock, stop, _EVERY, 0, True)
    stop.request()
    assert_false(every.step())
    every.run()
    assert_false(every.step())
    assert_equal(log[].count(), 0)


# Proves: a tick that requests the stop ends the run right after it: no tick is made past the one that asked, though the clock has already passed the next due time.
# Catches: a timer that makes one more tick after the stop.
def test_a_stop_requested_by_a_tick_ends_the_run_after_that_tick() raises:
    var clock = ManualClock(0)
    var stop = Stop()
    var log = ArcPointer[_Log](_Log())
    var every = _scripted(log, clock, stop, 10 * _EVERY, 2, True)
    every.run()
    assert_equal(log[].count(), 2)
    assert_true(stop.requested())


# Proves: every copy of a stop is the one stop; a wait whose time has come ends false at once, with no stop requested, and one that meets a stop ends true at once,
# though the time is far off; `secs_ns` is seconds in nanoseconds and saturates.
# Catches: a stop that is not shared between the threads that hold it, and a wait that blocks past its time or past the stop.
def test_a_stop_is_shared_by_its_copies_and_a_wait_ends_at_the_time_or_the_stop() raises:
    var clock = ManualClock(100)
    var stop = Stop()
    var copy = stop.copy()
    assert_false(stop.requested())
    assert_false(stop.wait_until(clock, 100))
    assert_false(stop.wait_until(clock, 50))
    copy.request()
    assert_true(stop.requested())
    assert_true(stop.wait_until(clock, UInt64.MAX))
    copy.request()
    assert_true(stop.requested())
    assert_equal(secs_ns(5), 5_000_000_000)
    assert_equal(secs_ns(0), 0)
    assert_equal(secs_ns(UInt64.MAX), UInt64.MAX)


struct _Counting(Tick):
    """A tick that counts itself."""

    var log: ArcPointer[_Log]
    var name: String

    def __init__(out self, log: ArcPointer[_Log], name: String):
        self.log = log.copy()
        self.name = name.copy()

    def tick(mut self):
        self.log[].add(self.name, 0)


struct _CountCell(Movable):
    var n: AtomicI64

    def __init__(out self):
        self.n = AtomicI64(Int64(0))


struct _Counted(Tick):
    """A tick on a thread that counts itself in an atomic word the test reads from its own thread."""

    var cell: ArcPointer[_CountCell]

    def __init__(out self, cell: ArcPointer[_CountCell]):
        self.cell = cell.copy()

    def tick(mut self):
        _ = self.cell[].n.fetch_add(Int64(1))


def _count(cell: ArcPointer[_CountCell]) -> Int64:
    return cell[].n.load()


def _counted_at_least(cell: ArcPointer[_CountCell], want: Int64) -> Bool:
    """Looks until the count is at least `want`: true, or false after a bound of looks."""
    for _ in range(_TRIES):
        if _count(cell) >= want:
            return True
        sleep(_NAP)
    return False


# Proves: `Every` run on a `NamedThread` over the machine's clock makes its first tick at once and ends when the stop is requested, the thread joined (that no
# tick comes before its period is held on the manual clock, above).
# Catches: a timer thread that does not tick at its start, and one that does not end at the stop.
def test_a_timer_on_a_thread_ticks_at_once_and_ends_at_the_stop() raises:
    var stop = Stop()
    var beats = ArcPointer[_CountCell](_CountCell())
    var every = Every[_Counted, MonotonicClock](_Counted(beats), MonotonicClock(), stop, secs_ns(3600), True)
    var thread = NamedThread[Every[_Counted, MonotonicClock]](String("hk-test-tick"), every^)
    var ticked = _counted_at_least(beats, 1)
    stop.request()
    _ = thread.join()
    assert_true(ticked, "the first tick")
    assert_true(_count(beats) >= 1)


# Proves: `start_ticks` starts the three threads: the instance beat and the jobs tick once at once, the reload does not (its first tick is swallowed), each on its
# own thread, and `finish` stops and joins all three.
# Catches: a thread that is not started, a reload that runs at the start, a finish that leaves a thread running.
def test_start_ticks_starts_the_three_threads_and_finish_ends_them() raises:
    var stop = Stop()
    var beats = ArcPointer[_CountCell](_CountCell())
    var reloads = ArcPointer[_CountCell](_CountCell())
    var claims = ArcPointer[_CountCell](_CountCell())
    var threads = start_ticks(
        stop,
        _Counted(beats),
        secs_ns(3600),
        _Counted(reloads),
        secs_ns(3600),
        _Counted(claims),
        secs_ns(3600),
        MonotonicClock(),
    )
    var beat = _counted_at_least(beats, 1)
    var claimed = _counted_at_least(claims, 1)
    threads.finish()
    assert_true(stop.requested())
    assert_true(beat, "the instance beat's first tick")
    assert_true(claimed, "the jobs' first tick")
    assert_equal(_count(reloads), 0, "the reload's first tick is swallowed")


struct _Target(ReloadTarget):
    """The target of the reload tick: writes down each look it is asked for."""

    var log: ArcPointer[_Log]

    def __init__(out self, log: ArcPointer[_Log]):
        self.log = log.copy()

    def reload(self, mut sources: List[TlsSource]) -> ReloadReport:
        self.log[].add("reload", 0)
        return ReloadReport(PrerequisitesReload.UNCHANGED, PrerequisitesReload.UNCHANGED, List[Outcome]())

    def reload_prerequisites(self):
        self.log[].add("prerequisites", 0)

    def look_at_initial_admin(self):
        self.log[].add("initial_admin", 0)


struct _Renewal(ServerRenewal):
    """The enrollment's server certificate: writes down its renewal."""

    var log: ArcPointer[_Log]

    def __init__(out self, log: ArcPointer[_Log]):
        self.log = log.copy()

    def renew_server(mut self):
        self.log[].add("renew", 0)


# Proves: one tick of the reload looks at the enrollment's server certificate first, then the TLS sources, the tokens, the keys and the console files, then the host
# prerequisites, then the initial-admin file, and a second tick does the same again; without enrollment (`NoRenewal`) the tick has no renewal in it.
# Catches: a renewed certificate that is served only a tick late, a look that is left out of the tick, and a renewal that runs without enrollment.
def test_the_reload_tick_looks_in_order_each_time() raises:
    var log = ArcPointer[_Log](_Log())
    var enrolled = Reload[_Target, _Renewal](_Target(log), List[TlsSource](), _Renewal(log))
    enrolled.tick()
    enrolled.tick()
    assert_equal(
        log[].joined(),
        "renew,reload,prerequisites,initial_admin,renew,reload,prerequisites,initial_admin",
    )
    var bare_log = ArcPointer[_Log](_Log())
    var bare = Reload[_Target, NoRenewal](_Target(bare_log), List[TlsSource](), NoRenewal())
    bare.tick()
    assert_equal(bare_log[].joined(), "reload,prerequisites,initial_admin")


# Proves: the reload on its timer swallows its first tick (no look at the start) and looks on the tick a period later.
# Catches: the reload tick run at once, or never.
def test_the_reload_timer_looks_first_a_period_after_its_start() raises:
    var clock = ManualClock(0)
    var stop = Stop()
    var log = ArcPointer[_Log](_Log())
    var every = Every[Reload[_Target, NoRenewal], ManualClock](
        Reload[_Target, NoRenewal](_Target(log), List[TlsSource](), NoRenewal()), clock.copy(), stop, _EVERY, False
    )
    assert_true(every.step())
    assert_equal(log[].count(), 0)
    clock.advance_ns(_EVERY)
    assert_true(every.step())
    assert_equal(log[].joined(), "reload,prerequisites,initial_admin")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
