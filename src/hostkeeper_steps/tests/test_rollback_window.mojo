# =============================================================================
# test_rollback_window.mojo -- the rollback window: a `rollback` that defers is run again at the hook's wait until it completes
# or `rollback_defer_secs` has passed since its first deferral, measured on the clock through a restart of the updater and begun
# again after a boot; and the end of the standard error of the step that decided an update, which the record keeps with its
# verdict.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/rollback_window.rs: every test of it is here. The crash gate of
# `the_window_is_kept_through_an_updater_that_dies_in_its_first_wait`, a closure over the clock in Rust ("at a write once the
# clock has slept"), is a gate at one point of the record's writes, `BeforeWrite(n)` with `n` the first write after the first
# wait: a first run of the same update, whose gate only counts, says which that is (the write before the second run of
# `rollback` is the second after the wait, and the one before it the first).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps.fakes import FAIL, DEFER, OK, FakeClock, HookedFake, Notes, Reply, RunHook
from hostkeeper_steps.launcher import StepCall
from hostkeeper_steps.order import UpdateOrder
from hostkeeper_steps.record import CrashPoint, Finished
from hostkeeper_steps.record_store import CrashGate
from hostkeeper_steps.rig import (
    Rig,
    check_finished,
    expect_slept,
    fin,
    run_error,
    say,
    say_n,
    strings_text,
)
from hostkeeper_steps.runner import StepRunner
from hostkeeper_steps.switch import NoBuiltin, NoSwitch


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "rbw_" + name)


def _defer_now() -> Reply:
    """A `rollback` that defers and asks for no wait."""
    return Reply.exit(75, Optional[String]('{"retry_after_secs":0}'))


def _window(rig: Rig, secs: UInt64) raises -> UpdateOrder:
    """The rig's order, its rollback window `secs` long."""
    var order = rig.order()
    order.bounds.rollback_defer_secs = secs
    return order^


def _rollbacks(rig: Rig) -> Int:
    """How often `rollback` ran."""
    var steps = rig.fake.steps()
    var count = 0
    for i in range(len(steps)):
        if steps[i] == Step.ROLLBACK:
            count += 1
    return count


def _release_failure() -> Finished:
    return fin(Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE))


# Proves a deferred `rollback` is run again at its wait until it completes: a `prepare` that fails, then a `rollback` that defers
# five times at 100 s within a window of 600 s and then succeeds, ends as the failure of `prepare`, after five waits of 100 s and
# six runs of `rollback`. Catches a deferred rollback given up after a count of runs while its window is open, the defect that
# halted a host whose old instance still drained.
def test_a_deferred_rollback_is_run_again_at_its_wait_until_it_completes() raises:
    var rig = _rig("completes")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    var replies = List[Reply]()
    for _ in range(5):
        replies.append(DEFER())
    replies.append(OK())
    rig.fake.say(Step.ROLLBACK, replies^)
    check_finished(rig.runner().run(_window(rig, 600)), _release_failure())
    expect_slept(rig.clock, "100 100 100 100 100")
    assert_equal(_rollbacks(rig), 6)


# Proves a `rollback` deferred for ever is given up at the end of its window: one that always defers at 100 s in a window of
# 600 s runs at 0, 100, ... 600 s after its first deferral, seven runs, and the deferral at 600 s, with nothing left of the
# window, is a halt. Catches a rollback deferred for ever, or given up before its window has passed.
def test_a_rollback_that_defers_past_its_window_is_a_halt() raises:
    var rig = _rig("passes")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    say_n(rig.fake, Step.ROLLBACK, DEFER(), 20)
    check_finished(rig.runner().run(_window(rig, 600)), fin(Verdict.halt()))
    expect_slept(rig.clock, "100 100 100 100 100 100")
    assert_equal(_rollbacks(rig), 7)


# Proves the last wait is cut to what is left of the window: in a window of 250 s, deferrals at 100 s wait 100, 100, and then the
# 50 s that are left, and the run at the window's end is the last. Catches a last wait that runs past the window, so that the
# window is overrun or its end never tried.
def test_the_last_wait_is_cut_to_what_is_left_of_the_window() raises:
    var rig = _rig("last_wait")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    say_n(rig.fake, Step.ROLLBACK, DEFER(), 20)
    check_finished(rig.runner().run(_window(rig, 250)), fin(Verdict.halt()))
    expect_slept(rig.clock, "100 100 50")
    assert_equal(_rollbacks(rig), 4)


# Proves a `rollback` that asks for no wait waits a second between runs, so a window of 3 s holds four runs. Catches a rollback
# that asks for no wait run again at once for as long as its window lasts.
def test_a_rollback_that_asks_for_no_wait_waits_a_second() raises:
    var rig = _rig("no_wait")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    say_n(rig.fake, Step.ROLLBACK, _defer_now(), 20)
    check_finished(rig.runner().run(_window(rig, 3)), fin(Verdict.halt()))
    expect_slept(rig.clock, "1 1 1")
    assert_equal(_rollbacks(rig), 4)


# Proves the window is kept through a restart of the updater: the updater dies in the second run, 100 s after the first
# deferral, and comes back 450 s later; a window of 600 s then has 50 s left, waited once, and the deferral at its end is a halt.
# Catches a window that begins again when the updater restarts, so that a host that keeps restarting never gives a rollback up.
def test_the_window_is_kept_through_a_restart_of_the_updater() raises:
    var rig = _rig("restart")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    say_n(rig.fake, Step.ROLLBACK, DEFER(), 20)
    # The runs: `prepare`, the first `rollback`, then the second, in which the updater dies.
    rig.fake.lose(3)
    var order = _window(rig, 600)
    _ = run_error(rig.runner(), order)
    rig.clock.advance(450)
    check_finished(rig.runner().run(order), fin(Verdict.halt()))
    expect_slept(rig.clock, "100 50")
    assert_equal(_rollbacks(rig), 4)


struct _CountWrites(RunHook, Copyable, Movable):
    """Notes how many writes of the record had begun when the run numbered `at` began."""

    var at: Int
    var gate: CrashGate
    var notes: Notes

    def __init__(out self, at: Int, gate: CrashGate, notes: Notes):
        self.at = at
        self.gate = gate.copy()
        self.notes = notes.copy()

    def on_run(self, call: StepCall, run: Int):
        if run == self.at:
            self.notes.add(String(self.gate.before_writes()))

    def decide(self, step: Step) -> Optional[Reply]:
        return None


def _first_write_after_the_first_wait() raises -> UInt64:
    """The number of the first write of the record after the first wait of the update of the rig: a run of the same update with
    a gate that stops nowhere says how many writes had begun when the second run of `rollback` (the third run) began; the last
    of them is the write of the running state, and the one before it the write that follows the wait."""
    var rig = _rig("probe")
    say(rig.fake, Step.PREPARE, FAIL())
    say_n(rig.fake, Step.ROLLBACK, DEFER(), 20)
    var gate = CrashGate.never()
    var notes = Notes()
    var runner = StepRunner(
        HookedFake(rig.fake, _CountWrites(3, gate, notes)),
        rig.clock.copy(),
        rig.store().with_crash_gate(gate),
        NoSwitch(),
        NoBuiltin(),
    )
    _ = runner.run(_window(rig, 600))
    var said = notes.lines()
    assert_equal(len(said), 1)
    for n in range(2, 200):
        if said[0] == String(n):
            return UInt64(n - 1)
    raise Error("the writes had not begun in the count the probe knows: " + said[0])


# Proves the start of the window is kept on disk while the updater waits, so that an updater that dies in every first wait does
# not begin the window again each time: the updater dies at its first write after the first wait, and comes back 450 s later;
# the window of 600 s, begun at the first deferral, then has 50 s left. Catches the start of the window kept only in memory.
def test_the_window_is_kept_through_an_updater_that_dies_in_its_first_wait() raises:
    var rig = _rig("dies_waiting")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    say_n(rig.fake, Step.ROLLBACK, DEFER(), 20)
    var points = List[CrashPoint]()
    points.append(CrashPoint.before_write(_first_write_after_the_first_wait()))
    var order = _window(rig, 600)
    _ = run_error(rig.runner_gated(CrashGate.at(points)), order)
    expect_slept(rig.clock, "100")
    rig.clock.advance(450)
    check_finished(rig.runner().run(order), fin(Verdict.halt()))
    expect_slept(rig.clock, "100 50")
    assert_equal(_rollbacks(rig), 2)


# Proves a window begun before a boot begins again after it: the clock of another boot says nothing of the time that passed, so
# the window begins again when the updater first looks at it after the boot, and is then as long as it was. Catches a window
# begun before a boot that runs out at once after it, or never.
def test_the_window_begins_again_after_a_boot() raises:
    var rig = _rig("boot")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    say_n(rig.fake, Step.ROLLBACK, DEFER(), 20)
    rig.fake.lose(3)
    var order = _window(rig, 250)
    _ = run_error(rig.runner(), order)
    rig.clock.reboot("boot-b")
    rig.clock.advance(1000)
    check_finished(rig.runner().run(order), fin(Verdict.halt()))
    expect_slept(rig.clock, "100 100 100 50")
    assert_equal(_rollbacks(rig), 6)


def _verify_said() -> List[String]:
    """What `verify` writes to standard error when it fails."""
    var out = List[String]()
    out.append("GET /readyz: 503")
    out.append("cache lock held by pid 4242")
    return out^


def _rollback_said() -> List[String]:
    """What a deferred `rollback` writes there while the old instance drains."""
    var out = List[String]()
    out.append("web@b still drains")
    return out^


def _warming() -> Reply:
    """A `verify` that defers writing a line."""
    var said = List[String]()
    said.append("warming up")
    return Reply.wrote(75, Optional[String]('{"retry_after_secs":10}'), said^)


# Proves the standard error of a failed `verify` is not lost to the `rollback` after it: a `verify` that fails writing two lines,
# then a `rollback` that defers writing its own and succeeds, ends `Failed` with `verify`'s two lines, and the copy kept for the
# rollback is not left behind. Catches the standard error of a failed verify lost to the rollback after it.
def test_a_rollback_that_succeeds_reports_the_standard_error_of_the_failure() raises:
    var rig = _rig("stderr_cause")
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, Reply.wrote(1, None, _verify_said()))
    var draining = Reply.wrote(75, Optional[String]('{"retry_after_secs":10}'), _rollback_said())
    say(rig.fake, Step.ROLLBACK, draining, OK())
    var finished = rig.runner().run(rig.order())
    assert_true(finished.verdict == Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE))
    assert_equal(strings_text(rig.record().finished_stderr()), strings_text(_verify_said()))
    assert_equal(len(rig.record().progress.cause_stderr_tail), 0)


# Proves a halt is reported with its own standard error and not that of the step before it: a `rollback` that fails is a halt,
# with its own lines. Catches a halt reported with the standard error of the step before it.
def test_a_rollback_that_fails_reports_its_own_standard_error() raises:
    var rig = _rig("stderr_rollback_fails")
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, Reply.wrote(1, None, _verify_said()))
    say(rig.fake, Step.ROLLBACK, Reply.wrote(1, None, _rollback_said()))
    var finished = rig.runner().run(rig.order())
    assert_true(finished.verdict == Verdict.halt())
    assert_equal(strings_text(rig.record().finished_stderr()), strings_text(_rollback_said()))


# Proves the lines of an earlier step are not given with a failure that wrote none, nor lines with a success: a `verify` that
# defers writing a line, then fails writing nothing, ends with no lines; an update whose `verify` deferred writing a line and then
# passed reports none (the record keeps the line in its progress). Catches stale lines reported with a failure or a success.
def test_a_failure_that_wrote_nothing_and_a_success_report_no_standard_error() raises:
    var rig = _rig("stderr_none")
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, _warming(), FAIL())
    _ = rig.runner().run(rig.order())
    assert_equal(len(rig.record().finished_stderr()), 0)

    var rig2 = _rig("stderr_success")
    say(rig2.fake, Step.VERIFY, _warming(), OK())
    var finished = rig2.runner().run(rig2.order())
    assert_true(finished.verdict == Verdict.succeeded(False))
    assert_equal(len(rig2.record().finished_stderr()), 0)
    assert_equal(strings_text(rig2.record().progress.stderr_tail), "warming up")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
