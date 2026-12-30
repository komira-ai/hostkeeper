# =============================================================================
# test_linux_picks.mojo -- the package manager of a Linux host: `apt-get`, else `dnf`, else `apk`, by the files under the host's
# root.
# =============================================================================
#
# The port of `the_package_manager_is_picked_apt_then_dnf_then_apk` of crates/hostkeeper-daemon/tests/maintenance_linux.rs, over a
# scratch directory, and two new tests (a directory is not a program; what a `HostUpgrader` calls itself). Nothing is run: `HostUpgrader` holds the
# host's own programs (`ProcessToolRunner`), so a test reaches only its name.
#
# Tests:
#   test_the_package_manager_is_picked_apt_then_dnf_then_apk  -- an empty root gives no upgrader; `sbin/apk` gives `apk`; with
#       `usr/bin/dnf` as well, `dnf`; with `usr/bin/apt-get` as well, `apt`. Catches a host with `dnf` and `apk` both installed
#       upgraded by the wrong one, or a directory named like a program taken for it.
#   test_a_program_that_is_a_directory_is_not_a_package_manager  -- a directory at `usr/bin/apt-get` is no package manager.
#       Catches the pick made by existence instead of by a regular file.
#   test_the_host_upgrader_names_the_chosen_manager  -- a `HostUpgrader` of each kind answers the name of its manager (`apt`,
#       `dnf`, `apk`). Catches a name taken from the wrong member, which is what a log line says the host was upgraded with.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.linux_apk import apk_at_host
from hostkeeper_daemon_maintenance.linux_apt import apt_at_host
from hostkeeper_daemon_maintenance.linux_dnf import dnf_at_host
from hostkeeper_daemon_maintenance.linux_kinds import HostUpgrader, upgrader_under
from hostkeeper_daemon_maintenance.testing_linux import LOCK_WAIT, put
from hostkeeper_steps._sys import mkdir_p, join
from hostkeeper_steps.fakes import scratch
from runtime_paths import test_tmpdir


# The name of the upgrader `upgrader_under` picks under `root`, none when it picks none.
def _name(root: HostRoot) -> Optional[String]:
    var found = upgrader_under(root, LOCK_WAIT)
    if found:
        return Optional[String](found.value().name())
    return Optional[String]()


def test_the_package_manager_is_picked_apt_then_dnf_then_apk() raises:
    var dir = scratch(test_tmpdir(), "linux-pick")
    var root = HostRoot.at(dir)
    assert_false(Bool(_name(root)))
    put(dir, "sbin/apk", "")
    assert_equal(_name(root).value(), "apk")
    put(dir, "usr/bin/dnf", "")
    assert_equal(_name(root).value(), "dnf")
    put(dir, "usr/bin/apt-get", "")
    assert_equal(_name(root).value(), "apt")


def test_a_program_that_is_a_directory_is_not_a_package_manager() raises:
    var dir = scratch(test_tmpdir(), "linux-pick-directory")
    mkdir_p(join(dir, "usr/bin/apt-get"))
    assert_false(Bool(_name(HostRoot.at(dir))))


def test_the_host_upgrader_names_the_chosen_manager() raises:
    var apt = HostUpgrader(HostUpgrader.APT, apt_at_host(1), dnf_at_host(1), apk_at_host(1))
    assert_equal(apt.name(), "apt")
    var dnf = HostUpgrader(HostUpgrader.DNF, apt_at_host(1), dnf_at_host(1), apk_at_host(1))
    assert_equal(dnf.name(), "dnf")
    var apk = HostUpgrader(HostUpgrader.APK, apt_at_host(1), dnf_at_host(1), apk_at_host(1))
    assert_equal(apk.name(), "apk")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
