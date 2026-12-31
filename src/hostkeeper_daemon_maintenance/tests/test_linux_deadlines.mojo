# =============================================================================
# test_linux_deadlines.mojo -- the deadline each program of the Linux kinds is given: the step's own plus the wait for the package
# manager's lock, never wrapping.
# =============================================================================
#
# New tests (the Rust built one process launcher per step with its deadline and could not read it back). With one runner per
# upgrader the deadline is an argument of each call, recorded in `ToolCall.deadline_secs`, so it is asserted here as a value, never
# as time: nothing waits and no clock is read.
#
# Tests:
#   test_apt_calls_carry_their_step_deadlines_plus_the_lock_wait  -- with a lock wait of 300 seconds the refresh is given 900, the
#       simulation 600, the hold 600 and the install 3900. Catches a step given another step's deadline (a refresh given the
#       install's hour, an install given the listing's five minutes), or a lock wait left out of the sum.
#   test_dnf_calls_carry_their_step_deadlines_plus_the_lock_wait  -- the security upgrade is given 3900, the listing 600 and the
#       kernel upgrade 3900; the all-scope upgrade 3900. Catches a listing given the install's deadline.
#   test_apk_calls_carry_their_step_deadlines_plus_the_lock_wait  -- the refresh is given 900, the listing 600, the pin and the
#       upgrade 3900. Catches a pin given the refresh's deadline.
#   test_a_maximal_lock_wait_saturates_every_deadline  -- with the largest lock wait every call of the three upgraders is given the
#       largest deadline. Catches a deadline that wraps to a few seconds and kills an install the moment it starts.
#   test_the_reboot_programs_are_given_sixty_seconds  -- `systemctl reboot` and OpenRC's `reboot` are each given sixty seconds.
#       Catches a reboot with no bound, which would hang the hook with the host half down.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_maintenance.linux import Upgrade
from hostkeeper_daemon_maintenance.linux_apk import ApkUpgrade
from hostkeeper_daemon_maintenance.linux_apt import AptUpgrade, ENV
from hostkeeper_daemon_maintenance.linux_dnf import DnfUpgrade
from hostkeeper_daemon_maintenance.linux_rebooter import HostRebooter
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_apk import APK
from hostkeeper_daemon_maintenance.look_dnf import DNF
from hostkeeper_daemon_maintenance.testing_linux import apt_install_args, apt_rig
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, exited, success
from hostkeeper_daemon_maintenance.tool_runner import FakeToolRunner, ToolCall, ToolOutput

comptime SIMULATION = (
    "Inst libc6 [2.39-0ubuntu8.2] (2.39-0ubuntu8.3 Ubuntu:24.04/noble-security [amd64])\n"
    "Inst hostkeeper [1.4.0-1] (1.5.0-1 hostkeeper:stable [amd64])\n"
)
comptime KERNEL_LISTING = "kernel.x86_64   5.14.0-503.14.1.el9_5   baseos\n"
comptime APK_LISTING = (
    "Installed:                                Available:\n"
    "hostkeeper-0.1.80-r0           < 0.1.81-r0\n"
    "busybox-1.36.1-r29            < 1.36.1-r30\n"
)


def _own() -> List[String]:
    return ["hostkeeper"]


# Every call an apt run of the all scope made, with the lock wait `lock`: refresh, simulation, hold, install.
def _apt_calls(lock: UInt64) raises -> List[ToolCall]:
    var tool = apt_rig(String(SIMULATION), lock)
    tool.always(ENV, apt_install_args(lock, ["dist-upgrade"]), success(""))
    AptUpgrade[KeyedToolRunner](tool.copy(), lock).upgrade(Upgrade(LinuxScope(LinuxScope.ALL), _own()))
    return tool.calls()


# Every call a dnf run of the security scope made, with the lock wait `lock`: upgrade, listing, kernel upgrade.
def _dnf_calls(lock: UInt64) raises -> List[ToolCall]:
    var tool = KeyedToolRunner()
    tool.always(DNF, ["-y", "-q", "upgrade", "--security"], success(""))
    tool.always(DNF, ["check-update", "-q"], exited(100, String(KERNEL_LISTING), ""))
    tool.always(DNF, ["-y", "-q", "upgrade", "kernel"], success(""))
    DnfUpgrade[KeyedToolRunner](tool.copy(), lock).upgrade(Upgrade(LinuxScope(LinuxScope.SECURITY), List[String]()))
    return tool.calls()


# Every call an apk run of the all scope made, with the lock wait `lock`: refresh, listing, pin, upgrade.
def _apk_calls(lock: UInt64) raises -> List[ToolCall]:
    var wait = String(lock)
    var tool = KeyedToolRunner()
    tool.always(APK, ["--wait", wait, "update", "-q"], success(""))
    tool.always(APK, ["version", "-l", "<"], success(String(APK_LISTING)))
    tool.always(APK, ["--wait", wait, "add", "-q", "hostkeeper=0.1.80-r0"], success(""))
    tool.always(APK, ["--wait", wait, "upgrade", "-q"], success(""))
    ApkUpgrade[KeyedToolRunner](tool.copy(), lock).upgrade(Upgrade(LinuxScope(LinuxScope.ALL), _own()))
    return tool.calls()


def _assert_deadlines(calls: List[ToolCall], want: List[UInt64]) raises:
    assert_equal(len(calls), len(want))
    for i in range(len(want)):
        assert_equal(calls[i].deadline_secs, want[i], msg=calls[i].program + " call " + String(i))


def test_apt_calls_carry_their_step_deadlines_plus_the_lock_wait() raises:
    var want: List[UInt64] = [900, 600, 600, 3900]
    _assert_deadlines(_apt_calls(300), want)


def test_dnf_calls_carry_their_step_deadlines_plus_the_lock_wait() raises:
    var want: List[UInt64] = [3900, 600, 3900]
    _assert_deadlines(_dnf_calls(300), want)
    var tool = KeyedToolRunner()
    tool.always(DNF, ["-y", "-q", "upgrade"], success(""))
    DnfUpgrade[KeyedToolRunner](tool.copy(), 300).upgrade(Upgrade(LinuxScope(LinuxScope.ALL), List[String]()))
    var all: List[UInt64] = [3900]
    _assert_deadlines(tool.calls(), all)


def test_apk_calls_carry_their_step_deadlines_plus_the_lock_wait() raises:
    var want: List[UInt64] = [900, 600, 3900, 3900]
    _assert_deadlines(_apk_calls(300), want)


def test_a_maximal_lock_wait_saturates_every_deadline() raises:
    var apt: List[UInt64] = [UInt64.max, UInt64.max, UInt64.max, UInt64.max]
    _assert_deadlines(_apt_calls(UInt64.max), apt)
    var dnf: List[UInt64] = [UInt64.max, UInt64.max, UInt64.max]
    _assert_deadlines(_dnf_calls(UInt64.max), dnf)
    var apk: List[UInt64] = [UInt64.max, UInt64.max, UInt64.max, UInt64.max]
    _assert_deadlines(_apk_calls(UInt64.max), apk)


def test_the_reboot_programs_are_given_sixty_seconds() raises:
    var systemd = FakeToolRunner()
    systemd.always(ToolOutput.success(""))
    HostRebooter[FakeToolRunner].systemd(systemd.copy()).reboot()
    var openrc = FakeToolRunner()
    openrc.always(ToolOutput.success(""))
    HostRebooter[FakeToolRunner].openrc(openrc.copy()).reboot()
    var want: List[UInt64] = [60]
    _assert_deadlines(systemd.calls(), want)
    _assert_deadlines(openrc.calls(), want)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
