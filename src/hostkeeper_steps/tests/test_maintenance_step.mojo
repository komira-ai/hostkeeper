# =============================================================================
# test_maintenance_step.mojo -- `run_maintenance_step` against a launcher that plays a script: the bound a `drain` or a `resume` is
# launched with, how each end of the step is read, that nothing but the one step is launched, and that a `LaunchError` is answered as
# it is.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/maintenance.rs, every test of it, over `maintenance_fakes` (`ScriptedAdditive`, `play`,
# `play_with`). The Rust `Scripted::run` panics; here it raises a launch error naming the rule and counts the call, so the tests
# assert `runs() == 0`. No test reads a real clock: the launcher moves a `FakeClock` by the scripted seconds.
#
# Tests (each: what it proves; Catches: the defect it finds):
#   * test_a_drain_with_no_deadline_is_unbounded_and_never_deferred_by_time: a drain with no deadline is launched `Bound.unbounded()`
#     however long it runs (a year on the clock), exit 0 is succeeded, exit 1 and no code after a year are failed with the deadline
#     not passed. Catches a drain bounded by the host or ended as deferred by time.
#   * test_a_drain_with_a_deadline_is_launched_with_exactly_it_and_exit_75_is_deferred: a deadline of 1800 seconds reaches the
#     launcher as exactly that bound and exit 75 is deferred with the exit kept and the deadline not passed. Catches a deadline altered
#     on its way to the launcher, or exit 75 not read as deferred.
#   * test_a_drain_ended_at_its_deadline_is_deferred: at exactly 1800 of 1800 seconds, no code and code 1 are deferred, the deadline
#     is marked passed and the exit's code is kept. Catches a drain the launcher ended at its deadline read as failed.
#   * test_a_drain_halting_or_failing_on_its_own_after_its_deadline_is_failed: exit 76 and exit 2 at 1800 of 1800 seconds are failed
#     with the deadline not passed. Catches a halt, or a code that is not the launcher's, read as a deadline end.
#   * test_a_drain_failing_before_its_deadline_is_failed_and_one_succeeding_after_is_succeeded: exit 1 after 10 of 1800 seconds is
#     failed, exit 0 after 1801 is succeeded. Catches a failure before the deadline read as a deadline end and a success after it
#     read as one.
#   * test_a_failed_step_launches_nothing_else: exit 1, exit 76 and no code are each failed, the launcher saw exactly the one drain,
#     `run` was never called and nothing was stopped. Catches a failed step followed by a rollback or any other launch.
#   * test_a_resume_is_bounded_by_default_and_failed_when_its_bound_ends_it: the resume bound is `RESUME_BOUND_SECS` of 600, a resume
#     ended at 600 with no code or code 1 is failed, exit 75 is deferred and exit 0 succeeded. Catches a resume unbounded or bounded
#     other than ten minutes, or one killed at its bound read as deferred.
#   * test_the_call_reaches_the_launcher_as_given: the service, the manifest's word (`drain-now`), the hook's arguments, the params
#     file, the executable, the unit and the bound arrive exactly as given. Catches the call changed on its way to the launcher.
#   * test_a_last_line_over_the_limit_is_dropped: a last line of exactly `LAST_LINE_MAX` bytes is kept, one byte more is dropped, and
#     the outcome follows the code either way. Catches a last line kept past the limit or dropped at it.
#   * test_a_launch_error_is_answered_as_the_error_and_nothing_else_runs: a `NoStart` and a `Launcher` error are answered as they
#     are, with one launch seen and nothing stopped. Catches a launch error swallowed, turned into an outcome or followed by a stop.
#   * test_each_maintenance_step_is_its_own_step_of_the_contract: `drain` is `Step.DRAIN`, `resume` is `Step.RESUME`, neither is the
#     other's. Catches a maintenance step named as the wrong step of the hook contract.
#   * test_a_second_launch_of_one_script_is_refused: the scripted launcher answers once and a second additive run raises
#     "one launch per script". Catches a fake that plays its script twice and so hides a double launch.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step

from hostkeeper_steps.capture import LAST_LINE_MAX
from hostkeeper_steps.fakes import FakeClock
from hostkeeper_steps.launcher import Bound, LaunchError
from hostkeeper_steps.maintenance_fakes import (
    Ran,
    ScriptedAdditive,
    Seen,
    YEAR,
    exit_of,
    exit_with_line,
    play,
    play_error,
    play_with,
)
from hostkeeper_steps.maintenance_step import (
    MaintenanceExit,
    MaintenanceOutcome,
    MaintenanceStep,
    RESUME_BOUND_SECS,
)
from hostkeeper_steps.rig import repeat


def _secs(n: UInt64) raises -> Bound:
    return Bound.seconds(n)


def _got(ran: Ran) raises -> MaintenanceExit:
    """How the step ended; the test fails when the launch raised."""
    if not ran.exit:
        raise Error("the launch raised: " + String(ran.error.value()))
    return ran.exit.value().copy()


def _check(ran: Ran, outcome: MaintenanceOutcome, passed: Bool) raises:
    """The step ended as `outcome`, with the deadline marked passed or not."""
    var got = _got(ran)
    assert_equal(got.outcome, outcome)
    assert_equal(got.deadline_passed, passed)


def test_a_drain_with_no_deadline_is_unbounded_and_never_deferred_by_time() raises:
    var drain = MaintenanceStep.drain()
    assert_equal(drain.default_bound(), Bound.unbounded())
    var ran = play(drain, drain.default_bound(), YEAR, exit_of(Optional[Int](0)))
    assert_equal(ran.launcher.seen()[0].bound, Bound.unbounded())
    _check(ran, MaintenanceOutcome.succeeded(), False)

    ran = play(drain, drain.default_bound(), YEAR, exit_of(Optional[Int](1)))
    assert_equal(ran.launcher.seen()[0].bound, Bound.unbounded())
    _check(ran, MaintenanceOutcome.failed(), False)

    ran = play(drain, drain.default_bound(), YEAR, exit_of(None))
    _check(ran, MaintenanceOutcome.failed(), False)


def test_a_drain_with_a_deadline_is_launched_with_exactly_it_and_exit_75_is_deferred() raises:
    var ran = play(MaintenanceStep.drain(), _secs(1800), 10, exit_of(Optional[Int](75)))
    assert_equal(ran.launcher.seen()[0].bound, _secs(1800))
    var got = _got(ran)
    assert_equal(got.outcome, MaintenanceOutcome.deferred())
    assert_true(got.exit.code == Optional[Int](75))
    assert_false(got.deadline_passed)


def _ended_at_its_deadline(code: Optional[Int]) raises:
    var ran = play(MaintenanceStep.drain(), _secs(1800), 1800, exit_of(code))
    var got = _got(ran)
    assert_equal(got.outcome, MaintenanceOutcome.deferred())
    assert_true(got.deadline_passed)
    assert_true(got.exit.code == code)


def test_a_drain_ended_at_its_deadline_is_deferred() raises:
    _ended_at_its_deadline(None)
    _ended_at_its_deadline(Optional[Int](1))


def test_a_drain_halting_or_failing_on_its_own_after_its_deadline_is_failed() raises:
    for code in [76, 2]:
        var ran = play(MaintenanceStep.drain(), _secs(1800), 1800, exit_of(Optional[Int](code)))
        _check(ran, MaintenanceOutcome.failed(), False)


def test_a_drain_failing_before_its_deadline_is_failed_and_one_succeeding_after_is_succeeded() raises:
    var ran = play(MaintenanceStep.drain(), _secs(1800), 10, exit_of(Optional[Int](1)))
    _check(ran, MaintenanceOutcome.failed(), False)
    ran = play(MaintenanceStep.drain(), _secs(1800), 1801, exit_of(Optional[Int](0)))
    _check(ran, MaintenanceOutcome.succeeded(), False)


def _failed_alone(code: Optional[Int]) raises:
    var drain = MaintenanceStep.drain()
    var ran = play(drain, drain.default_bound(), 3, exit_of(code))
    var got = _got(ran)
    assert_equal(got.outcome, MaintenanceOutcome.failed())
    assert_true(got.exit.code == code)
    assert_equal(len(ran.launcher.seen()), 1)
    assert_equal(ran.launcher.seen()[0].step, "drain")
    assert_equal(len(ran.launcher.stops()), 0)
    assert_equal(ran.launcher.runs(), 0)


def test_a_failed_step_launches_nothing_else() raises:
    _failed_alone(Optional[Int](1))
    _failed_alone(Optional[Int](76))
    _failed_alone(None)


def test_a_resume_is_bounded_by_default_and_failed_when_its_bound_ends_it() raises:
    var resume = MaintenanceStep.resume()
    assert_equal(RESUME_BOUND_SECS, UInt64(600))
    assert_equal(resume.default_bound(), Bound(False, RESUME_BOUND_SECS))
    assert_equal(resume.default_bound(), _secs(600))

    var ran = play(resume, resume.default_bound(), 600, exit_of(None))
    assert_equal(ran.launcher.seen()[0].bound, _secs(600))
    _check(ran, MaintenanceOutcome.failed(), False)
    ran = play(resume, resume.default_bound(), 600, exit_of(Optional[Int](1)))
    _check(ran, MaintenanceOutcome.failed(), False)
    ran = play(resume, resume.default_bound(), 5, exit_of(Optional[Int](75)))
    _check(ran, MaintenanceOutcome.deferred(), False)
    ran = play(resume, resume.default_bound(), 5, exit_of(Optional[Int](0)))
    _check(ran, MaintenanceOutcome.succeeded(), False)


def test_the_call_reaches_the_launcher_as_given() raises:
    var clock = FakeClock()
    var launcher = ScriptedAdditive(clock, 0, exit_of(Optional[Int](0)))
    _ = play_with(launcher, clock, MaintenanceStep.drain(), "drain-now", _secs(90))
    var seen = launcher.seen()
    assert_equal(len(seen), 1)
    var args: List[String] = ["update-hook"]
    var want = Seen(
        "svc",
        "drain-now",
        args^,
        "/state/svc/params.toml",
        "/packages/svc/1.0.0/hook",
        "updater-svc-drain-3",
        _secs(90),
    )
    assert_equal(seen[0], want)


def test_a_last_line_over_the_limit_is_dropped() raises:
    var drain = MaintenanceStep.drain()
    var unbounded = drain.default_bound()
    var ran = play(drain, unbounded, 1, exit_with_line(75, repeat("a", LAST_LINE_MAX)))
    var got = _got(ran)
    assert_equal(got.outcome, MaintenanceOutcome.deferred())
    assert_true(got.exit.last_line == Optional[String](repeat("a", LAST_LINE_MAX)))

    ran = play(drain, unbounded, 1, exit_with_line(75, repeat("a", LAST_LINE_MAX + 1)))
    got = _got(ran)
    assert_equal(got.outcome, MaintenanceOutcome.deferred())
    assert_false(Bool(got.exit.last_line))

    ran = play(drain, unbounded, 1, exit_with_line(1, repeat("a", LAST_LINE_MAX + 1)))
    got = _got(ran)
    assert_equal(got.outcome, MaintenanceOutcome.failed())
    assert_false(Bool(got.exit.last_line))


def test_a_launch_error_is_answered_as_the_error_and_nothing_else_runs() raises:
    var ran = play_error(MaintenanceStep.drain(), _secs(60), 0, LaunchError.no_start("no such file"))
    assert_false(Bool(ran.exit))
    assert_equal(ran.error.value().kind, LaunchError.NO_START)
    assert_equal(ran.error.value().message, "no such file")
    assert_equal(len(ran.launcher.seen()), 1)
    assert_equal(len(ran.launcher.stops()), 0)
    assert_equal(ran.launcher.runs(), 0)

    var resume = MaintenanceStep.resume()
    ran = play_error(resume, resume.default_bound(), 0, LaunchError.launcher("the updater died"))
    assert_false(Bool(ran.exit))
    assert_equal(ran.error.value().kind, LaunchError.LAUNCHER)
    assert_equal(ran.error.value().message, "the updater died")
    assert_equal(len(ran.launcher.seen()), 1)
    assert_equal(len(ran.launcher.stops()), 0)
    assert_equal(ran.launcher.runs(), 0)


def test_each_maintenance_step_is_its_own_step_of_the_contract() raises:
    var drain = MaintenanceStep.drain()
    var resume = MaintenanceStep.resume()
    assert_true(drain.step() == Step.DRAIN)
    assert_true(resume.step() == Step.RESUME)
    assert_true(drain.step() != resume.step())


def test_a_second_launch_of_one_script_is_refused() raises:
    var clock = FakeClock()
    var launcher = ScriptedAdditive(clock, 0, exit_of(Optional[Int](0)))
    _ = play_with(launcher, clock, MaintenanceStep.drain(), "drain", _secs(60))
    var refused = String()
    try:
        _ = play_with(launcher, clock, MaintenanceStep.drain(), "drain", _secs(60))
    except e:
        refused = String(e)
    assert_equal(refused, "the launcher failed: one launch per script")
    assert_equal(len(launcher.seen()), 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
