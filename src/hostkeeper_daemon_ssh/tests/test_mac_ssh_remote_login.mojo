# =============================================================================
# test_mac_ssh_remote_login.mojo -- Remote Login on a Mac: sshd's job looked at, enabled and bootstrapped only when it is not loaded.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-daemon/src/mac_ssh_tests.rs about `ensure_remote_login`: the three programs are scripted
# tools (`ArgsToolRunner`, held by `MacRig` of testing_tools), and the tests assert the exact arguments each step runs them with
# and the lines it logs. Nothing of a real Mac is touched.
#
# Ported: a_loaded_sshd_is_left_alone, an_sshd_that_is_not_loaded_is_enabled_and_bootstrapped,
# an_sshd_that_is_still_not_loaded_is_an_error, a_failing_enable_or_bootstrap_stops_the_steps,
# a_launchctl_that_cannot_be_run_is_an_error.
# Not ported: nothing of this group. The other tests of mac_ssh_tests.rs are in test_mac_ssh_access.mojo.
#
# Deviations from the Rust: a tool with no answer for a call fails with `no answer` (testing_tools), where the Rust fake says `the
# fake has no answer`, so the reason of the bootstrap that cannot be run ends with that text. A `launchctl` that times out is
# `ToolFailure.timed_out()` (the Rust `LaunchctlError::TimedOut { args }`).
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_maintenance.tool_runner import ToolFailure, ToolOutput

from hostkeeper_daemon_ssh.mac_ssh import MacSshError
from hostkeeper_daemon_ssh.testing_tools import (
    LOADED,
    MacRig,
    bootstrap_args,
    enable_args,
    enabled,
    not_loaded,
    print_args,
)


def _same(actual: List[List[String]], expected: List[List[String]]) raises:
    """Asserts the calls made are the ones expected, each list of arguments in order."""
    assert_equal(len(actual), len(expected))
    for i in range(len(expected)):
        assert_equal(actual[i], expected[i])


def _remote_login(error: MacSshError, reason: String) raises:
    """Asserts `error` is a Remote Login error with `reason`, reading as `Remote Login is not on: <reason>`."""
    assert_equal(error.kind, MacSshError.REMOTE_LOGIN)
    assert_equal(error.reason, reason)
    assert_equal(String(error), "Remote Login is not on: " + reason)


# Proves a loaded sshd job leaves Remote Login alone: only `launchctl print` runs, nothing is logged. Catches a step that enables or
# bootstraps a job that is already loaded, or logs a change that was not made.
def test_a_loaded_sshd_is_left_alone() raises:
    var rig = MacRig()
    rig.launchctl.always(print_args(), ToolOutput.success(LOADED))
    rig.remote_login()
    _same(rig.launchctl.arg_lists(), [print_args()])
    assert_equal(len(rig.lines()), 0)


# Proves sshd's job that is not loaded is enabled and bootstrapped, then looked at again, with exactly these arguments and in this
# order, and the change is logged; `systemsetup` is never run. Catches arguments or an order that differ, a missing second look, and
# a change that is not logged.
def test_an_sshd_that_is_not_loaded_is_enabled_and_bootstrapped() raises:
    var rig = MacRig()
    rig.launchctl.on(print_args(), not_loaded())
    rig.launchctl.on(print_args(), ToolOutput.success(LOADED))
    rig.launchctl.always(enable_args(), ToolOutput.success(""))
    rig.launchctl.always(bootstrap_args(), ToolOutput.success(""))
    rig.remote_login()
    _same(rig.launchctl.arg_lists(), [print_args(), enable_args(), bootstrap_args(), print_args()])
    assert_equal(
        rig.lines(),
        [String("ssh: Remote Login turned on (launchctl enable and bootstrap of system/com.openssh.sshd)")],
    )


# Proves an sshd that is still not loaded after its enable and bootstrap is an error that names the step and its exit code, and
# nothing is logged as done. Catches a step that reports success without looking again, and a reason that leaves out the step or
# the first line of the standard error.
def test_an_sshd_that_is_still_not_loaded_is_an_error() raises:
    var rig = MacRig()
    rig.launchctl.always(print_args(), not_loaded())
    rig.launchctl.always(enable_args(), ToolOutput.success(""))
    rig.launchctl.always(bootstrap_args(), ToolOutput.success(""))
    var error = rig.remote_login_error()
    _remote_login(
        error,
        "launchctl print of sshd after its enable and bootstrap failed with exit code 113: Could not find service: system/x",
    )
    assert_equal(len(rig.lines()), 0)


# Proves an enable or a bootstrap that exits non-zero stops the steps with its name and exit code (the bootstrap is not tried after
# a failed enable), and a launchctl that cannot be run fails the step it was asked for. Catches a failed enable that goes on to
# bootstrap, and an exit code that is not checked.
def test_a_failing_enable_or_bootstrap_stops_the_steps() raises:
    var rig = MacRig()
    rig.launchctl.always(print_args(), not_loaded())
    rig.launchctl.always(enable_args(), ToolOutput.exit(1, "denied\n"))
    _remote_login(rig.remote_login_error(), "launchctl enable of sshd failed with exit code 1: denied")
    _same(rig.launchctl.arg_lists(), [print_args(), enable_args()])

    var rig2 = enabled()
    rig2.launchctl.always(bootstrap_args(), ToolOutput.exit(5, "Input/output error\n"))
    _remote_login(rig2.remote_login_error(), "launchctl bootstrap of sshd failed with exit code 5: Input/output error")

    var rig3 = enabled()
    _remote_login(rig3.remote_login_error(), "launchctl bootstrap of sshd could not be run: no answer")


# Proves the first look at sshd that cannot be run is an error naming the step. Catches a tool that does not finish in time that is
# read as an sshd that is not loaded.
def test_a_launchctl_that_cannot_be_run_is_an_error() raises:
    var rig = MacRig()
    rig.launchctl.always_failure(print_args(), ToolFailure.timed_out())
    _remote_login(rig.remote_login_error(), "launchctl print of sshd did not finish within its deadline")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
