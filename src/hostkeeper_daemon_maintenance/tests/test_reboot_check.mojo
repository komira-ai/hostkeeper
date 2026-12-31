# =============================================================================
# test_reboot_check.mojo -- what a Linux host says after an install: whether it needs a reboot, and which kernel it runs.
# =============================================================================
#
# New tests for `RebootCheck`, which the Rust tested only through the kinds (tests/maintenance_linux.rs): the check over a scratch
# directory standing for the host's files, a scripted `uname` and a scripted `needrestart`.
#
# Tests:
#   test_a_newer_kernel_needs_a_reboot_without_asking_needrestart  -- a kernel installed that `uname` does not name needs a
#       reboot, and `needrestart` (present on the host) is not run: the host's facts are asked first. Catches the two collectors
#       asked in the other order, which runs `needrestart` on every host that has a new kernel.
#   test_a_reboot_required_file_needs_a_reboot  -- `/run/reboot-required` needs a reboot; no program is run on a host without
#       `needrestart`. Catches the file ignored, or a program run for a host that has none.
#   test_needrestart_asks_for_a_reboot_only_for_a_kernel_state_of_two_or_three  -- `needrestart -b` printing a kernel state of 3
#       needs a reboot, 1 does not, and it is run once with `-b`. Catches a service restart taken for a reboot.
#   test_nothing_due_needs_no_reboot  -- no new kernel, no file and a `needrestart` that says the kernel is current need no reboot.
#       Catches a reboot asked for on every run.
#   test_a_failing_host_collector_names_host_in_the_detail  -- a `uname` that cannot run fails the check as
#       `reboot_check_failed` with the detail `host: uname -r could not be run: <why>`. Catches a failure that does not say which
#       collector could not read the host.
#   test_a_failing_need_collector_names_reboot_in_the_detail  -- a `needrestart` that cannot run fails the check as
#       `reboot_check_failed` with the detail `reboot: needrestart -b could not be run: <why>`. Catches a host taken as needing no
#       reboot because its reboot check could not run.
#   test_the_running_kernel_is_read_when_no_newer_is_installed  -- `running` is the release `uname -r` names. Catches a newest
#       kernel returned in place of the running one.
#   test_a_newer_installed_kernel_is_not_running  -- `running` with a newer kernel installed raises `new_kernel_not_running`
#       naming both. Catches a run recorded applied on a host that came back on its old kernel.
#   test_an_unreadable_kernel_is_kernel_unreadable  -- `running` with a `uname` that cannot run raises `kernel_unreadable` with
#       the detail `host: ...`. Catches a failure reported as a reboot check failure, which is a different refusal.
#   test_at_host_builds_both_collectors  -- the check of the host holds the collectors `host` and `reboot` over the host's own
#       files, and nothing is run. Catches a check built over a scratch root or with the collectors swapped.
#   test_only_a_reboot_item_is_a_reboot  -- `is_reboot` is true for a reboot item and false for a package item, and the kernel's
#       label is `kernel`. Catches a package update taken for a reboot, or a renamed label that `running` no longer reads.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.collect import linux_item, reboot_item
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.host import UNAME
from hostkeeper_daemon_maintenance.linux import (
    REASON_KERNEL_UNREADABLE,
    REASON_NEW_KERNEL_NOT_RUNNING,
    REASON_REBOOT_CHECK_FAILED,
)
from hostkeeper_daemon_maintenance.reboot import DEADLINE_SECS, NEEDRESTART
from hostkeeper_daemon_maintenance.reboot_check import (
    KERNEL_LABEL,
    RebootCheck,
    is_reboot,
    reboot_check_at_host,
)
from hostkeeper_daemon_maintenance.testing_linux import (
    NEW_KERNEL,
    OLD_KERNEL,
    UNSCRIPTED,
    assert_call,
    base_root,
    kernel,
    put,
    reboot_check_over,
    uname_answering,
)
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, success
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure

comptime KSTA_CURRENT = "NEEDRESTART-VER: 3.6\nNEEDRESTART-KCUR: 6.8.0-40-generic\nNEEDRESTART-KEXP: 6.8.0-40-generic\nNEEDRESTART-KSTA: 1\n"
comptime KSTA_NEWER = "NEEDRESTART-VER: 3.6\nNEEDRESTART-KCUR: 6.8.0-40-generic\nNEEDRESTART-KEXP: 6.8.0-45-generic\nNEEDRESTART-KSTA: 3\n"


# A scratch host running `OLD_KERNEL`, its `uname`, its `needrestart` (unscripted) and the check over them.
struct Rig(Movable):
    var root: String
    var uname: KeyedToolRunner
    var needrestart: KeyedToolRunner
    var check: RebootCheck[KeyedToolRunner, KeyedToolRunner]

    def __init__(out self, name: String) raises:
        self.root = base_root(name)
        self.uname = uname_answering(OLD_KERNEL)
        self.needrestart = KeyedToolRunner()
        self.check = reboot_check_over(self.root, self.uname, self.needrestart)

    # `needrestart` is a file on the host, so the collector runs it.
    def with_needrestart(self) raises:
        put(self.root, "usr/sbin/needrestart", "")

    def uname_fails(self):
        self.uname.always_failure(UNAME, ["-r"], ToolFailure.spawn("gone"))


# The failure of `needed` that must fail; a check that answered stops the test.
def _needed_failure(rig: Rig) raises -> KindError:
    try:
        _ = rig.check.needed()
    except e:
        return e.copy()
    raise Error("needed answered, a failure was expected")


# The failure of `running` that must fail; a check that answered stops the test.
def _running_failure(rig: Rig) raises -> KindError:
    try:
        _ = rig.check.running()
    except e:
        return e.copy()
    raise Error("running answered, a failure was expected")


def test_a_newer_kernel_needs_a_reboot_without_asking_needrestart() raises:
    var rig = Rig("reboot-check-newer")
    rig.with_needrestart()
    kernel(rig.root, NEW_KERNEL)
    assert_true(rig.check.needed())
    assert_equal(len(rig.needrestart.calls()), 0)


def test_a_reboot_required_file_needs_a_reboot() raises:
    var rig = Rig("reboot-check-file")
    put(rig.root, "run/reboot-required", "*** System restart required ***\n")
    assert_true(rig.check.needed())
    assert_equal(len(rig.needrestart.calls()), 0)


def test_needrestart_asks_for_a_reboot_only_for_a_kernel_state_of_two_or_three() raises:
    var rig = Rig("reboot-check-needrestart")
    rig.with_needrestart()
    var args: List[String] = ["-b"]
    rig.needrestart.always(NEEDRESTART, args, success(String(KSTA_NEWER)))
    assert_true(rig.check.needed())
    var calls = rig.needrestart.calls()
    assert_equal(len(calls), 1)
    assert_call(calls[0], NEEDRESTART, args, DEADLINE_SECS)
    rig.needrestart.always(NEEDRESTART, args, success(String(KSTA_CURRENT)))
    assert_false(rig.check.needed())


def test_nothing_due_needs_no_reboot() raises:
    var rig = Rig("reboot-check-nothing")
    assert_false(rig.check.needed())
    assert_equal(len(rig.needrestart.calls()), 0)
    rig.with_needrestart()
    var args: List[String] = ["-b"]
    rig.needrestart.always(NEEDRESTART, args, success(String(KSTA_CURRENT)))
    assert_false(rig.check.needed())
    assert_equal(len(rig.needrestart.calls()), 1)


def test_a_failing_host_collector_names_host_in_the_detail() raises:
    var rig = Rig("reboot-check-host-fails")
    rig.uname_fails()
    assert_equal(
        _needed_failure(rig),
        KindError.failed(REASON_REBOOT_CHECK_FAILED, "host: uname -r could not be run: gone"),
    )


def test_a_failing_need_collector_names_reboot_in_the_detail() raises:
    var rig = Rig("reboot-check-need-fails")
    rig.with_needrestart()
    assert_equal(
        _needed_failure(rig),
        KindError.failed(REASON_REBOOT_CHECK_FAILED, "reboot: needrestart -b " + String(UNSCRIPTED)),
    )


def test_the_running_kernel_is_read_when_no_newer_is_installed() raises:
    var rig = Rig("reboot-check-running")
    assert_equal(rig.check.running(), OLD_KERNEL)


def test_a_newer_installed_kernel_is_not_running() raises:
    var rig = Rig("reboot-check-not-running")
    kernel(rig.root, NEW_KERNEL)
    assert_equal(
        _running_failure(rig),
        KindError.failed(
            REASON_NEW_KERNEL_NOT_RUNNING, "the kernel 6.8.0-40-generic runs; 6.8.0-45-generic is installed"
        ),
    )


def test_an_unreadable_kernel_is_kernel_unreadable() raises:
    var rig = Rig("reboot-check-unreadable")
    rig.uname_fails()
    assert_equal(
        _running_failure(rig),
        KindError.failed(REASON_KERNEL_UNREADABLE, "host: uname -r could not be run: gone"),
    )


def test_at_host_builds_both_collectors() raises:
    var check = reboot_check_at_host()
    assert_equal(check.host.name(), "host")
    assert_equal(check.need.name(), "reboot")
    assert_true(check.host.root == HostRoot.host())
    assert_true(check.need.root == HostRoot.host())


def test_only_a_reboot_item_is_a_reboot() raises:
    assert_true(is_reboot(reboot_item("kernel", OLD_KERNEL)))
    assert_true(is_reboot(reboot_item("reboot-required", "")))
    assert_false(is_reboot(linux_item("libc6", "2.39-1", "2.39-2", True, False)))
    assert_equal(KERNEL_LABEL, "kernel")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
