# =============================================================================
# test_runner_window.mojo -- the rollback window, the verify window and what a window that ends is reported as.
# =============================================================================
#
# The port of the two tests of crates/hostkeeper-steps/tests/record_detail.rs that run the runner through a verify window, and
# the first four tests of crates/hostkeeper-steps/tests/rollback_window.rs (the wait and the end of the window), which
# test_rollback_window.mojo holds as well, with the rest of that file: the window kept through a restart of the updater, through
# an updater that dies in its first wait and begun again after a boot, and the standard error a verdict is reported with. The
# window measured through a boot is also held by `test_runner`'s `the_verify_window_restarts_after_a_reboot`.
#
# New in the Mojo port: `a_force_that_flags_the_update_while_verify_defers_ends_it_without_the_wait` reads the record from the
# clock, which is the one place a test can stand between the write of a step's end and the write before its wait, and
# `a_step_with_no_bound_left_is_not_started` runs the order of a verify whose bound is 0.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps.clock import BootId, BootIdError, StepClock
from hostkeeper_steps.fakes import DEFER, FAIL, IRREVERSIBLE_OK, Event, FakeClock, Flag, HookedFake, Notes, Reply, RunHook
from hostkeeper_steps.launcher import StepCall
from hostkeeper_steps.order import REASON_VERIFY_DEADLINE, UpdateOrder
from hostkeeper_steps.record import Finished, Loaded, State
from hostkeeper_steps.record_store import RecordStore
from hostkeeper_steps.rig import (
    Rig,
    RunLog,
    check_finished,
    expect_slept,
    expect_steps,
    failed,
    fin,
    fin_why,
    ok_finished,
    say,
    say_n,
)
from hostkeeper_steps.runner import StepRunner
from hostkeeper_steps.switch import NoBuiltin, NoSwitch


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "runw_" + name)


def _window(rig: Rig, secs: UInt64) raises -> UpdateOrder:
    """The rig's order, its rollback window `secs` long."""
    var order = rig.order()
    order.bounds.rollback_defer_secs = secs
    return order^


def _rollbacks(rig: Rig) -> Int:
    var n = 0
    var steps = rig.fake.steps()
    for i in range(len(steps)):
        if steps[i] == Step.ROLLBACK:
            n += 1
    return n


def _defer_now() -> Reply:
    """A deferral that asks for no wait."""
    return Reply.exit(75, Optional[String]('{"retry_after_secs":0}'))


def _busy() -> Reply:
    """A deferral of `verify` for the environment's fault, as tierstore's hook writes one."""
    return Reply.exit(
        75,
        Optional[String](
            '{"class":"environment","reason":"provider_busy","retry_after_secs":100,"detail":"the tree was not made: too many'
            + ' placements"}'
        ),
    )


def _refused() -> Reply:
    """The next deferral, with another detail."""
    return Reply.exit(
        75,
        Optional[String](
            '{"class":"environment","reason":"provider_busy","retry_after_secs":100,"detail":"read of /Volumes/build/js.job:'
            + ' Operation not permitted"}'
        ),
    )


comptime _REFUSED_DETAIL = "read of /Volumes/build/js.job: Operation not permitted"


def _bounds_of(runs: List[Event], step: Step) -> String:
    """The seconds of the bound of each run of `step`, separated by a space."""
    var out = String()
    for i in range(len(runs)):
        if runs[i].step == step:
            if out.byte_length() > 0:
                out += " "
            out += String(runs[i].bound.secs)
    return out^


# Proves a `rollback` that defers is run again after the wait its hook asked for until it completes: a `prepare` that fails, then
# a `rollback` that defers five times at 100 seconds within a window of 600 and then succeeds, ends as the failure of `prepare`,
# after five waits of 100 and six runs of `rollback`. Catches a deferred `rollback` given up after a count of runs while its
# window is open.
def test_a_deferred_rollback_is_run_again_at_its_wait_until_it_completes() raises:
    var rig = _rig("completes")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    say_n(rig.fake, Step.ROLLBACK, DEFER(), 5)
    check_finished(rig.runner().run(_window(rig, 600)), failed(Phase.BEFORE_COMMIT, Class.RELEASE))
    expect_slept(rig.clock, "100 100 100 100 100")
    assert_equal(_rollbacks(rig), 6)


# Proves a `rollback` that always defers at 100 seconds in a window of 600 is run at 0, 100, ... 600 seconds after its first
# deferral, seven runs, and the deferral at 600 seconds, with nothing left of the window, is a halt. Catches a `rollback`
# deferred for ever, or given up before its window has passed.
def test_a_rollback_that_defers_past_its_window_is_a_halt() raises:
    var rig = _rig("passes")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    say_n(rig.fake, Step.ROLLBACK, DEFER(), 20)
    check_finished(rig.runner().run(_window(rig, 600)), fin(Verdict.halt()))
    expect_slept(rig.clock, "100 100 100 100 100 100")
    assert_equal(_rollbacks(rig), 7)


# Proves the last wait is cut to what is left of the window: in a window of 250 seconds, deferrals at 100 seconds wait 100, 100
# and then the 50 that are left, and the run at the window's end is the last. Catches a last wait that runs past the window.
def test_the_last_wait_is_cut_to_what_is_left_of_the_window() raises:
    var rig = _rig("last_wait")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    say_n(rig.fake, Step.ROLLBACK, DEFER(), 20)
    check_finished(rig.runner().run(_window(rig, 250)), fin(Verdict.halt()))
    expect_slept(rig.clock, "100 100 50")
    assert_equal(_rollbacks(rig), 4)


# Proves a `rollback` that asks for no wait waits a second between runs, so a window of 3 seconds holds four runs. Catches a
# `rollback` run again at once for as long as its window lasts.
def test_a_rollback_that_asks_for_no_wait_waits_a_second() raises:
    var rig = _rig("no_wait")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    say_n(rig.fake, Step.ROLLBACK, _defer_now(), 20)
    check_finished(rig.runner().run(_window(rig, 3)), fin(Verdict.halt()))
    expect_slept(rig.clock, "1 1 1")
    assert_equal(_rollbacks(rig), 4)


struct _StopsAtTheThird(RunHook, Copyable, Movable):
    """Moves the clock by the bound of the third run of `verify`: that run is stopped at its bound, the end of the window."""

    var clock: FakeClock
    var seen: Notes

    def __init__(out self, clock: FakeClock, seen: Notes):
        self.clock = clock.copy()
        self.seen = seen.copy()

    def on_run(self, call: StepCall, run: Int):
        if call.invocation.step == Step.VERIFY:
            self.seen.add("verify")
            if len(self.seen.lines()) == 3:
                self.clock.advance(call.bound.secs)

    def decide(self, step: Step) -> Optional[Reply]:
        return None


# Proves a `verify` that defers twice for the environment and whose third run the window stops (it writes no line) is reported
# `Failed` of the environment's class, in the phase `gate_environment`, with the last deferral's reason, and the detail says how
# often it deferred over how long, with that reason and detail; the bounds of the three runs are what the window had left, and
# the record keeps the deferrals. Catches the last deferral's reason and class lost, which left the update's alert at
# `unspecified` and blamed the release.
def test_a_verify_cut_off_by_its_window_after_deferrals_is_reported_with_the_last_one() raises:
    var rig = _rig("cut_off")
    if rig.place_is_open():
        return
    var order = rig.order()
    order.bounds.verify_deadline_secs = 250
    say(rig.fake, Step.VERIFY, _busy(), _refused(), Reply.killed())
    var runner = rig.runner_hooked(_StopsAtTheThird(rig.clock, Notes()))
    check_finished(
        runner.run(order), fin_why(Verdict.failed(Phase.GATE_ENVIRONMENT, Class.ENVIRONMENT), "provider_busy")
    )
    assert_equal(_bounds_of(rig.fake.runs(), Step.VERIFY), "250 150 50")
    var steps = rig.fake.steps()
    assert_true(steps[len(steps) - 1] == Step.ROLLBACK)
    var rec = rig.record()
    assert_equal(
        rec.finished_detail().value(),
        "verify deferred 2 times over 250 seconds; last reason: provider_busy; last detail: " + String(_REFUSED_DETAIL),
    )
    var deferrals = rec.progress.deferrals.value().copy()
    assert_equal(Int(deferrals.count), 2)
    assert_true(deferrals.class_ == Class.ENVIRONMENT)
    assert_equal(Int(deferrals.attempt), 2)
    assert_equal(Int(deferrals.since.mono_secs), 1000)


# Proves a window that ends on a deferral says so in words: a `verify` that defers once with no class, reason or detail, leaving
# no time for another run, is `Failed` of the release's class with the reason `verify_deadline`, and the detail says one time
# and `none` for what it did not give; once a step committed, the phase is `after_commit`, of the class of the deferrals, and the
# detail says how often over how long. Catches a window that ends on a deferral reported without words, and the count's boundary.
def test_a_window_that_ends_on_a_deferral_says_so_in_words() raises:
    var rig = _rig("once")
    if rig.place_is_open():
        return
    var order = rig.order()
    order.bounds.verify_deadline_secs = 100
    say(rig.fake, Step.VERIFY, DEFER())
    check_finished(
        rig.runner().run(order),
        fin_why(Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE), String(REASON_VERIFY_DEADLINE)),
    )
    assert_equal(
        rig.record().finished_detail().value(),
        "verify deferred 1 time over 0 seconds; last reason: none; last detail: none",
    )
    expect_slept(rig.clock, "")

    var rig2 = _rig("committed")
    var order2 = rig2.order()
    order2.bounds.verify_deadline_secs = 150
    say(rig2.fake, Step.CUTOVER, IRREVERSIBLE_OK())
    say(rig2.fake, Step.VERIFY, _busy(), _refused())
    check_finished(
        rig2.runner().run(order2), fin_why(Verdict.failed(Phase.AFTER_COMMIT, Class.ENVIRONMENT), "provider_busy")
    )
    assert_equal(
        rig2.record().finished_detail().value(),
        "verify deferred 2 times over 100 seconds; last reason: provider_busy; last detail: " + String(_REFUSED_DETAIL),
    )


# Proves a `verify` whose bound is 0 is not started: nothing is run for it, and the update rolls back as a failure of the
# release. Catches a step with no bound run unbounded.
def test_a_step_with_no_bound_left_is_not_started() raises:
    var rig = _rig("no_bound")
    if rig.place_is_open():
        return
    var order = rig.order()
    order.bounds.verify_secs = 0
    check_finished(rig.runner().run(order), failed(Phase.GATE_RELEASE, Class.RELEASE))
    expect_steps(rig.fake, "prepare cutover rollback")


struct _ForceWhenDone(StepClock, Copyable, Movable):
    """A clock that, once armed, flags the update the record holds as forced at its first reading after the record says a step
    is done: the moment between the write of a step's end and what the runner does with it."""

    var inner: FakeClock
    var state: String
    var armed: Flag

    def __init__(out self, inner: FakeClock, state: String, armed: Flag):
        self.inner = inner.copy()
        self.state = state.copy()
        self.armed = armed.copy()

    def mono_secs(self) -> UInt64:
        if self.armed.get():
            try:
                var loaded = RecordStore(self.state).load()
                if loaded.kind == Loaded.CURRENT and loaded.record.value().state.kind == State.DONE:
                    _ = self.armed.swap(False)
                    _ = RecordStore(self.state).mark_forced()
            except:
                pass
        return self.inner.mono_secs()

    def boot_id(self) raises BootIdError -> BootId:
        return self.inner.boot_id()

    def sleep_secs(self, secs: UInt64):
        self.inner.sleep_secs(secs)


# Proves a force that flags the update after a `verify` that deferred has been written, before its wait, ends the update `Failed`,
# `forced_over`, with no wait and no further run. Catches a runner that sleeps and runs the step again for an update a force has
# closed.
def test_a_force_that_flags_the_update_while_verify_defers_ends_it_without_the_wait() raises:
    var rig = _rig("force_in_wait")
    if rig.place_is_open():
        return
    var armed = Flag(False)
    say(rig.fake, Step.VERIFY, DEFER())
    var runner = StepRunner[HookedFake[RunLog], _ForceWhenDone, NoSwitch, NoBuiltin](
        HookedFake(rig.fake, RunLog(Notes(), Step.VERIFY, armed)),
        _ForceWhenDone(rig.clock, rig.state, armed),
        rig.store(),
        NoSwitch(),
        NoBuiltin(),
    )
    check_finished(
        runner.run(rig.order()), fin_why(Verdict.failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT), "forced_over")
    )
    expect_steps(rig.fake, "prepare cutover verify")
    expect_slept(rig.clock, "")
    assert_true(rig.record().forced)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
