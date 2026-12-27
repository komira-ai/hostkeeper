# =============================================================================
# test_deadman.mojo -- the dead-man: a step past its bound is stopped by the daemon
# itself.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/deadman.rs. Ported: the_armed_step_is_stopped_at_its_second_and_once,
# a_stop_that_failed_is_tried_again, the_thread_stops_the_step_on_its_own (on the test's own thread: `run` needs no thread of
# its own, the launcher's `stop` ends the loop through the flag), a_stop_does_not_disarm_the_step_armed_while_it_ran,
# a_failed_stop_is_reported_when_the_step_is_disarmed, the_error_of_a_stop_outlives_the_ticks_after_it and
# a_stop_under_way_when_the_step_ends_is_waited_for (on three threads of komira's `fork_join`).
#
# Not ported here: a_verify_past_the_window_is_stopped_and_the_update_rolls_back and a_step_past_its_own_bound_is_stopped.
# They run the runner (`Rig`) with the dead-man beside it, and the runner is a module of its own: they are ported in
# test_runner_record.mojo.
#
# New in the Mojo port: the arming that replaces the one before, the flag set before `run` starts, the watch's first reads,
# and `yield_now`. No test here waits for a time: the two-thread test waits on the other threads' progress, which it reads
# from atomics, and yields between two looks.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from atomic_alias import AtomicI32
from fork_join import ForkJoinBody, fork_join

from hostkeeper_steps._sys import yield_now
from hostkeeper_steps.deadman import DeadMan, StopFlag, Watch
from hostkeeper_steps.clock import BootId, BootIdError, StepClock
from hostkeeper_steps.fakes import FakeClock, FakeLauncher
from hostkeeper_steps.launcher import (
    AdditiveCall,
    LaunchError,
    StepCall,
    StepExit,
    StepLauncher,
    ToolCall,
    ToolExit,
    no_additive,
    no_tool,
)


def _same(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _units(a: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    return out^


def _units2(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    out.append(b.copy())
    return out^


def _units3(a: String, b: String, c: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    out.append(b.copy())
    out.append(c.copy())
    return out^


def _refusal[L: StepLauncher, C: StepClock](man: DeadMan[L, C]) -> String:
    """The text of the error of a tick that failed, empty when it did not."""
    try:
        _ = man.tick()
    except e:
        return String(e)
    return String()


# Proves a step is left alone until its second, stopped once at it, that the next step is armed afresh, and that a step
# that ended (disarmed) is not stopped. Catches a dead-man that stops early, never, or twice.
def test_the_armed_step_is_stopped_at_its_second_and_once() raises:
    var fake = FakeLauncher()
    var clock = FakeClock()
    var watch = Watch()
    var man = DeadMan(watch, fake.copy(), clock.copy())
    assert_false(man.tick())
    var start = clock.mono_secs()
    watch.arm("unit-a", start + 10)
    clock.advance(9)
    assert_false(man.tick())
    clock.advance(1)
    assert_true(man.tick())
    assert_false(man.tick())
    _same(fake.stops(), _units("unit-a"))
    # The next step is armed afresh.
    watch.arm("unit-b", start + 20)
    clock.advance(10)
    assert_true(man.tick())
    _same(fake.stops(), _units2("unit-a", "unit-b"))
    # A step that ended in time is not stopped.
    watch.arm("unit-c", start + 25)
    _ = watch.disarm()
    clock.advance(100)
    assert_false(man.tick())
    assert_equal(len(fake.stops()), 2)


# Proves an arming replaces the one before it: only the new unit is stopped, at the new second. Catches an arming that
# is added to the old one, or a replaced step that is still stopped.
def test_arming_again_replaces_the_arming() raises:
    var fake = FakeLauncher()
    var clock = FakeClock()
    var watch = Watch()
    var man = DeadMan(watch, fake.copy(), clock.copy())
    var start = clock.mono_secs()
    watch.arm("unit-a", start + 5)
    watch.arm("unit-b", start + 50)
    clock.advance(10)
    assert_false(man.tick())
    clock.advance(40)
    assert_true(man.tick())
    _same(fake.stops(), _units("unit-b"))


# Proves a stop that fails is not counted as done: the step stays armed, the tick says why, and the next tick tries again.
# Catches a failed stop that marks the step stopped.
def test_a_stop_that_failed_is_tried_again() raises:
    var fake = FakeLauncher()
    var clock = FakeClock()
    var watch = Watch()
    var man = DeadMan(watch, fake.copy(), clock.copy())
    watch.arm("unit-a", clock.mono_secs())
    fake.fail_stops(1)
    assert_equal(_refusal(man), "the launcher failed: systemd refused")
    assert_true(man.tick())
    _same(fake.stops(), _units2("unit-a", "unit-a"))


# A launcher whose `stop` ends the dead-man's loop, as the test's handshake.
struct _StopEndsState(Movable):
    var ends: StopFlag
    var stops: List[String]
    var fail: Bool

    def __init__(out self, ends: StopFlag, fail: Bool):
        self.ends = ends.copy()
        self.stops = List[String]()
        self.fail = fail


struct _StopEnds(StepLauncher, Copyable, Movable):
    var _state: ArcPointer[_StopEndsState]

    def __init__(out self, ends: StopFlag, fail: Bool):
        self._state = ArcPointer[_StopEndsState](_StopEndsState(ends, fail))

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        raise LaunchError.launcher("the dead-man only stops")

    def stop(self, unit: String) raises LaunchError:
        self._state[].stops.append(unit.copy())
        self._state[].ends.request()
        if self._state[].fail:
            raise LaunchError.launcher("refused")

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        raise no_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        raise no_tool(call)


def _run_until_stopped(fail: Bool, mut stops: List[String]) -> Watch:
    """Runs the dead-man over a step armed 5 seconds ahead, polling every 2: the clock moves by the poll at each sleep, so
    it reaches the second at the fourth look."""
    var clock = FakeClock()
    var ends = StopFlag()
    var launcher = _StopEnds(ends, fail)
    var watch = Watch()
    watch.arm("unit-t", clock.mono_secs() + 5)
    var man = DeadMan(watch, launcher.copy(), clock.copy())
    man.run(ends, 2)
    stops = launcher._state[].stops.copy()
    return watch^


# Proves `run` stops the step once its second has passed and then ends when told to, and that an error of the stop is kept in
# the watch. Catches a dead-man loop that never looks, or one that dies on the first error.
def test_run_stops_the_step_on_its_own() raises:
    var stops = List[String]()
    var watch = _run_until_stopped(False, stops)
    _same(stops, _units("unit-t"))
    assert_false(Bool(watch.last_error()))

    watch = _run_until_stopped(True, stops)
    _same(stops, _units("unit-t"))
    var kept = watch.last_error()
    assert_equal(kept.value(), LaunchError.launcher("refused"))


# Proves a flag that is set before `run` is looked at before the first tick: nothing is stopped and the clock is not slept.
# Catches a loop that ticks or sleeps once before it reads the flag.
def test_run_looks_at_the_flag_before_it_ticks() raises:
    var fake = FakeLauncher()
    var clock = FakeClock()
    var watch = Watch()
    var man = DeadMan(watch, fake.copy(), clock.copy())
    watch.arm("unit-f", clock.mono_secs())
    var ends = StopFlag()
    ends.request()
    assert_true(ends.is_set())
    man.run(ends, 1)
    assert_equal(len(fake.stops()), 0)
    assert_equal(len(clock.slept()), 0)


# Proves a stop that worked clears the error the watch kept: the next tick that stops a unit successfully leaves none.
# Catches a last error that outlives the stop that worked.
def test_a_stop_that_works_clears_the_error_kept() raises:
    var fake = FakeLauncher()
    var watch = Watch()
    var ends = StopFlag()
    var clock = _RunTwice(ends, watch, 2)
    watch.arm("unit-a", clock.mono_secs())
    fake.fail_stops(1)
    # The first tick of `run` fails, the second stops the unit, and the flag then ends the loop.
    var man = DeadMan(watch, fake.copy(), clock.copy())
    man.run(ends, 1)
    assert_false(Bool(watch.last_error()))
    _same(fake.stops(), _units2("unit-a", "unit-a"))


# A clock that ends the dead-man's loop at its n-th sleep, as the test's handshake.
struct _RunTwiceState(Movable):
    var clock: FakeClock
    var ends: StopFlag
    var watch: Watch
    var sleeps_left: Int

    def __init__(out self, ends: StopFlag, watch: Watch, sleeps: Int):
        self.clock = FakeClock()
        self.ends = ends.copy()
        self.watch = watch.copy()
        self.sleeps_left = sleeps


struct _RunTwice(StepClock, Copyable, Movable):
    var _state: ArcPointer[_RunTwiceState]

    def __init__(out self, ends: StopFlag, watch: Watch, sleeps: Int):
        self._state = ArcPointer[_RunTwiceState](_RunTwiceState(ends, watch, sleeps))

    def mono_secs(self) -> UInt64:
        return self._state[].clock.mono_secs()

    def boot_id(self) raises BootIdError -> BootId:
        return self._state[].clock.boot_id()

    def sleep_secs(self, secs: UInt64):
        self._state[].clock.sleep_secs(secs)
        self._state[].sleeps_left -= 1
        if self._state[].sleeps_left == 0:
            self._state[].ends.request()


# A launcher whose `stop` is slow: while it works, the next run of the same step is armed.
struct _RearmsState(Movable):
    var watch: Watch
    var next_deadline: UInt64
    var stops: List[String]

    def __init__(out self, watch: Watch, next_deadline: UInt64):
        self.watch = watch.copy()
        self.next_deadline = next_deadline
        self.stops = List[String]()


struct _RearmsDuringStop(StepLauncher, Copyable, Movable):
    var _state: ArcPointer[_RearmsState]

    def __init__(out self, watch: Watch, next_deadline: UInt64):
        self._state = ArcPointer[_RearmsState](_RearmsState(watch, next_deadline))

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        raise LaunchError.launcher("the dead-man only stops")

    def stop(self, unit: String) raises LaunchError:
        self._state[].stops.append(unit.copy())
        # The runner started the step again under the same unit name.
        self._state[].watch.arm(unit, self._state[].next_deadline)

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        raise no_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        raise no_tool(call)


# Proves a stop is marked on the arming that was stopped and not on the step armed while it ran (the unit name is the same
# for the next try of a step), and that the new arming is still enforced at its own second. Catches a stop marked on the step
# armed after it.
def test_a_stop_does_not_disarm_the_step_armed_while_it_ran() raises:
    var clock = FakeClock()
    var watch = Watch()
    var start = clock.mono_secs()
    var launcher = _RearmsDuringStop(watch, start + 100)
    var man = DeadMan(watch, launcher.copy(), clock.copy())
    watch.arm("unit-r", start + 5)
    clock.advance(5)
    assert_true(man.tick())
    assert_false(man.tick())
    clock.advance(100)
    assert_true(man.tick())
    _same(launcher._state[].stops, _units2("unit-r", "unit-r"))


# Proves `disarm` gives the error of a stop that failed and was not retried, and gives none when a later try worked, when
# the step was never due, or when nothing is armed. Catches a failed stop forgotten once the step ends.
def test_a_failed_stop_is_reported_when_the_step_is_disarmed() raises:
    var fake = FakeLauncher()
    var clock = FakeClock()
    var watch = Watch()
    var man = DeadMan(watch, fake.copy(), clock.copy())
    assert_false(Bool(watch.disarm()))
    watch.arm("unit-a", clock.mono_secs())
    fake.fail_stops(1)
    assert_equal(_refusal(man), "the launcher failed: systemd refused")
    var error = watch.disarm()
    assert_equal(error.value(), LaunchError.launcher("systemd refused"))

    watch.arm("unit-b", clock.mono_secs())
    fake.fail_stops(1)
    assert_equal(_refusal(man), "the launcher failed: systemd refused")
    assert_true(man.tick())
    assert_false(Bool(watch.disarm()))

    watch.arm("unit-c", clock.mono_secs() + 100)
    assert_false(man.tick())
    assert_false(Bool(watch.disarm()))
    _same(fake.stops(), _units3("unit-a", "unit-b", "unit-b"))


# A launcher whose stop always fails.
struct _FailsToStop(StepLauncher, Copyable, Movable):
    def __init__(out self):
        pass

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        raise LaunchError.launcher("the dead-man only stops")

    def stop(self, unit: String) raises LaunchError:
        raise LaunchError.launcher("refused")

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        raise no_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        raise no_tool(call)


# A clock that disarms the watch at its first sleep (the step ended after the failed stop) and asks the dead-man's loop to
# end at its n-th.
struct _EndsAtState(Movable):
    var clock: FakeClock
    var watch: Watch
    var ends: StopFlag
    var sleeps_left: Int

    def __init__(out self, watch: Watch, ends: StopFlag, sleeps: Int):
        self.clock = FakeClock()
        self.watch = watch.copy()
        self.ends = ends.copy()
        self.sleeps_left = sleeps


struct _EndsAt(StepClock, Copyable, Movable):
    var _state: ArcPointer[_EndsAtState]

    def __init__(out self, watch: Watch, ends: StopFlag, sleeps: Int):
        self._state = ArcPointer[_EndsAtState](_EndsAtState(watch, ends, sleeps))

    def mono_secs(self) -> UInt64:
        return self._state[].clock.mono_secs()

    def boot_id(self) raises BootIdError -> BootId:
        return self._state[].clock.boot_id()

    def sleep_secs(self, secs: UInt64):
        self._state[].clock.sleep_secs(secs)
        _ = self._state[].watch.disarm()
        self._state[].sleeps_left -= 1
        if self._state[].sleeps_left == 0:
            self._state[].ends.request()


# Proves the error of a stop is not wiped by the next tick that has nothing to stop: it stays in the watch, as the launcher's
# error, until a stop works. Catches a last error cleared by an idle tick (it was then never seen).
def test_the_error_of_a_stop_outlives_the_ticks_after_it() raises:
    var watch = Watch()
    var ends = StopFlag()
    var clock = _EndsAt(watch, ends, 2)
    watch.arm("unit-e", clock.mono_secs())
    var man = DeadMan(watch, _FailsToStop(), clock.copy())
    man.run(ends, 1)
    var kept = watch.last_error()
    assert_equal(kept.value(), LaunchError.launcher("refused"))


# A launcher whose stop says when it has begun and ends, with the outcome it is told, only when the test lets it.
struct _HeldCells(Movable):
    var begun: AtomicI32
    var released: AtomicI32
    var fail: Bool
    # Written once, each by one thread: -1 not yet; a tick 0 stopped nothing, 1 stopped, 2 failed.
    var first_tick: AtomicI32
    var second_tick: AtomicI32
    var saw_stopping: AtomicI32
    var disarm_error: AtomicI32

    def __init__(out self, fail: Bool):
        self.begun = AtomicI32(Int32(0))
        self.released = AtomicI32(Int32(0))
        self.fail = fail
        self.first_tick = AtomicI32(Int32(-1))
        self.second_tick = AtomicI32(Int32(-1))
        self.saw_stopping = AtomicI32(Int32(-1))
        self.disarm_error = AtomicI32(Int32(-1))


struct _HeldStop(StepLauncher, Copyable, Movable):
    var _cells: ArcPointer[_HeldCells]

    def __init__(out self, cells: ArcPointer[_HeldCells]):
        self._cells = cells.copy()

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        raise LaunchError.launcher("the dead-man only stops")

    def stop(self, unit: String) raises LaunchError:
        self._cells[].begun.store(Int32(1))
        while self._cells[].released.load() == Int32(0):
            yield_now()
        if self._cells[].fail:
            raise LaunchError.launcher("refused")

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        raise no_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        raise no_tool(call)


def _tick_code[L: StepLauncher, C: StepClock](man: DeadMan[L, C]) -> Int32:
    try:
        if man.tick():
            return Int32(1)
        return Int32(0)
    except:
        return Int32(2)


struct _HeldBody(ForkJoinBody):
    """Three threads: 0 ticks (and so is inside the stop), 1 sees the stop begun, ticks again, and disarms, 2 lets the
    stop end once it has seen the disarm waiting."""

    var cells: ArcPointer[_HeldCells]
    var watch: Watch
    var man: DeadMan[_HeldStop, FakeClock]

    def __init__(out self, cells: ArcPointer[_HeldCells], watch: Watch):
        self.cells = cells.copy()
        self.watch = watch.copy()
        self.man = DeadMan(watch, _HeldStop(cells), FakeClock())

    def run(self, tid: Int) raises:
        if tid == 0:
            self.cells[].first_tick.store(_tick_code(self.man))
        elif tid == 1:
            while self.cells[].begun.load() == Int32(0):
                yield_now()
            self.cells[].saw_stopping.store(Int32(1) if self.watch.stopping() else Int32(0))
            # A tick while the stop is under way does not stop the unit a second time.
            self.cells[].second_tick.store(_tick_code(self.man))
            self.cells[].disarm_error.store(Int32(1) if Bool(self.watch.disarm()) else Int32(0))
        else:
            while not self.watch.disarm_waiting():
                yield_now()
            self.cells[].released.store(Int32(1))


def _held(fail: Bool) raises:
    var cells = ArcPointer[_HeldCells](_HeldCells(fail))
    var watch = Watch()
    watch.arm("unit-h", 0)
    assert_false(watch.stopping())
    var body = _HeldBody(cells, watch)
    fork_join(body, 3)
    var reported = Int32(1) if fail else Int32(0)
    assert_equal(cells[].saw_stopping.load(), Int32(1))
    assert_equal(cells[].second_tick.load(), Int32(0))
    assert_equal(cells[].disarm_error.load(), reported)
    assert_equal(cells[].first_tick.load(), Int32(2) if fail else Int32(1))
    assert_false(watch.disarm_waiting())
    assert_false(watch.stopping())
    assert_false(Bool(watch.disarm()))


# Proves a step that ends while its stop is under way is not disarmed until the stop has ended: `disarm` waits and gives the
# stop's error (none when the stop worked), the tick that was stopping gets the same outcome, and a tick meanwhile does not
# stop the unit again. Nothing waits for a time: the stop is seen to have begun before the disarm is made, and the disarm is
# seen waiting before the stop is let end, so a disarm that does not wait never gets there. Catches the outcome of a stop
# under way lost when the step ends meanwhile.
def test_a_stop_under_way_when_the_step_ends_is_waited_for() raises:
    _held(True)
    _held(False)


# Proves `yield_now` returns. Catches a yield that blocks.
def test_yield_now_returns() raises:
    yield_now()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
