# =============================================================================
# test_linux_kinds_failures.mojo -- the `linux` kind of the maintenance hook when its run cannot go on: a failed install, a long
# detail, a kernel that did not take, a run with no scope, a host with no package manager, a host that cannot say whether it must
# reboot.
# =============================================================================
#
# The port of the other six runs of the kinds of crates/hostkeeper-daemon/tests/maintenance_linux.rs (the first six are
# test_linux_kinds_reboot.mojo, the package manager's pick is test_linux_picks.mojo) over scripted programs and a scratch directory
# standing for the host's files (`testing_linux.LinuxHost`), and one new test of `scope_of`.
#
# Not ported: the nine end to end tests of tests/maintenance_linux_e2e.rs (they need the coordinator world, steps H10-H15, H18,
# H28).
#
# Deviations from the Rust: the cut detail is read from `Ending.report()` (the hook's report, whose detail is bounded), not from
# a field; the four package fakes are one runner, so "no program ran" is `package_calls() == 0`.
#
# Tests:
#   test_a_failed_install_is_reported_and_neither_recorded_nor_rebooted  -- a failed install ends the step failed `install_failed`
#       with a detail naming the step, its exit and the first line of its standard error, and records nothing and reboots nothing
#       though the host asks for a reboot. Catches a half-installed host recorded applied, or rebooted over a failed install.
#   test_a_long_failure_detail_is_cut_to_the_bound  -- the detail of a failed install whose first line of standard error is longer
#       than the report allows is cut to `MAX_DETAIL` bytes of the detail. Catches a report line too long for the run record's
#       reason.
#   test_a_new_kernel_that_does_not_run_after_the_reboot_fails_the_run  -- after the reboot a newer kernel still installed than
#       the one running fails the step `new_kernel_not_running` naming both, the kind is not recorded applied and no program
#       ran. Catches a run recorded applied on a host that came back on its old kernel.
#   test_a_scope_that_is_not_security_or_all_runs_nothing  -- a run with no scope, or one this release does not know (99), fails
#       `linux_scope_invalid` and runs no program. Catches a run with no scope installing everything.
#   test_a_host_without_a_package_manager_or_its_own_packages_runs_nothing  -- a host with no package manager fails
#       `no_package_manager`, and one whose own packages cannot be read fails `own_packages_unreadable` with the reason after
#       `own packages: `, each before a program runs (the unreadable listing of the own packages is the second case). Catches an
#       install run without knowing which packages must not move.
#   test_a_host_that_cannot_be_asked_about_its_reboot_fails_the_run  -- an install after which the host cannot be asked about its
#       reboot fails `reboot_check_failed` naming the collector (`reboot`, whose `needrestart` was run once with `-b`; then `host`,
#       whose `uname` failed) and the run is neither recorded nor rebooted; a `uname` that fails after the reboot fails
#       `kernel_unreadable`. Catches a run recorded applied on a host whose state is unknown.
#   test_scope_of_maps_the_wire_numbers_and_refuses_the_rest  -- 1 is security, 2 is all, and 0, a number past the known ones and
#       a negative one each fail `linux_scope_invalid` with the documented detail; the two details are the documented texts.
#       Catches an unknown scope number read as all.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.agent_maintenance import LinuxScope as WireScope
from hostkeeper_steps.clock import BootId

from hostkeeper_daemon_maintenance.hook import MAX_DETAIL
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.hook_params import Kind
from hostkeeper_daemon_maintenance.hook_ports import KindState
from hostkeeper_daemon_maintenance.host import UNAME
from hostkeeper_daemon_maintenance.linux import REASON_SCOPE_INVALID
from hostkeeper_daemon_maintenance.linux_kinds import NO_PACKAGE_MANAGER_DETAIL, SCOPE_DETAIL, scope_of
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.reboot import NEEDRESTART
from hostkeeper_daemon_maintenance.testing_hook import BOOT_A, BOOT_B, RUN, failed
from hostkeeper_daemon_maintenance.testing_linux import (
    LinuxHost,
    NEW_KERNEL,
    OLD_KERNEL,
    ScriptedOwn,
    UNSCRIPTED,
    kernel,
    kinds_linux,
    own,
    put,
    scope_security,
    scope_unspecified,
)
from hostkeeper_daemon_maintenance.testing_tool import exited
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure


def _install() -> List[String]:
    return ["install", "--only-upgrade", "libc6"]


def _scope_failure(wire: Int) raises -> KindError:
    try:
        _ = scope_of(wire)
    except e:
        return e.copy()
    raise Error("scope_of accepted " + String(wire) + ", a refusal was expected")


def test_a_failed_install_is_reported_and_neither_recorded_nor_rebooted() raises:
    var host = LinuxHost.new("kinds-failures-install", own(), True)
    host.script_install(
        _install(), exited(100, "", "E: Sub-process /usr/bin/dpkg returned an error code (1)\nmore")
    )
    put(host.path(), "run/reboot-required", "")
    assert_equal(
        host.security(),
        failed(
            "install_failed",
            "apt-get install failed with exit code 100: E: Sub-process /usr/bin/dpkg returned an error code (1)",
        ),
    )
    assert_equal(host.host.effects_taken(), List[String]())


def test_a_long_failure_detail_is_cut_to_the_bound() raises:
    var host = LinuxHost.new("kinds-failures-long", own(), True)
    var stderr = String("x") * (MAX_DETAIL * 2)
    host.script_install(_install(), exited(100, "", stderr))
    var ending = host.cutover_ending(kinds_linux(), scope_security())
    var full = "apt-get install failed with exit code 100: " + stderr
    var report = ending.report()
    assert_equal(report.reason.value(), "install_failed")
    assert_equal(report.detail.value(), String(full[byte=:MAX_DETAIL]))
    assert_equal(host.host.effects_taken(), List[String]())


def test_a_new_kernel_that_does_not_run_after_the_reboot_fails_the_run() raises:
    var host = LinuxHost.new("kinds-failures-not-running", own(), True)
    kernel(host.path(), NEW_KERNEL)
    var asked_in = BootId.uuid("test", BOOT_A)
    host.host.record.set(Kind.linux(), KindState.reboot_under_way(asked_in.copy()))
    host.host.boot.set(BOOT_B)
    assert_equal(
        host.security(),
        failed("new_kernel_not_running", "the kernel " + OLD_KERNEL + " runs; " + NEW_KERNEL + " is installed"),
    )
    assert_equal(host.host.effects_taken(), List[String]())
    assert_equal(host.host.record.state(RUN, Kind.linux()), KindState.reboot_under_way(asked_in^))
    assert_equal(host.package_calls(), 0)


def test_a_scope_that_is_not_security_or_all_runs_nothing() raises:
    var host = LinuxHost.new("kinds-failures-scope", own(), True)
    var expected = failed("linux_scope_invalid", "linux_scope is not security or all")
    assert_equal(host.cutover(kinds_linux(), scope_unspecified()), expected)
    var ending = host.cutover_ending(kinds_linux(), WireScope(99))
    assert_equal(ending.reason.value(), "linux_scope_invalid")
    assert_equal(host.package_calls(), 0)
    assert_equal(host.host.effects_taken(), List[String]())


def test_a_host_without_a_package_manager_or_its_own_packages_runs_nothing() raises:
    var host = LinuxHost.new("kinds-failures-no-manager", own(), False)
    assert_equal(
        host.security(),
        failed("no_package_manager", "the host has none of apt-get, dnf and apk"),
    )
    assert_equal(host.package_calls(), 0)
    var unreadable = LinuxHost.new(
        "kinds-failures-no-own", ScriptedOwn.failing("placed.json is not readable"), True
    )
    assert_equal(
        unreadable.security(),
        failed("own_packages_unreadable", "own packages: placed.json is not readable"),
    )
    assert_equal(unreadable.package_calls(), 0)


def test_a_host_that_cannot_be_asked_about_its_reboot_fails_the_run() raises:
    var host = LinuxHost.new("kinds-failures-check-needrestart", own(), True)
    host.script_security_install()
    put(host.path(), "usr/sbin/needrestart", "")
    assert_equal(
        host.security(),
        failed("reboot_check_failed", "reboot: needrestart -b " + String(UNSCRIPTED)),
    )
    var asked = host.needrestart.calls()
    assert_equal(len(asked), 1)
    assert_equal(asked[0].program, NEEDRESTART)
    var dash_b: List[String] = ["-b"]
    assert_equal(asked[0].args, dash_b)
    assert_equal(host.host.effects_taken(), List[String]())

    var gone = LinuxHost.new("kinds-failures-check-uname", own(), True)
    gone.script_security_install()
    gone.uname.always_failure(UNAME, ["-r"], ToolFailure.spawn("gone"))
    assert_equal(
        gone.security(),
        failed("reboot_check_failed", "host: uname -r could not be run: gone"),
    )
    var asked_in = BootId.uuid("test", BOOT_A)
    gone.host.record.set(Kind.linux(), KindState.reboot_under_way(asked_in^))
    gone.host.boot.set(BOOT_B)
    assert_equal(
        gone.security(),
        failed("kernel_unreadable", "host: uname -r could not be run: gone"),
    )


def test_scope_of_maps_the_wire_numbers_and_refuses_the_rest() raises:
    assert_equal(scope_of(1), LinuxScope(LinuxScope.SECURITY))
    assert_equal(scope_of(2), LinuxScope(LinuxScope.ALL))
    var refused = KindError.failed(REASON_SCOPE_INVALID, "linux_scope is not security or all")
    assert_equal(_scope_failure(0), refused)
    assert_equal(_scope_failure(3), refused)
    assert_equal(_scope_failure(99), refused)
    assert_equal(_scope_failure(-1), refused)
    assert_equal(SCOPE_DETAIL, "linux_scope is not security or all")
    assert_equal(NO_PACKAGE_MANAGER_DETAIL, "the host has none of apt-get, dnf and apk")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
