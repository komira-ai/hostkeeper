# =============================================================================
# test_systemd_launcher_stop.mojo -- a step that the systemd step launcher stopped is reported with no exit code: systemd counts
# the `SIGTERM` of `systemctl stop` as a clean end of a service, so `systemd-run --wait` exits 0 for a hook stopped that way, and
# the launcher must still report a failed step. A stop of another unit, or one made before the run started, changes nothing of the
# run; an additive step is held to the same rules.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/systemd_stop.rs (5 tests), all in this file:
#
#   a_step_the_launcher_stopped_reports_no_exit_code
#   a_stop_of_another_unit_leaves_the_running_step_its_exit_code
#   a_stop_before_the_run_says_nothing_of_the_run
#   an_additive_step_the_launcher_stopped_reports_no_exit_code
#   a_stop_before_an_additive_step_says_nothing_of_it
#
# Deviations from the Rust:
#   * The Rust holds a `systemd-run` on a `Condvar` until a second thread has run `stop`, so that the stop arrives while the run is
#     under way. Here the double (testing_systemd) marks the stop during the run instead: with `stop_during` set, a run of
#     `systemd-run` inserts that unit into the launcher's `Stops` handle (what `stop` does first) before it answers, and the
#     unit is kept in `World.stopped`. The `systemctl` of that stop is not run, so what the Rust reads as `held.stops()` is
#     `World.stopped` for a stop during a run and a `Systemctl` line for a stop made before it. No thread and no wait.
#   * The Rust test names are prefixed with `test_`; the double answers `systemd-run` with exit 0 and `LAST_LINE` when nothing
#     is scripted, as the Rust `Spawns` does.
#   * The additive test makes one rig for each of the two stops, in two scratch directories, where the Rust loops.
# Not ported: nothing of the file.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Step
from hostkeeper_steps.launcher import Bound, StepExit

from hostkeeper_daemon.testing_systemd import Rig, step_call, uninstall_call

comptime LAST_LINE = '{"class":"release"}'
"""What `systemd-run --wait` prints for a hook the stop's `SIGTERM` ended."""


def _same(got: StepExit, want: StepExit) raises:
    assert_true(got == want, String(got) + " is not " + String(want))


def _answering(name: String) raises -> Rig:
    """A rig whose double answers a spawn with exit 0 and `LAST_LINE` when nothing is scripted."""
    var rig = Rig(name)
    rig.world[].default_out = String(LAST_LINE) + "\n"
    return rig^


# Proves a step that the launcher stopped while it ran reports no exit code (a failed step) though `systemd-run` exited 0, and
# keeps the last line; the stop is the one asked for; a second run under the same name that nobody stops is read by its own exit
# code again. Catches a step the dead-man stopped at its bound read as a success, or a mark of the stop that outlives its run.
def test_a_step_the_launcher_stopped_reports_no_exit_code() raises:
    var rig = _answering("sdl-stop-run")
    var hook = rig.file("hook", 0o755)
    var params = rig.scratch.join("params.toml")
    var unit = "updater-svc-cutover-7"
    var launcher = rig.launcher()
    rig.world[].stop_during = String(unit)
    var got = launcher.run(step_call(hook, params, unit, Step.CUTOVER, Bound(False, 600)))
    _same(got, StepExit(Optional[Int](), Optional[String](LAST_LINE), List[String]()))
    assert_equal(len(rig.world[].stopped), 1)
    assert_equal(rig.world[].stopped[0], unit)
    # The mark of that stop went with its run.
    rig.world[].stop_during = String()
    var again = launcher.run(step_call(hook, params, unit, Step.CUTOVER, Bound(False, 600)))
    assert_true(Bool(again.code) and again.code.value() == 0, String(again))
    _ = rig^


# Proves a stop of another unit while a step runs leaves the step its exit code as `systemd-run` gave it, and the stop is the one
# asked for. Catches a stop marked on every unit, or by a name the run does not have.
def test_a_stop_of_another_unit_leaves_the_running_step_its_exit_code() raises:
    var rig = _answering("sdl-stop-other")
    var hook = rig.file("hook", 0o755)
    var params = rig.scratch.join("params.toml")
    rig.world[].stop_during = "updater-other-cutover-7"
    var got = rig.launcher().run(step_call(hook, params, "updater-svc-cutover-7", Step.CUTOVER, Bound(False, 600)))
    assert_true(Bool(got.code) and got.code.value() == 0, String(got))
    assert_equal(len(rig.world[].stopped), 1)
    assert_equal(rig.world[].stopped[0], "updater-other-cutover-7")
    _ = rig^


# Proves a stop made before a run (the resume stops the unit it finds running, then runs the step again under the same name) is
# not carried over to that run: the new run is read by its own exit code and last line, and the stop is one `systemctl stop`.
# Catches a stop from before a run that makes the run's success read as a failure.
def test_a_stop_before_the_run_says_nothing_of_the_run() raises:
    var rig = _answering("sdl-stop-before")
    var hook = rig.file("hook", 0o755)
    var params = rig.scratch.join("params.toml")
    var unit = "updater-svc-cutover-7"
    var launcher = rig.launcher()
    launcher.stop(unit)
    var got = launcher.run(step_call(hook, params, unit, Step.CUTOVER, Bound(False, 600)))
    _same(got, StepExit(Optional[Int](0), Optional[String](LAST_LINE), List[String]()))
    var lines = rig.lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], "Systemctl stop --system " + unit)
    assert_equal(len(rig.world[].stopped), 0)
    _ = rig^


# One run of the additive `uninstall` unstopped (so that a launcher that runs no additive step fails here), then one while `stop`
# stops the unit `stop`; the exit code is `want_stopped` -> none, else 0.
def _additive_stopped(name: String, stop: String, want_stopped: Bool) raises:
    var rig = _answering(name)
    var hook = rig.file("hook", 0o755)
    var params = rig.scratch.join("params.toml")
    var unit = "updater-svc-uninstall-3"
    var launcher = rig.launcher()
    var first = launcher.run_additive(uninstall_call(hook, params, unit, Bound(False, 600)))
    assert_true(Bool(first.code) and first.code.value() == 0, String(first))
    rig.world[].stop_during = stop.copy()
    var got = launcher.run_additive(uninstall_call(hook, params, unit, Bound(False, 600)))
    var code = Optional[Int]()
    if not want_stopped:
        code = Optional[Int](0)
    _same(got, StepExit(code^, Optional[String](LAST_LINE), List[String]()))
    assert_equal(len(rig.world[].stopped), 1)
    assert_equal(rig.world[].stopped[0], stop)
    _ = rig^


# Proves an additive step the launcher stopped while it ran reports no exit code and keeps its last line, as a step does, and a
# stop of another unit while it runs leaves it its exit code. Each launcher first runs the step once unstopped, read by its exit
# code. Catches an uninstall the dead-man or an abort stopped read as a success.
def test_an_additive_step_the_launcher_stopped_reports_no_exit_code() raises:
    _additive_stopped("sdl-stop-additive-own", "updater-svc-uninstall-3", True)
    _additive_stopped("sdl-stop-additive-other", "updater-other-uninstall-3", False)


# Proves the stop an uninstall makes of its unit just before it runs it (a unit of that name left by a daemon that died
# mid-uninstall) is not carried over to the run: the uninstall is read by its own exit code and last line, after one `systemctl
# stop`. Catches a hook that succeeded reported as failed.
def test_a_stop_before_an_additive_step_says_nothing_of_it() raises:
    var rig = _answering("sdl-stop-before-additive")
    var hook = rig.file("hook", 0o755)
    var params = rig.scratch.join("params.toml")
    var unit = "updater-svc-uninstall-3"
    var launcher = rig.launcher()
    launcher.stop(unit)
    var got = launcher.run_additive(uninstall_call(hook, params, unit, Bound(False, 600)))
    _same(got, StepExit(Optional[Int](0), Optional[String](LAST_LINE), List[String]()))
    var lines = rig.lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], "Systemctl stop --system " + unit)
    assert_equal(len(rig.world[].stopped), 0)
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
