# =============================================================================
# test_linux_helpers.mojo -- what the Linux kinds of the maintenance hook share: the reasons, the deadlines, what an install is asked
# for, the failure of an install and the saturating lock wait.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_linux_tests.rs (two tests) and three new tests for what the port adds: the
# per-call deadline `with_lock`, the constants and `Upgrade`.
#
# Tests:
#   test_a_package_name_loses_its_architecture_suffix  -- `without_arch` cuts at the FIRST colon and leaves a name with none and an
#       empty name as they are. Catches a name with `:amd64` matched against the own packages or named to the package manager
#       without it, and a cut at the last colon.
#   test_an_install_failure_carries_its_reason_and_detail  -- `install_failed` is a failed kind error of reason `install_failed`
#       with the detail unchanged. Catches a failure reported under another reason, or with its detail rewritten.
#   test_a_lock_wait_is_added_to_a_deadline_and_saturates  -- `with_lock` adds the wait to the step's deadline and stops at the
#       largest number. Catches a deadline that wraps to a few seconds when the lock wait is the largest one (the daemon's flag
#       accepts it).
#   test_the_seven_reasons_and_three_deadlines_are_the_documented_ones  -- each reason text and each deadline in seconds. Catches
#       a reason renamed (the coordinator and the design name them) or a deadline changed with no note.
#   test_an_upgrade_compares_and_writes_its_scope_and_packages  -- `Upgrade` is equal to one with the same scope and packages and
#       to no other, and writes both. Catches an upgrade compared by scope alone, which would hide a changed own-package list.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.linux import (
    INSTALL_DEADLINE_SECS,
    LIST_DEADLINE_SECS,
    REASON_INSTALL_FAILED,
    REASON_KERNEL_UNREADABLE,
    REASON_NEW_KERNEL_NOT_RUNNING,
    REASON_NO_PACKAGE_MANAGER,
    REASON_OWN_PACKAGES_UNREADABLE,
    REASON_REBOOT_CHECK_FAILED,
    REASON_SCOPE_INVALID,
    REFRESH_DEADLINE_SECS,
    Upgrade,
    install_failed,
    with_lock,
    without_arch,
)
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope


def test_a_package_name_loses_its_architecture_suffix() raises:
    assert_equal(without_arch("libc6:amd64"), "libc6")
    assert_equal(without_arch("libc6"), "libc6")
    assert_equal(without_arch("libc6:i386:extra"), "libc6")
    assert_equal(without_arch(""), "")


def test_an_install_failure_carries_its_reason_and_detail() raises:
    assert_equal(
        install_failed("apt-get update failed with exit code 100"),
        KindError.failed("install_failed", "apt-get update failed with exit code 100"),
    )
    assert_equal(REASON_INSTALL_FAILED, "install_failed")


def test_a_lock_wait_is_added_to_a_deadline_and_saturates() raises:
    assert_equal(with_lock(3600, 300), UInt64(3900))
    assert_equal(with_lock(600, 0), UInt64(600))
    assert_equal(with_lock(0, 0), UInt64(0))
    assert_equal(with_lock(UInt64.max - 1, 1), UInt64.max)
    assert_equal(with_lock(UInt64.max, 1), UInt64.max)
    assert_equal(with_lock(UInt64.max - 1, 2), UInt64.max)
    assert_equal(with_lock(3600, UInt64.max), UInt64.max)
    assert_equal(with_lock(UInt64.max, UInt64.max), UInt64.max)


def test_the_seven_reasons_and_three_deadlines_are_the_documented_ones() raises:
    assert_equal(REASON_INSTALL_FAILED, "install_failed")
    assert_equal(REASON_NO_PACKAGE_MANAGER, "no_package_manager")
    assert_equal(REASON_SCOPE_INVALID, "linux_scope_invalid")
    assert_equal(REASON_REBOOT_CHECK_FAILED, "reboot_check_failed")
    assert_equal(REASON_KERNEL_UNREADABLE, "kernel_unreadable")
    assert_equal(REASON_NEW_KERNEL_NOT_RUNNING, "new_kernel_not_running")
    assert_equal(REASON_OWN_PACKAGES_UNREADABLE, "own_packages_unreadable")
    assert_equal(INSTALL_DEADLINE_SECS, UInt64(3600))
    assert_equal(REFRESH_DEADLINE_SECS, UInt64(600))
    assert_equal(LIST_DEADLINE_SECS, UInt64(300))


def test_an_upgrade_compares_and_writes_its_scope_and_packages() raises:
    var own: List[String] = ["hostkeeper", "tierstore"]
    var other: List[String] = ["hostkeeper"]
    var upgrade = Upgrade(LinuxScope(LinuxScope.SECURITY), own.copy())
    assert_true(upgrade == Upgrade(LinuxScope(LinuxScope.SECURITY), own.copy()))
    assert_false(upgrade != Upgrade(LinuxScope(LinuxScope.SECURITY), own.copy()))
    assert_true(upgrade != Upgrade(LinuxScope(LinuxScope.ALL), own.copy()))
    assert_true(upgrade != Upgrade(LinuxScope(LinuxScope.SECURITY), other^))
    var text = String(upgrade)
    assert_true(text.find("Security").or_else(-1) >= 0, text)
    assert_true(text.find("hostkeeper").or_else(-1) >= 0, text)
    assert_true(text.find("tierstore").or_else(-1) >= 0, text)
    assert_true(String(Upgrade(LinuxScope(LinuxScope.ALL), List[String]())).find("All").or_else(-1) >= 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
