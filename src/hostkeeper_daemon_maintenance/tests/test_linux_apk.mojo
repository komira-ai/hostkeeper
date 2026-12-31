# =============================================================================
# test_linux_apk.mojo -- the apk upgrader of the maintenance hook's `linux` kind, on an Alpine host: the arguments of each step in
# order, the pin of the packages hostkeeper installs, the kernel-only security scope and the failures, over scripted programs.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_linux/apk_tests.rs, all twelve tests.
#
# Deviations from the Rust: the three `FakeLaunchctl`s (refresh, listing, install) are one `KeyedToolRunner`, so the whole sequence
# of calls, in order, is one list (the Rust asserted each fake's calls, not their order across the three); the program `/sbin/apk`
# is part of each call.
#
# Tests:
#   test_all_scope_refreshes_lists_pins_and_upgrades  -- the all scope refreshes, lists, pins the own package at its installed
#       version and upgrades everything, with exactly these arguments in this order. Catches an own package upgraded unpinned, a
#       changed order of the steps, a lost `--wait`.
#   test_security_scope_upgrades_the_kernel_only  -- the security scope pins the own package and upgrades the kernel alone, not the
#       other packages with an update. Catches a security run that moves every package (apk has no security origin).
#   test_security_scope_without_a_kernel_installs_nothing  -- no kernel update under the security scope runs no upgrade (the pin
#       still runs). Catches an `apk upgrade` with nothing named, which upgrades everything.
#   test_no_own_package_with_an_update_runs_no_pin  -- no pin when no own package has an update. Catches a pin of a package that is
#       not moving.
#   test_failed_upgrade_is_an_install_failure  -- a failed upgrade names the step, its exit and the first line of its standard
#       error. Catches a failure reported without its step.
#   test_failed_refresh_runs_nothing_after_it  -- a failed refresh (exit 99) stops the install: nothing is listed, pinned or
#       upgraded. Catches an upgrade over a stale index.
#   test_lock_wait_reaches_each_locking_run  -- the lock wait is `--wait <secs>` of the refresh, the pin and the upgrade, and the
#       listing, which takes no lock, is given none. Catches a lock wait lost on one run, or passed to the listing.
#   test_name_is_apk  -- the upgrader is named `apk`. Catches a renamed upgrader.
#   test_at_host_builds_with_the_largest_lock_wait  -- the upgrader of the host builds for the largest lock wait with no run.
#       Catches an overflow of the lock wait at build time.
#   test_failed_listing_pins_and_upgrades_nothing  -- a listing that fails names `apk version` and nothing is pinned or upgraded.
#       Catches an upgrade run without knowing what the own packages' versions are.
#   test_failed_pin_runs_no_upgrade  -- a pin that fails names `apk add (pin)` and no upgrade runs. Catches hostkeeper's package
#       upgraded unpinned.
#   test_an_own_kernel_is_pinned_and_not_upgraded  -- a kernel package hostkeeper installs is pinned and not upgraded under the
#       security scope, which then upgrades nothing. Catches hostkeeper's own package moved by the kernel step.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.linux import REASON_INSTALL_FAILED, Upgrade
from hostkeeper_daemon_maintenance.linux_apk import ApkUpgrade, apk_at_host
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_apk import APK
from hostkeeper_daemon_maintenance.testing_linux import line, rendered
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, exited, success
from hostkeeper_daemon_maintenance.texts import name_set

comptime LISTING = (
    "Installed:                                Available:\n"
    "hostkeeper-0.1.80-r0           < 0.1.81-r0\n"
    "linux-lts-6.12.1-r0           < 6.12.5-r0\n"
    "busybox-1.36.1-r29            < 1.36.1-r30\n"
)
comptime NO_OWN_LISTING = (
    "Installed:                                Available:\n"
    "linux-lts-6.12.1-r0           < 6.12.5-r0\n"
    "busybox-1.36.1-r29            < 1.36.1-r30\n"
)
comptime NO_KERNEL_LISTING = (
    "Installed:                                Available:\n"
    "hostkeeper-0.1.80-r0           < 0.1.81-r0\n"
    "busybox-1.36.1-r29            < 1.36.1-r30\n"
)


# The upgrader over a scripted `apk`: the refresh and the listing (`text`) succeed, an install run succeeds once scripted by `ok`.
struct Rig(Movable):
    var tool: KeyedToolRunner
    var apk: ApkUpgrade[KeyedToolRunner]
    var lock: UInt64

    def __init__(out self, text: String, lock: UInt64 = 300):
        self.tool = KeyedToolRunner()
        self.lock = lock
        self.tool.always(APK, _locked(lock, ["update", "-q"]), success(""))
        self.tool.always(APK, _list_args(), success(text))
        self.apk = ApkUpgrade[KeyedToolRunner](self.tool.copy(), lock)

    def locked(self, rest: List[String]) -> List[String]:
        return _locked(self.lock, rest)

    def refresh_args(self) -> List[String]:
        return self.locked(["update", "-q"])

    def upgrade_args(self) -> List[String]:
        return self.locked(["upgrade", "-q"])

    def pin_args(self, pin: String) -> List[String]:
        return self.locked(["add", "-q", pin])

    # Scripts an install run with `args` that succeeds.
    def ok(self, args: List[String]):
        self.tool.always(APK, args, success(""))

    def calls(self) -> List[String]:
        return rendered(self.tool.calls())


# The arguments of a run that takes the database lock: `--wait <lock>`, then `rest`.
def _locked(lock: UInt64, rest: List[String]) -> List[String]:
    var out: List[String] = ["--wait", String(lock)]
    for i in range(len(rest)):
        out.append(rest[i])
    return out^


def _list_args() -> List[String]:
    return ["version", "-l", "<"]


def _own() -> List[String]:
    return ["hostkeeper"]


def _run(rig: Rig, scope: Int, own: List[String]) raises:
    rig.apk.upgrade(Upgrade(LinuxScope(scope), name_set(own)))


# The failure of an upgrade that must fail; one that succeeded stops the test.
def _failure(rig: Rig, scope: Int) raises -> KindError:
    try:
        rig.apk.upgrade(Upgrade(LinuxScope(scope), name_set(_own())))
    except e:
        return e.copy()
    raise Error("the upgrade succeeded, a failure was expected")


def _failed(detail: String) -> KindError:
    return KindError.failed(REASON_INSTALL_FAILED, detail)


def test_all_scope_refreshes_lists_pins_and_upgrades() raises:
    var rig = Rig(String(LISTING))
    var pin = rig.pin_args("hostkeeper=0.1.80-r0")
    rig.ok(pin)
    rig.ok(rig.upgrade_args())
    _run(rig, LinuxScope.ALL, _own())
    var want: List[String] = [
        line(APK, rig.refresh_args()),
        line(APK, _list_args()),
        line(APK, pin),
        line(APK, rig.upgrade_args()),
    ]
    assert_equal(rig.calls(), want)
    assert_equal(line(APK, pin), "/sbin/apk --wait 300 add -q hostkeeper=0.1.80-r0")


def test_security_scope_upgrades_the_kernel_only() raises:
    var rig = Rig(String(LISTING))
    var pin = rig.pin_args("hostkeeper=0.1.80-r0")
    var upgrade = rig.locked(["upgrade", "-q", "linux-lts"])
    rig.ok(pin)
    rig.ok(upgrade)
    _run(rig, LinuxScope.SECURITY, _own())
    var want: List[String] = [
        line(APK, rig.refresh_args()), line(APK, _list_args()), line(APK, pin), line(APK, upgrade)
    ]
    assert_equal(rig.calls(), want)


def test_security_scope_without_a_kernel_installs_nothing() raises:
    var rig = Rig(String(NO_KERNEL_LISTING))
    var pin = rig.pin_args("hostkeeper=0.1.80-r0")
    rig.ok(pin)
    _run(rig, LinuxScope.SECURITY, _own())
    var want: List[String] = [line(APK, rig.refresh_args()), line(APK, _list_args()), line(APK, pin)]
    assert_equal(rig.calls(), want)


def test_no_own_package_with_an_update_runs_no_pin() raises:
    var rig = Rig(String(NO_OWN_LISTING))
    rig.ok(rig.upgrade_args())
    _run(rig, LinuxScope.ALL, _own())
    var want: List[String] = [
        line(APK, rig.refresh_args()), line(APK, _list_args()), line(APK, rig.upgrade_args())
    ]
    assert_equal(rig.calls(), want)


def test_failed_upgrade_is_an_install_failure() raises:
    var rig = Rig(String(NO_OWN_LISTING))
    rig.tool.always(
        APK, rig.upgrade_args(), exited(1, "", "ERROR: unable to lock database: Resource temporarily unavailable")
    )
    assert_equal(
        _failure(rig, LinuxScope.ALL),
        _failed("apk upgrade failed with exit code 1: ERROR: unable to lock database: Resource temporarily unavailable"),
    )


def test_failed_refresh_runs_nothing_after_it() raises:
    var rig = Rig(String(LISTING))
    rig.tool.always(APK, rig.refresh_args(), exited(99, "", ""))
    assert_equal(_failure(rig, LinuxScope.ALL), _failed("apk update failed with exit code 99"))
    var want: List[String] = [line(APK, rig.refresh_args())]
    assert_equal(rig.calls(), want)


def test_lock_wait_reaches_each_locking_run() raises:
    var rig = Rig(String(LISTING), 42)
    var pin = rig.pin_args("hostkeeper=0.1.80-r0")
    rig.ok(pin)
    rig.ok(rig.upgrade_args())
    _run(rig, LinuxScope.ALL, _own())
    var want: List[String] = [
        "/sbin/apk --wait 42 update -q",
        "/sbin/apk version -l <",
        "/sbin/apk --wait 42 add -q hostkeeper=0.1.80-r0",
        "/sbin/apk --wait 42 upgrade -q",
    ]
    assert_equal(rig.calls(), want)


def test_name_is_apk() raises:
    assert_equal(Rig("", 1).apk.name(), "apk")


def test_at_host_builds_with_the_largest_lock_wait() raises:
    assert_equal(apk_at_host(UInt64.max).name(), "apk")
    assert_equal(apk_at_host(300).name(), "apk")


def test_failed_listing_pins_and_upgrades_nothing() raises:
    var rig = Rig(String(LISTING))
    rig.tool.always(APK, _list_args(), exited(1, "", "ERROR: No such file or directory"))
    assert_equal(
        _failure(rig, LinuxScope.ALL), _failed("apk version failed with exit code 1: ERROR: No such file or directory")
    )
    var want: List[String] = [line(APK, rig.refresh_args()), line(APK, _list_args())]
    assert_equal(rig.calls(), want)


def test_failed_pin_runs_no_upgrade() raises:
    var rig = Rig(String(LISTING))
    var pin = rig.pin_args("hostkeeper=0.1.80-r0")
    rig.tool.always(APK, pin, exited(1, "", "ERROR: unable to lock"))
    assert_equal(_failure(rig, LinuxScope.ALL), _failed("apk add (pin) failed with exit code 1: ERROR: unable to lock"))
    var want: List[String] = [line(APK, rig.refresh_args()), line(APK, _list_args()), line(APK, pin)]
    assert_equal(rig.calls(), want)


def test_an_own_kernel_is_pinned_and_not_upgraded() raises:
    var rig = Rig(String(NO_OWN_LISTING))
    var pin = rig.pin_args("linux-lts=6.12.1-r0")
    rig.ok(pin)
    var own: List[String] = ["linux-lts"]
    _run(rig, LinuxScope.SECURITY, own)
    var want: List[String] = [line(APK, rig.refresh_args()), line(APK, _list_args()), line(APK, pin)]
    assert_equal(rig.calls(), want)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
