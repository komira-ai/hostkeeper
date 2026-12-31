# =============================================================================
# test_linux_rebooter.mojo -- the reboot of a Linux host: `systemctl reboot` under systemd, OpenRC's `reboot` under OpenRC, over a
# scripted program.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_linux/rebooter_tests.rs (five of its six; `only_the_linux_platforms_have_a_
# reboot` needs the daemon's `HostPlatform` and is a test of `hostkeeper_daemon`, test_maintenance_rebooter_platform.mojo) and two
# new tests for what the port adds (`MaybeRebooter`, `host_rebooter_*`).
#
# Deviations from the Rust: the program is part of the rebooter and of each recorded call (`ToolCall(program, args, deadline)`),
# so the tests also assert the program and the deadline of the call.
#
# Tests:
#   test_systemd_runs_systemctl_reboot_once  -- under systemd the reboot runs `/usr/bin/systemctl reboot`, bounded by sixty
#       seconds, once, and succeeds on exit 0. Catches a second call, a changed program or argument, an unbounded reboot.
#   test_openrc_runs_reboot_once_with_no_arguments  -- under OpenRC the reboot runs `/sbin/reboot` with no arguments, once.
#       Catches an argument given to OpenRC's reboot.
#   test_a_failed_systemctl_names_its_exit_and_first_stderr_line  -- a `systemctl` that exits 1 fails the reboot naming the step,
#       the exit and the first line of its standard error. Catches a refused reboot reported as asked for, so the run waits for a
#       reboot that never comes.
#   test_a_failed_openrc_reboot_names_its_exit  -- an OpenRC `reboot` that exits 2 with nothing on its standard error fails with
#       the step and the exit alone. Catches an empty second part left after the colon.
#   test_a_program_that_does_not_run_or_does_not_end_fails_the_reboot  -- a program that cannot be started and one that does not
#       end by its deadline each fail the reboot naming the step. Catches a reboot taken as asked for when nothing ran.
#   test_a_maybe_rebooter_reboots_through_what_it_holds_and_is_not_wired_when_empty  -- a `MaybeRebooter` holding a rebooter runs
#       it; an empty one raises `RebootError.not_wired()` and runs nothing. Catches a host with no reboot (the Mac until its own
#       install) that reports a reboot it did not ask for.
#   test_host_rebooters_build_their_programs  -- the two constants, the deadline, and the program, step name and arguments of
#       `host_rebooter_systemd` and `host_rebooter_openrc` (nothing is run). Catches a changed program path or a changed step
#       name, which is in the failed reboot's text.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_maintenance.hook_ports import RebootError, Rebooter
from hostkeeper_daemon_maintenance.linux_rebooter import (
    HostRebooter,
    MaybeRebooter,
    REBOOT,
    REBOOT_DEADLINE_SECS,
    SYSTEMCTL,
    host_rebooter_openrc,
    host_rebooter_systemd,
)
from hostkeeper_daemon_maintenance.testing_linux import UNSCRIPTED, assert_call
from hostkeeper_daemon_maintenance.tool_runner import FakeToolRunner, ToolFailure, ToolOutput


# The failure of a reboot that must fail; one that succeeded stops the test.
def _failure[R: Rebooter](rebooter: R) raises -> RebootError:
    try:
        rebooter.reboot()
    except e:
        return e.copy()
    raise Error("the reboot succeeded, a failure was expected")


def test_systemd_runs_systemctl_reboot_once() raises:
    var tool = FakeToolRunner()
    tool.always(ToolOutput.success(""))
    var rebooter = HostRebooter[FakeToolRunner].systemd(tool.copy())
    rebooter.reboot()
    var calls = tool.calls()
    assert_equal(len(calls), 1)
    var args: List[String] = ["reboot"]
    assert_call(calls[0], "/usr/bin/systemctl", args, 60)


def test_openrc_runs_reboot_once_with_no_arguments() raises:
    var tool = FakeToolRunner()
    tool.always(ToolOutput.success(""))
    var rebooter = HostRebooter[FakeToolRunner].openrc(tool.copy())
    rebooter.reboot()
    var calls = tool.calls()
    assert_equal(len(calls), 1)
    assert_call(calls[0], "/sbin/reboot", List[String](), 60)


def test_a_failed_systemctl_names_its_exit_and_first_stderr_line() raises:
    var tool = FakeToolRunner()
    tool.always(ToolOutput.exit(1, "Failed to reboot: Access denied\nsecond line\n"))
    assert_equal(
        _failure(HostRebooter[FakeToolRunner].systemd(tool.copy())),
        RebootError.failed("systemctl reboot failed with exit code 1: Failed to reboot: Access denied"),
    )


def test_a_failed_openrc_reboot_names_its_exit() raises:
    var tool = FakeToolRunner()
    tool.always(ToolOutput.exit(2, ""))
    assert_equal(
        _failure(HostRebooter[FakeToolRunner].openrc(tool.copy())),
        RebootError.failed("reboot failed with exit code 2"),
    )


def test_a_program_that_does_not_run_or_does_not_end_fails_the_reboot() raises:
    var unscripted = HostRebooter[FakeToolRunner].systemd(FakeToolRunner())
    assert_equal(_failure(unscripted), RebootError.failed("systemctl reboot " + String(UNSCRIPTED)))
    var slow = FakeToolRunner()
    slow.always_failure(ToolFailure.timed_out())
    assert_equal(
        _failure(HostRebooter[FakeToolRunner].systemd(slow.copy())),
        RebootError.failed("systemctl reboot did not finish within its deadline"),
    )


def test_a_maybe_rebooter_reboots_through_what_it_holds_and_is_not_wired_when_empty() raises:
    var tool = FakeToolRunner()
    tool.always(ToolOutput.success(""))
    var inner = HostRebooter[FakeToolRunner].systemd(tool.copy())
    var held = MaybeRebooter[FakeToolRunner](Optional[HostRebooter[FakeToolRunner]](inner^))
    held.reboot()
    assert_equal(len(tool.calls()), 1)
    var empty = MaybeRebooter[FakeToolRunner](Optional[HostRebooter[FakeToolRunner]]())
    assert_equal(_failure(empty), RebootError.not_wired())
    assert_equal(len(tool.calls()), 1)


def test_host_rebooters_build_their_programs() raises:
    assert_equal(SYSTEMCTL, "/usr/bin/systemctl")
    assert_equal(REBOOT, "/sbin/reboot")
    assert_equal(REBOOT_DEADLINE_SECS, UInt64(60))
    var systemd = host_rebooter_systemd()
    assert_equal(systemd.program, "/usr/bin/systemctl")
    assert_equal(systemd.what, "systemctl reboot")
    var reboot_args: List[String] = ["reboot"]
    assert_equal(systemd.args, reboot_args)
    var openrc = host_rebooter_openrc()
    assert_equal(openrc.program, "/sbin/reboot")
    assert_equal(openrc.what, "reboot")
    assert_true(len(openrc.args) == 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
