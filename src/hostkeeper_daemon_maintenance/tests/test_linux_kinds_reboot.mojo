# =============================================================================
# test_linux_kinds_reboot.mojo -- the `linux` and `reboot` kinds of the maintenance hook on a Linux host, from the hook's `cutover`
# down to the programs: the reboots a run asks for, in one boot and the next.
# =============================================================================
#
# The port of the first six tests of crates/hostkeeper-daemon/tests/maintenance_linux.rs (the other six that run the kinds and the
# one on the package manager are test_linux_kinds_failures.mojo and test_linux_picks.mojo): the real `AptUpgrade`, the real reboot
# check and the real kinds, over scripted programs and a scratch directory standing for the host's files (`testing_linux.LinuxHost`).
# The reboot is the test changing the boot id and the scratch host's kernel and running the same `cutover` again.
#
# Not ported: tests/maintenance_linux_e2e.rs (nine tests) and tests/support_linux/machine.rs: they run the real coordinator, the
# heartbeat and the daemon's links, which are steps H10-H15, H18 and H28. `only_the_linux_platforms_have_a_reboot` is a test of the
# daemon, which owns the platform (test_maintenance_rebooter_platform.mojo).
#
# Deviations from the Rust: the four package fakes are one runner, so "refresh 1, simulate 1, install 1, mark 0" is read from the
# calls of each program; the effects of the hook's fakes are read from `Host.effects_taken()`.
#
# Tests:
#   test_a_linux_run_that_needs_a_reboot_records_it_first_and_applies_after_it  -- a run whose install leaves
#       `/run/reboot-required` records the reboot under way with the boot's id before it asks for the reboot, and ends done
#       `reboot_under_way`; `apt-get` refreshed, simulated and installed once and nothing was held. In the next boot the same
#       `cutover` records `linux` applied at the new kernel, installs nothing again and does not reboot again; a third run
#       records nothing. Catches a reboot asked for before the record is durable, an install repeated in the boot after the
#       reboot, a reboot loop.
#   test_a_newer_installed_kernel_needs_a_reboot  -- a newer kernel under /lib/modules than the one `uname` names makes the
#       install need a reboot, as `/run/reboot-required` does. Catches a new kernel installed and the host left running the old
#       one with the run applied.
#   test_a_reboot_only_run_installs_nothing_and_reboots_once  -- a `reboot`-only run runs no package program, records the reboot
#       under way before it asks for it, and in the next boot records `reboot` applied at the kernel the host runs. Catches a
#       reboot-only run that installs updates, or that reboots without a record.
#   test_a_linux_and_reboot_run_reboots_once  -- a run of `linux` and `reboot` reboots once for both: after the reboot `linux` is
#       applied at the new kernel and `reboot` is recorded applied with no second reboot. Catches a second reboot for the `reboot`
#       kind of a run whose `linux` kind just rebooted.
#   test_a_linux_run_that_needs_no_reboot_is_applied_at_the_running_kernel  -- a run that leaves nothing to reboot for is applied
#       at once at the kernel the host runs, with no reboot asked for. Catches a reboot asked for after every install.
#   test_the_all_scope_installs_with_dist_upgrade  -- the all scope runs `dist-upgrade` through the install program. Catches the
#       all scope installing the security list only.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_maintenance.linux_apt import APT_MARK, ENV
from hostkeeper_daemon_maintenance.look_apt import APT_GET
from hostkeeper_daemon_maintenance.testing_hook import BOOT_A, BOOT_B, done, rebooting
from hostkeeper_daemon_maintenance.testing_linux import (
    LinuxHost,
    NEW_KERNEL,
    OLD_KERNEL,
    kernel,
    kinds_linux,
    kinds_linux_and_reboot,
    kinds_reboot,
    own,
    put,
    scope_all,
    scope_security,
    scope_unspecified,
)
from hostkeeper_daemon_maintenance.testing_tool import success


def _asked(boot: String) -> List[String]:
    return ["record run-7 linux reboot_under_way " + boot, "reboot"]


def test_a_linux_run_that_needs_a_reboot_records_it_first_and_applies_after_it() raises:
    var host = LinuxHost.new("kinds-reboot-linux", own(), True)
    host.script_security_install()
    put(host.path(), "run/reboot-required", "*** System restart required ***\n")
    assert_equal(host.security(), rebooting("linux"))
    assert_equal(host.host.effects_taken(), _asked(BOOT_A))
    assert_equal(len(host.apt.calls_of(APT_GET)), 2)
    assert_equal(len(host.apt.calls_of(ENV)), 1)
    assert_equal(len(host.apt.calls_of(APT_MARK)), 0)

    host.reboot_into_new_kernel()
    assert_equal(host.security(), done())
    var applied: List[String] = ["record run-7 linux applied " + NEW_KERNEL]
    assert_equal(host.host.effects_taken(), applied)
    assert_equal(host.package_calls(), 3)

    assert_equal(host.security(), done())
    assert_equal(host.host.effects_taken(), List[String]())
    assert_equal(host.package_calls(), 3)


def test_a_newer_installed_kernel_needs_a_reboot() raises:
    var host = LinuxHost.new("kinds-reboot-newer-kernel", own(), True)
    host.script_security_install()
    kernel(host.path(), NEW_KERNEL)
    assert_equal(host.security(), rebooting("linux"))
    assert_equal(host.host.effects_taken(), _asked(BOOT_A))


def test_a_reboot_only_run_installs_nothing_and_reboots_once() raises:
    var host = LinuxHost.new("kinds-reboot-only", own(), True)
    assert_equal(host.cutover(kinds_reboot(), scope_unspecified()), rebooting("reboot"))
    var asked: List[String] = ["record run-7 reboot reboot_under_way " + BOOT_A, "reboot"]
    assert_equal(host.host.effects_taken(), asked)
    assert_equal(host.package_calls(), 0)

    host.host.boot.set(BOOT_B)
    assert_equal(host.cutover(kinds_reboot(), scope_unspecified()), done())
    var applied: List[String] = ["record run-7 reboot applied " + OLD_KERNEL]
    assert_equal(host.host.effects_taken(), applied)
    assert_equal(host.package_calls(), 0)


def test_a_linux_and_reboot_run_reboots_once() raises:
    var host = LinuxHost.new("kinds-reboot-linux-and-reboot", own(), True)
    host.script_security_install()
    kernel(host.path(), NEW_KERNEL)
    assert_equal(host.cutover(kinds_linux_and_reboot(), scope_security()), rebooting("linux"))
    _ = host.host.effects_taken()
    host.reboot_into_new_kernel()
    assert_equal(host.cutover(kinds_linux_and_reboot(), scope_security()), done())
    var applied: List[String] = ["record run-7 linux applied " + NEW_KERNEL, "record run-7 reboot applied " + BOOT_B]
    assert_equal(host.host.effects_taken(), applied)


def test_a_linux_run_that_needs_no_reboot_is_applied_at_the_running_kernel() raises:
    var host = LinuxHost.new("kinds-reboot-none", own(), True)
    host.script_security_install()
    assert_equal(host.security(), done())
    var applied: List[String] = ["record run-7 linux applied " + OLD_KERNEL]
    assert_equal(host.host.effects_taken(), applied)
    assert_equal(len(host.apt.calls_of(ENV)), 1)


def test_the_all_scope_installs_with_dist_upgrade() raises:
    var host = LinuxHost.new("kinds-reboot-all", own(), True)
    host.script_install(["dist-upgrade"], success(""))
    assert_equal(host.cutover(kinds_linux(), scope_all()), done())
    assert_equal(len(host.apt.calls_of(ENV)), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
