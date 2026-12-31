# =============================================================================
# test_linux_dnf.mojo -- the dnf upgrader of the maintenance hook's `linux` kind: the arguments of each `dnf` call by scope, the
# kernel step of the security scope over a fixture listing, and the failures, asserted by equality.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_linux/dnf_tests.rs, all ten tests. Files read, staged by the BUCK
# `test_data` of this file: `fixtures/maintenance/dnf/check_update.txt` (it starts with an empty line, kept) from
# //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the two `FakeLaunchctl`s (the listing's and the upgrade's) are one `KeyedToolRunner`, so the whole
# sequence of calls is one list (the Rust asserted each fake's calls, not their order across the two); the upgrader holds its lock
# wait (300 here), which only changes the deadlines (test_linux_deadlines.mojo).
#
# Tests:
#   test_name_is_dnf  -- the upgrader is named `dnf`. Catches a renamed upgrader (its name is in the logs).
#   test_scope_all_runs_one_upgrade_with_excludes  -- scope all runs one upgrade that excludes each own package in byte order
#       (an unsorted own list is given) and never lists the updates. Catches an own package upgraded, an exclusion order that
#       depends on the order the list arrived in, a listing run for a scope that needs none.
#   test_scope_security_upgrades_listed_kernels  -- scope security upgrades the security updates, lists the updates left and
#       upgrades the kernel packages the fixture lists, by name, after the excludes. Catches a kernel update with no advisory left
#       behind, which the look reports due and the check after the install then halts the host on.
#   test_scope_security_without_kernel_upgrades_security_only  -- no kernel among the listed updates (exit 100), or nothing listed
#       (exit 0), runs the security upgrade and the listing only. Catches a kernel upgrade run with no package named.
#   test_own_kernel_package_is_excluded_not_upgraded  -- a kernel package hostkeeper installs is excluded and left out of the
#       kernel upgrade. Catches hostkeeper's own package moved by the kernel step.
#   test_repeated_kernel_is_named_once  -- a kernel listed for two architectures is upgraded once. Catches a double name.
#   test_failed_security_upgrade_stops_the_install  -- a failed security upgrade fails with the step, its exit and the first line
#       of its standard error, and neither the listing nor the kernel upgrade runs. Catches going on to the kernel after the
#       security upgrade failed.
#   test_failed_listing_stops_before_the_kernel_upgrade  -- `dnf check-update` exiting 1 fails naming the listing and no kernel
#       upgrade runs. Catches an exit 1 taken for "updates available".
#   test_failed_kernel_upgrade_is_reported  -- a failed kernel upgrade names the kernel step. Catches a failure swallowed.
#   test_at_host_builds_both_ports  -- the upgrader of the host builds for the largest lock wait with no run. Catches an
#       overflow of the lock wait at build time.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.linux import REASON_INSTALL_FAILED, Upgrade
from hostkeeper_daemon_maintenance.linux_dnf import DnfUpgrade, UPDATES_AVAILABLE, dnf_at_host
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_dnf import DNF
from hostkeeper_daemon_maintenance.testing_linux import line, rendered
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, exited, success
from hostkeeper_daemon_maintenance.texts import name_set
from hostkeeper_steps._sys import read_text

comptime CHECK_FIXTURE = "fixtures/maintenance/dnf/check_update.txt"
comptime NO_KERNEL = "openssl.x86_64     1:3.2.2-6.el9_5     baseos\n"


# The upgrader over a scripted `dnf`.
struct Rig(Movable):
    var tool: KeyedToolRunner
    var dnf: DnfUpgrade[KeyedToolRunner]

    def __init__(out self):
        self.tool = KeyedToolRunner()
        self.dnf = DnfUpgrade[KeyedToolRunner](self.tool.copy(), 300)

    # Scripts a `dnf` run with `args` that succeeds.
    def ok(self, args: List[String]):
        self.tool.always(DNF, args, success(""))

    # Scripts the listing: `dnf check-update -q` exits `code` and prints `text`.
    def listing(self, code: Int, text: String):
        self.tool.always(DNF, _check_args(), exited(code, text, ""))

    def calls(self) -> List[String]:
        return rendered(self.tool.calls())


def _check_args() -> List[String]:
    return ["check-update", "-q"]


def _security_args() -> List[String]:
    return ["-y", "-q", "upgrade", "--security"]


def _run(rig: Rig, scope: Int, own: List[String]) raises:
    rig.dnf.upgrade(Upgrade(LinuxScope(scope), name_set(own)))


# The failure of an upgrade that must fail; one that succeeded stops the test.
def _failure(rig: Rig, scope: Int, own: List[String]) raises -> KindError:
    try:
        rig.dnf.upgrade(Upgrade(LinuxScope(scope), name_set(own)))
    except e:
        return e.copy()
    raise Error("the upgrade succeeded, a failure was expected")


def _failed(detail: String) -> KindError:
    return KindError.failed(REASON_INSTALL_FAILED, detail)


def _no_own() -> List[String]:
    return List[String]()


def test_name_is_dnf() raises:
    assert_equal(Rig().dnf.name(), "dnf")
    assert_equal(UPDATES_AVAILABLE, 100)


def test_scope_all_runs_one_upgrade_with_excludes() raises:
    var rig = Rig()
    var all: List[String] = ["-y", "-q", "upgrade", "--exclude=hostkeeper", "--exclude=tierstore"]
    rig.ok(all)
    var own: List[String] = ["tierstore", "hostkeeper"]
    _run(rig, LinuxScope.ALL, own)
    var want: List[String] = [line(DNF, all)]
    assert_equal(rig.calls(), want)


def test_scope_security_upgrades_listed_kernels() raises:
    var rig = Rig()
    var security: List[String] = ["-y", "-q", "upgrade", "--security", "--exclude=hostkeeper"]
    var kernel: List[String] = ["-y", "-q", "upgrade", "--exclude=hostkeeper", "kernel", "kernel-core"]
    rig.ok(security)
    rig.ok(kernel)
    rig.listing(100, read_text(CHECK_FIXTURE))
    var own: List[String] = ["hostkeeper"]
    _run(rig, LinuxScope.SECURITY, own)
    var want: List[String] = [line(DNF, security), line(DNF, _check_args()), line(DNF, kernel)]
    assert_equal(rig.calls(), want)


def test_scope_security_without_kernel_upgrades_security_only() raises:
    var codes: List[Int] = [100, 0]
    var texts: List[String] = [String(NO_KERNEL), String("")]
    for i in range(2):
        var rig = Rig()
        rig.ok(_security_args())
        rig.listing(codes[i], texts[i])
        _run(rig, LinuxScope.SECURITY, _no_own())
        var want: List[String] = [line(DNF, _security_args()), line(DNF, _check_args())]
        assert_equal(rig.calls(), want)


def test_own_kernel_package_is_excluded_not_upgraded() raises:
    var rig = Rig()
    var security: List[String] = ["-y", "-q", "upgrade", "--security", "--exclude=kernel-core"]
    var kernel: List[String] = ["-y", "-q", "upgrade", "--exclude=kernel-core", "kernel"]
    rig.ok(security)
    rig.ok(kernel)
    rig.listing(100, read_text(CHECK_FIXTURE))
    var own: List[String] = ["kernel-core"]
    _run(rig, LinuxScope.SECURITY, own)
    var want: List[String] = [line(DNF, security), line(DNF, _check_args()), line(DNF, kernel)]
    assert_equal(rig.calls(), want)


def test_repeated_kernel_is_named_once() raises:
    var rig = Rig()
    var kernel: List[String] = ["-y", "-q", "upgrade", "kernel"]
    rig.ok(_security_args())
    rig.ok(kernel)
    rig.listing(
        100,
        "kernel.x86_64   5.14.0-503.14.1.el9_5   baseos\nkernel.noarch   5.14.0-503.14.1.el9_5   baseos\n",
    )
    _run(rig, LinuxScope.SECURITY, _no_own())
    var want: List[String] = [line(DNF, _security_args()), line(DNF, _check_args()), line(DNF, kernel)]
    assert_equal(rig.calls(), want)


def test_failed_security_upgrade_stops_the_install() raises:
    var rig = Rig()
    rig.tool.always(DNF, _security_args(), exited(1, "", "Error: Failed to download metadata for repo\nmore\n"))
    assert_equal(
        _failure(rig, LinuxScope.SECURITY, _no_own()),
        _failed("dnf upgrade --security failed with exit code 1: Error: Failed to download metadata for repo"),
    )
    var want: List[String] = [line(DNF, _security_args())]
    assert_equal(rig.calls(), want)


def test_failed_listing_stops_before_the_kernel_upgrade() raises:
    var rig = Rig()
    rig.ok(_security_args())
    rig.tool.always(DNF, _check_args(), exited(1, "", ""))
    assert_equal(
        _failure(rig, LinuxScope.SECURITY, _no_own()), _failed("dnf check-update failed with exit code 1")
    )
    var want: List[String] = [line(DNF, _security_args()), line(DNF, _check_args())]
    assert_equal(rig.calls(), want)


def test_failed_kernel_upgrade_is_reported() raises:
    var rig = Rig()
    var kernel: List[String] = ["-y", "-q", "upgrade", "kernel", "kernel-core"]
    rig.ok(_security_args())
    rig.tool.always(DNF, kernel, exited(1, "", "boom"))
    rig.listing(100, read_text(CHECK_FIXTURE))
    assert_equal(
        _failure(rig, LinuxScope.SECURITY, _no_own()), _failed("dnf upgrade kernel failed with exit code 1: boom")
    )
    var want: List[String] = [line(DNF, _security_args()), line(DNF, _check_args()), line(DNF, kernel)]
    assert_equal(rig.calls(), want)


def test_at_host_builds_both_ports() raises:
    assert_equal(dnf_at_host(UInt64.max).name(), "dnf")
    assert_equal(dnf_at_host(300).name(), "dnf")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
