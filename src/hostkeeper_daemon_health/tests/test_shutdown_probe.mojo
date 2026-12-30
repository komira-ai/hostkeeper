# =============================================================================
# test_shutdown_probe.mojo -- whether the system is going down at SIGTERM: systemd's state and queued jobs through a fake
# `systemctl`, OpenRC's runlevel from a scratch run directory, and a Mac's advisory answer. No real program runs.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/shutdown_probe.rs, whole (6 tests):
# a_stopping_system_is_going_down, a_queued_shutdown_job_is_going_down_and_nothing_else_is,
# a_job_line_of_another_shape_is_no_shutdown_job, a_systemctl_that_does_not_run_cannot_tell,
# openrc_is_going_down_while_changing_to_shutdown_or_reboot and a_mac_counts_every_sigterm.
# Not ported: none.
#
# Where the Mojo differs from the Rust, as `shutdown_probe.mojo` says: the Rust `FakeLaunchctl` is the observe package's
# `FakeCommandRunner`, whose argv carries the program (`SYSTEMCTL`), so the calls read `[SYSTEMCTL, ...arguments]`, and its errors
# read `there is no program to run` (no answer left) and `<program> did not finish within its deadline and was killed` (a timeout).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_observe.error import RunError
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.ports import CommandOutput
from hostkeeper_steps._sys import join, write_private

from hostkeeper_daemon_health.platform_kind import PlatformKind
from hostkeeper_daemon_health.shutdown_probe import (
    OPENRC_SOFTLEVEL,
    SYSTEMCTL,
    TARGET_SUFFIX,
    Advisory,
    GoingDown,
    Openrc,
    Systemd,
    for_platform,
    is_system_running,
    list_jobs,
    shutdown_job,
)
from hostkeeper_daemon_health.testing_scratch import Scratch


# A line of `systemctl list-jobs --no-legend` for `unit` (named less its `.target`) of `kind`.
def _job(id: Int, unit: String, kind: String) -> String:
    return String(id) + " " + unit + String(TARGET_SUFFIX) + " " + kind + " waiting\n"


# What `is-system-running` printed, with the exit status systemd gives for it.
def _state(text: String, code: Int) -> CommandOutput:
    return CommandOutput(Optional[Int32](Int32(code)), List[UInt8]((text + "\n").as_bytes()), False)


def _printed(text: String) -> CommandOutput:
    return CommandOutput(Optional[Int32](Int32(0)), List[UInt8](text.as_bytes()), False)


# The argv a run of `systemctl` with `args` is asked for.
def _argv(args: List[String]) -> List[String]:
    var out = List[String]()
    out.append(String(SYSTEMCTL))
    out.extend(args.copy())
    return out^


def _assert_calls(tool: FakeCommandRunner, *wanted: List[String]) raises:
    var calls = tool.calls()
    assert_equal(len(calls), len(wanted))
    for i in range(len(calls)):
        assert_equal(len(calls[i].argv), len(wanted[i]))
        for j in range(len(wanted[i])):
            assert_equal(calls[i].argv[j], wanted[i][j])


# The fake `systemctl` answering `running` for the state, and `jobs` for `list-jobs` when it is given.
def _tool(running: CommandOutput, jobs: Optional[CommandOutput]) -> FakeCommandRunner:
    var tool = FakeCommandRunner()
    tool.then(running.copy())
    if jobs:
        tool.then(jobs.value().copy())
    return tool^


# Proves `stopping` is going down whatever its exit status, and no job list is asked for then. Catches the state read from the
# exit status, which is non-zero for `stopping`.
def test_a_stopping_system_is_going_down() raises:
    var tool = _tool(_state("stopping", 1), Optional[CommandOutput]())
    var probe = Systemd(tool.copy())
    assert_equal(probe.going_down(), GoingDown.yes("the system is stopping"))
    _assert_calls(tool, _argv(is_system_running()))


# Proves a running or degraded system with a start job of the reboot, poweroff, halt or kexec target queued is going down, and
# with none, or only another job of those targets, is not. Catches a reboot queued but not yet stopping read as a daemon restart,
# or any job read as a shutdown.
def test_a_queued_shutdown_job_is_going_down_and_nothing_else_is() raises:
    var targets = List[String]()
    targets.append("reboot")
    targets.append("poweroff")
    targets.append("halt")
    targets.append("kexec")
    for i in range(len(targets)):
        var target = targets[i].copy()
        var jobs = _job(9, "multi-user", "start") + _job(10, target, "start")
        var probe = Systemd(_tool(_state("degraded", 1), Optional[CommandOutput](_printed(jobs))))
        assert_equal(probe.going_down(), GoingDown.yes("a start job of the " + target + " target is queued"))
    var jobs = _job(11, "reboot", "stop") + _job(12, "rescue", "start")
    var tool = _tool(_state("running", 0), Optional[CommandOutput](_printed(jobs)))
    var probe = Systemd(tool.copy())
    assert_equal(probe.going_down(), GoingDown.no("the system is running, with no shutdown job queued"))
    _assert_calls(tool, _argv(is_system_running()), _argv(list_jobs()))


# Proves a job list's lines are read by their second and third words: a short line, a unit with no `.target`, and an empty list
# find nothing. Catches a line of another shape read as a shutdown job, or a crash on it.
def test_a_job_line_of_another_shape_is_no_shutdown_job() raises:
    assert_false(Bool(shutdown_job("")))
    assert_false(Bool(shutdown_job("1\n")))
    assert_false(Bool(shutdown_job("1 reboot start waiting\n")))
    assert_false(Bool(shutdown_job(_job(2, "reboot", ""))))
    var found = shutdown_job(_job(3, "poweroff", "start"))
    assert_true(Bool(found))
    assert_equal(found.value(), "poweroff")


# Proves a `systemctl` that does not run, for either question, cannot tell. Catches a probe failure read as going down, which would
# write a marker a crash then hides behind.
def test_a_systemctl_that_does_not_run_cannot_tell() raises:
    var probe = Systemd(FakeCommandRunner())
    assert_equal(
        probe.going_down(),
        GoingDown.unknown("systemctl is-system-running did not run: there is no program to run"),
    )
    var tool = FakeCommandRunner()
    tool.then(_state("running", 0))
    tool.then_error(RunError.timed_out(String(SYSTEMCTL)))
    var timed_out = Systemd(tool^)
    assert_equal(
        timed_out.going_down(),
        GoingDown.unknown(
            "systemctl list-jobs --no-legend did not run: "
            + String(SYSTEMCTL)
            + " did not finish within its deadline and was killed"
        ),
    )


# Proves OpenRC changing to `shutdown` or `reboot` is going down, any other runlevel is not, and a run directory with no
# `softlevel` cannot tell; `for_platform` reads the directory given. Catches an Alpine host's restart of the daemon read as a
# shutdown, or the reverse.
def test_openrc_is_going_down_while_changing_to_shutdown_or_reboot() raises:
    var run = Scratch.new("probe-openrc")
    var probe = Openrc(run.path)
    var missing = probe.going_down()
    assert_equal(missing.kind, GoingDown.UNKNOWN, String(missing))
    assert_true(String(OPENRC_SOFTLEVEL) in missing.why, missing.why)
    var levels = List[String]()
    levels.append("shutdown")
    levels.append("reboot")
    for i in range(len(levels)):
        write_private(join(run.path, OPENRC_SOFTLEVEL), (levels[i] + "\n").as_bytes())
        assert_equal(probe.going_down(), GoingDown.yes("OpenRC is changing to the runlevel " + levels[i]))
    write_private(join(run.path, OPENRC_SOFTLEVEL), String("default").as_bytes())
    assert_equal(
        for_platform(PlatformKind.OPENRC, run.path).going_down(),
        GoingDown.no("OpenRC's runlevel is default"),
    )
    _ = run^


# Proves a Mac counts every SIGTERM, and `for_platform` gives it that probe; a Linux host's probe is made without running anything.
# Catches a Mac that never writes its advisory marker.
def test_a_mac_counts_every_sigterm() raises:
    var yes = GoingDown.yes("launchd sent SIGTERM (advisory on a Mac)")
    assert_equal(Advisory().going_down(), yes)
    var run = Scratch.new("probe-mac")
    assert_equal(for_platform(PlatformKind.MACOS, run.path).going_down(), yes)
    _ = for_platform(PlatformKind.LINUX, run.path)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
