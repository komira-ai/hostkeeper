# =============================================================================
# test_systemd_launcher_additive.mojo -- an additive step (the hook's `uninstall`, a `drain`, a `[hook] boot` step) on the systemd
# step launcher over a scripted spawner: its `systemd-run` line, its refusals, and the exit and last line it gives.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/systemd_additive.rs (4 tests), all in this file:
#
#   the_additive_step_runs_in_its_bounded_transient_unit
#   a_drain_runs_unbounded_or_to_its_deadline
#   a_hook_that_cannot_run_is_refused_before_anything_is_spawned
#   the_exit_and_last_line_of_systemd_run_are_the_additive_step_exit
#
# The pure line of an additive step is also held by test_systemd_command_lines.mojo
# (test_an_additive_command_is_the_hook_args_the_step_and_the_params, test_an_additive_command_refuses_relative_paths); the
# further cases written for the Mojo port are in test_systemd_launcher_runs.mojo.
#
# Deviations from the Rust:
#   * The Rust test names are prefixed with `test_`. The spawner is the scripted double of testing_systemd, which records a line as
#     `<Program> <arguments joined by a space>`, where the Rust compares the `Vec<String>` of the arguments.
#   * The Rust log is a closure; here it is `Kept`, a `StepLog` that keeps each unit and the bytes of both streams.
#   * The error of a spawn that failed is `IoError.other("no such program")`, as Rust's `io::Error::other`.
#   * The params file is a path in the scratch directory that is never written, as in the Rust.
# Not ported: nothing of the file.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.launcher import AdditiveCall, Bound, LaunchError, StepExit

from hostkeeper_daemon.systemd_command import additive_command
from hostkeeper_daemon.testing_systemd import (
    Kept,
    Rig,
    additive_error,
    joined,
    line,
    one,
    text,
    uninstall_call,
)

comptime UNIT = "updater-svc-uninstall-4"
"""The unit of the runs the tests make."""


def _same(got: StepExit, want: StepExit) raises:
    assert_true(got == want, String(got) + " is not " + String(want))


def _drain(hook: String, params: String, bound: Bound) -> AdditiveCall:
    """A `drain` of `svc` through `hook` and the hook argument `update-hook`, in `UNIT`."""
    return AdditiveCall("svc", "drain", one("update-hook"), params, hook, String(UNIT), bound)


def _ok(rig: Rig, count: Int):
    """The next `count` spawns each answer an end with code 0 that wrote `{}`."""
    for _ in range(count):
        rig.reply(Optional[Int](0), "{}\n", "")


# Proves an additive step is run with the line the documented one is: the hook command's own arguments before the step's name and
# `--params <file>` after it; `RuntimeMaxSec=` is the step's bound and `infinity` for an unbounded one; a hook command with no
# arguments gives the step's name right after the executable; and `additive_command` gives the same line as the run. Catches an
# additive step not run, or run with other arguments, another unit or another bound.
def test_the_additive_step_runs_in_its_bounded_transient_unit() raises:
    var rig = Rig("sdl-additive-line")
    var hook = rig.file("hook", 0o755)
    var params = rig.scratch.join("params.toml")
    _ok(rig, 3)
    var launcher = rig.launcher()
    _ = launcher.run_additive(uninstall_call(hook, params, String(UNIT), Bound(False, 60), one("update-hook")))
    _ = launcher.run_additive(uninstall_call(hook, params, String(UNIT), Bound.unbounded(), one("update-hook")))
    _ = launcher.run_additive(uninstall_call(hook, params, String(UNIT), Bound(False, 5)))
    var with_hook = "update-hook uninstall --params " + params
    var lines = rig.lines()
    assert_equal(len(lines), 3)
    assert_equal(lines[0], line(UNIT, "60", hook, with_hook))
    assert_equal(lines[1], line(UNIT, "infinity", hook, with_hook))
    assert_equal(lines[2], line(UNIT, "5", hook, "uninstall --params " + params))
    var made = additive_command(uninstall_call(hook, params, String(UNIT), Bound(False, 60), one("update-hook")))
    assert_equal("SystemdRun " + joined(made), lines[0])
    _ = rig^


# Proves a `drain` with no deadline is the documented line with `RuntimeMaxSec=infinity`, one with a deadline of 5400 seconds is
# the same line with `RuntimeMaxSec=5400`, and the run and `additive_command` agree. Catches a maintenance `drain` given a bound it
# was not asked for.
def test_a_drain_runs_unbounded_or_to_its_deadline() raises:
    var rig = Rig("sdl-additive-drain")
    var hook = rig.file("hook", 0o755)
    var params = rig.scratch.join("params.toml")
    _ok(rig, 2)
    var launcher = rig.launcher()
    _ = launcher.run_additive(_drain(hook, params, Bound.unbounded()))
    _ = launcher.run_additive(_drain(hook, params, Bound(False, 5400)))
    var rest = "update-hook drain --params " + params
    var lines = rig.lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], line(UNIT, "infinity", hook, rest))
    assert_equal(lines[1], line(UNIT, "5400", hook, rest))
    assert_equal("SystemdRun " + joined(additive_command(_drain(hook, params, Bound.unbounded()))), lines[0])
    assert_equal("SystemdRun " + joined(additive_command(_drain(hook, params, Bound(False, 5400)))), lines[1])
    _ = rig^


# Proves a relative executable and a relative params file are the launcher's failure naming the path, a missing hook and one that
# is not executable are a hook that cannot start, each before anything is spawned, and a spawn that fails is the launcher's
# failure. Catches an additive step started from a hook or params file that cannot be used.
def test_a_hook_that_cannot_run_is_refused_before_anything_is_spawned() raises:
    var rig = Rig("sdl-additive-refused")
    var hook = rig.file("hook", 0o755)
    var plain = rig.file("plain", 0o644)
    var params = rig.scratch.join("params.toml")
    var missing = rig.scratch.join("missing")
    var launcher = rig.launcher()
    var relative_exe = additive_error(launcher, uninstall_call("bin/hook", params, String(UNIT), Bound(False, 5)))
    assert_true(
        relative_exe == LaunchError.launcher('the hook executable "bin/hook" is not an absolute path'), String(relative_exe)
    )
    var relative_params = additive_error(launcher, uninstall_call(hook, "params.toml", String(UNIT), Bound(False, 5)))
    assert_true(
        relative_params == LaunchError.launcher('the params file "params.toml" is not an absolute path'),
        String(relative_params),
    )
    var gone = additive_error(launcher, uninstall_call(missing, params, String(UNIT), Bound(False, 5)))
    assert_true(gone == LaunchError.no_start(missing + ": " + String(IoError.os(2))), String(gone))
    var not_run = additive_error(launcher, uninstall_call(plain, params, String(UNIT), Bound(False, 5)))
    assert_true(not_run == LaunchError.no_start(plain + " is not an executable file"), String(not_run))
    assert_equal(len(rig.lines()), 0)

    rig.reply_error(IoError.other("no such program"))
    var failed = additive_error(launcher, uninstall_call(hook, params, String(UNIT), Bound(False, 5)))
    assert_true(failed == LaunchError.launcher("SystemdRun could not be run: no such program"), String(failed))
    _ = rig^


# Proves the exit code of `systemd-run` (none for a hook killed by a signal) and the last line the hook printed are the step's
# exit whether it succeeded or failed, the standard error tail is kept for a run that wrote one, the log is given the hook's
# standard error under the step's unit once per run, and a launcher with no log gives the same exit. Catches the hook's exit, last
# line or log lost.
def test_the_exit_and_last_line_of_systemd_run_are_the_additive_step_exit() raises:
    var rig = Rig("sdl-additive-exit")
    var hook = rig.file("hook", 0o755)
    var params = rig.scratch.join("params.toml")
    rig.reply(Optional[Int](0), 'working\n{"detail":"removed"}\n', "svc: uninstall ok\n")
    rig.reply(Optional[Int](1), '{"reason":"busy"}\n', "")
    rig.reply(Optional[Int](), "", "")
    var log = Kept()
    var launcher = rig.logged(log)
    var call = uninstall_call(hook, params, String(UNIT), Bound(False, 5))
    _same(
        launcher.run_additive(call),
        StepExit(Optional[Int](0), Optional[String]('{"detail":"removed"}'), one("svc: uninstall ok")),
    )
    _same(
        launcher.run_additive(call),
        StepExit(Optional[Int](1), Optional[String]('{"reason":"busy"}'), List[String]()),
    )
    _same(launcher.run_additive(call), StepExit(Optional[Int](), Optional[String](), List[String]()))
    assert_equal(len(log.units[]), 3)
    assert_equal(len(log.stderr[]), 3)
    for i in range(3):
        assert_equal(log.units[][i], String(UNIT))
    assert_equal(text(log.stderr[][0]), "svc: uninstall ok\n")
    assert_equal(text(log.stderr[][1]), "")
    assert_equal(text(log.stderr[][2]), "")

    rig.reply(Optional[Int](3), "x\n", "")
    _same(
        rig.launcher().run_additive(call),
        StepExit(Optional[Int](3), Optional[String]("x"), List[String]()),
    )
    assert_equal(len(log.units[]), 3)
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
