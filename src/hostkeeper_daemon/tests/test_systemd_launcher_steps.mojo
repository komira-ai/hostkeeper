# =============================================================================
# test_systemd_launcher_steps.mojo -- the systemd step launcher over a scripted spawner: the unit name of a step, the refusals of
# a hook that cannot start, how the end of `systemd-run` is read as a step's exit, the stop, and the programs of the host.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/systemd.rs (13 tests). Where each Rust test is held:
#
#   the_command_is_exactly_the_documented_line ........................ test_systemd_command_lines.mojo, same name
#   the_hook_args_are_given_before_the_step ........................... test_systemd_command_lines.mojo, same name
#   the_only_property_is_runtime_max_sec .............................. test_systemd_command_lines.mojo,
#                                                                       test_the_unit_line_orders_flags_properties_options_and_rest and
#                                                                       test_the_runtime_max_sec_is_the_seconds_or_infinity
#   a_bounded_step_sets_runtime_max_sec_to_its_timeout ................ test_systemd_command_lines.mojo,
#                                                                       test_the_runtime_max_sec_is_the_seconds_or_infinity
#   an_unbounded_prepare_sets_runtime_max_sec_infinity ................ test_systemd_command_lines.mojo,
#                                                                       test_the_runtime_max_sec_is_the_seconds_or_infinity
#   a_relative_executable_or_params_path_is_refused ................... test_systemd_command_lines.mojo, same name
#   the_unit_name_carries_service_step_and_generation ................. this file
#   a_missing_hook_executable_is_no_start_and_a_failed_spawn_is_a_launcher_error ... this file
#   the_exit_and_last_line_of_systemd_run_are_the_step_exit ........... this file
#   a_launcher_with_no_log_still_gives_the_step_exit .................. this file
#   stop_names_the_unit_and_treats_an_unloaded_unit_as_stopped ........ this file
#   stop_reports_any_other_failure .................................... this file
#   the_host_launcher_runs_the_host_programs .......................... this file (the spawner's own files are also held by
#                                                                       test_systemd_spawn_process.mojo)
#
# The further cases written for the Mojo port are in test_systemd_launcher_runs.mojo.
#
# Deviations from the Rust:
#   * The Rust test names are prefixed with `test_`. The spawner is the scripted double of testing_systemd (a recorder that
#     answers in order, which can also answer with the error of a program that could not be run), and it records a line as
#     `<Program> <arguments joined by a space>`, where the Rust compares the `Vec<String>` of the arguments.
#   * The Rust log is a closure; here it is `Kept`, a `StepLog` that keeps each unit and the bytes of both streams.
#   * The error of a spawn that failed is `IoError.other("no such program")`, as Rust's `io::Error::other`.
#   * `the_only_property_is_runtime_max_sec` is not ported again: its subject is the pure `unit_line`, whose tests are in
#     test_systemd_command_lines.mojo.
# Not ported: nothing of the file.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Step
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.launcher import Bound, LaunchError, StepExit
from hostkeeper_steps.record import unit_name
from hostkeeper_steps.step_log import NoLog

from hostkeeper_daemon.systemd_command import EXIT_NOT_LOADED, SYSTEMCTL_PATH, SYSTEMD_RUN, Program, command
from hostkeeper_daemon.systemd_launcher import SystemdLauncher
from hostkeeper_daemon.systemd_spawn import SystemdRunProcess
from hostkeeper_daemon.testing_systemd import (
    Fake,
    Kept,
    Rig,
    joined,
    run_error,
    step_call,
    stop_error,
    text,
)

comptime PARAMS = "/var/lib/state/svc/params.toml"
"""The params file every call names."""


def _no_strings() -> List[String]:
    return List[String]()


def _same(got: StepExit, want: StepExit) raises:
    assert_true(got == want, String(got) + " is not " + String(want))


# Proves a unit name is `updater-svc-<step>-7` for every step, the same on every call, and it is the `--unit=` of the line. Catches
# a unit name a resume cannot find.
def test_the_unit_name_carries_service_step_and_generation() raises:
    for step in Step.all():
        var name = unit_name("svc", step, 7)
        assert_equal(name, "updater-svc-" + String(step) + "-7")
        assert_equal(unit_name("svc", step, 7), name)
        var got = command(step_call("/r/hook", PARAMS, name, step, Bound(False, 5)))
        assert_equal(got[5], "--unit=" + name)


# Proves a hook that is missing, is not executable or is not a file (a directory) is a hook that cannot start (`<path>: <error>`,
# `<path> is not an executable file`) and nothing is spawned, while a `systemd-run` that cannot be run is the launcher's failure
# (`SystemdRun could not be run: <error>`) after one spawn. Catches the two failures confused, which would let the runner try the
# previous release's `rollback` for a launcher that failed.
def test_a_missing_hook_executable_is_no_start_and_a_failed_spawn_is_a_launcher_error() raises:
    var rig = Rig("sdl-steps-nostart")
    var hook = rig.file("hook", 0o755)
    var plain = rig.file("plain", 0o644)
    var missing = rig.scratch.join("missing")
    var unit = unit_name("svc", Step.ROLLBACK, 2)
    var launcher = rig.launcher()
    var cases = List[String]()
    cases.append(missing)
    cases.append(plain)
    cases.append(rig.scratch.path)
    for i in range(len(cases)):
        var path = cases[i]
        var want = path + " is not an executable file"
        if i == 0:
            want = path + ": " + String(IoError.os(2))
        var err = run_error(launcher, step_call(path, PARAMS, unit, Step.ROLLBACK, Bound(False, 5)))
        assert_true(err == LaunchError.no_start(want), String(err))
    assert_equal(len(rig.lines()), 0)

    rig.reply_error(IoError.other("no such program"))
    var failed = run_error(launcher, step_call(hook, PARAMS, unit, Step.ROLLBACK, Bound(False, 5)))
    assert_true(failed == LaunchError.launcher("SystemdRun could not be run: no such program"), String(failed))
    assert_equal(len(rig.lines()), 1)
    _ = rig^


# Proves the exit code of `systemd-run`, the last line of standard output that is not blank and the end of standard error are the
# step's exit (a run killed by a signal has no code, no line and no tail), the line spawned is the line of the step, both times,
# and the log is given the unit and the bytes of both streams of the first run. Catches an exit or a last line that does not reach
# the runner, a step line that is not what is spawned, or a log that is not given what was captured.
def test_the_exit_and_last_line_of_systemd_run_are_the_step_exit() raises:
    var rig = Rig("sdl-steps-exit")
    var hook = rig.file("hook", 0o755)
    var unit = unit_name("svc", Step.VERIFY, 4)
    var out = 'checking\n{"retry_after_secs":30}\n'
    rig.reply(Optional[Int](75), out, "a warning\n")
    rig.reply(Optional[Int](), "", "")
    var log = Kept()
    var launcher = rig.logged(log)
    var step = step_call(hook, PARAMS, unit, Step.VERIFY, Bound(False, 30))
    var first = List[String]()
    first.append("a warning")
    _same(
        launcher.run(step),
        StepExit(Optional[Int](75), Optional[String]('{"retry_after_secs":30}'), first^),
    )
    _same(launcher.run(step), StepExit(Optional[Int](), Optional[String](), List[String]()))
    var want = "SystemdRun " + joined(command(step))
    var lines = rig.lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], want)
    assert_equal(lines[1], want)
    assert_equal(len(log.units[]), 2)
    assert_equal(log.units[][0], unit)
    assert_equal(text(log.stderr[][0]), "a warning\n")
    assert_equal(text(log.stdout[][0]), out)
    _ = rig^


# Proves a launcher built with no log still gives the exit code and the last line of `systemd-run` as the step's exit, after one
# spawn. Catches a launcher without a log that loses the step's exit.
def test_a_launcher_with_no_log_still_gives_the_step_exit() raises:
    var rig = Rig("sdl-steps-no-log")
    var hook = rig.file("hook", 0o755)
    var unit = unit_name("svc", Step.CLEANUP, 2)
    rig.reply(Optional[Int](0), '{"reason":"tidy"}\n', "")
    var got = SystemdLauncher[Fake, NoLog].new(Fake(rig.world)).run(step_call(hook, PARAMS, unit, Step.CLEANUP, Bound(False, 60)))
    _same(got, StepExit(Optional[Int](0), Optional[String]('{"reason":"tidy"}'), _no_strings()))
    assert_equal(len(rig.lines()), 1)
    _ = rig^


# Proves a stop runs `systemctl stop --system <unit>` for the unit it is given, and exit 0 and exit 5 (`EXIT_NOT_LOADED`, the unit
# is not loaded) are both stopped. Catches a stop that names another unit, or reads a unit that is not loaded as a failure.
def test_stop_names_the_unit_and_treats_an_unloaded_unit_as_stopped() raises:
    assert_equal(EXIT_NOT_LOADED, 5)
    var rig = Rig("sdl-steps-stop-names")
    rig.reply(Optional[Int](0), "", "")
    rig.reply(
        Optional[Int](EXIT_NOT_LOADED),
        "",
        "Failed to stop updater-svc-verify-9.service: Unit updater-svc-verify-9.service not loaded.\n",
    )
    var launcher = rig.launcher()
    launcher.stop("updater-svc-cutover-3")
    launcher.stop("updater-svc-verify-9")
    var lines = rig.lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], "Systemctl stop --system updater-svc-cutover-3")
    assert_equal(lines[1], "Systemctl stop --system updater-svc-verify-9")
    _ = rig^


# Proves any other end of `systemctl stop` is the launcher's failure carrying what it said: exit 1 with its trimmed standard
# error, a `systemctl` killed by a signal (`None`, nothing to say), and a `systemctl` that could not be run
# (`Systemctl could not be run: <error>`). Catches a failed stop that is swallowed.
def test_stop_reports_any_other_failure() raises:
    var rig = Rig("sdl-steps-stop-fails")
    rig.reply(Optional[Int](1), "", "Failed to stop updater-svc-cleanup-2.service: Access denied\n")
    rig.reply(Optional[Int](), "", "")
    rig.reply_error(IoError.other("no such program"))
    var launcher = rig.launcher()
    var unit = "updater-svc-cleanup-2"
    var one = stop_error(launcher, unit)
    var two = stop_error(launcher, unit)
    var three = stop_error(launcher, unit)
    assert_equal(one.kind, LaunchError.LAUNCHER)
    assert_equal(
        one.message,
        "systemctl stop updater-svc-cleanup-2 exited with Some(1): Failed to stop updater-svc-cleanup-2.service: Access denied",
    )
    assert_equal(two.kind, LaunchError.LAUNCHER)
    assert_equal(two.message, "systemctl stop updater-svc-cleanup-2 exited with None: ")
    assert_equal(three.kind, LaunchError.LAUNCHER)
    assert_equal(three.message, "Systemctl could not be run: no such program")
    assert_equal(len(rig.lines()), 3)
    _ = rig^


# Proves the host's spawner runs `/usr/bin/systemd-run` for `systemd-run` and `/usr/bin/systemctl` for `systemctl`, the two
# constants are those paths, and the launcher of the host is built without starting anything. Catches a host launcher that runs
# other programs than the host's.
def test_the_host_launcher_runs_the_host_programs() raises:
    var host = SystemdRunProcess.system()
    assert_equal(host.program(Program.SYSTEMD_RUN), String(SYSTEMD_RUN))
    assert_equal(host.program(Program.SYSTEMCTL), String(SYSTEMCTL_PATH))
    assert_equal(String(SYSTEMD_RUN), "/usr/bin/systemd-run")
    assert_equal(String(SYSTEMCTL_PATH), "/usr/bin/systemctl")
    var launcher = SystemdLauncher[SystemdRunProcess, NoLog].system()
    assert_equal(launcher.spawner.program(Program.SYSTEMD_RUN), "/usr/bin/systemd-run")
    assert_equal(launcher.spawner.program(Program.SYSTEMCTL), "/usr/bin/systemctl")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
