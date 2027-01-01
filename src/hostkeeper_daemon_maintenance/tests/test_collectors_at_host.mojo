# =============================================================================
# test_collectors_at_host.mojo -- what a Linux look reports under each scope, over the real collectors on a fake host root, and
# which collectors a platform gets.
# =============================================================================
#
# Port of crates/hostkeeper-daemon/tests/maintenance_scope.rs (its scope half) and of the Linux rows of the Rust `at_host`. The
# Rust test drives the daemon's `maintenance_source` from the command line; the daemon wiring is step H18's, so this test drives
# the sink the daemon will be given: `of_host` over `linux_with` (the host, reboot and apt collectors over a fake `uname`, a
# fake `apt-get` that writes an Ubuntu 24.04 simulation, and the files of a scratch root) under the scope the flag word parses to.
# A manual clock and a dispatcher that keeps the look until the test runs it make it hermetic. The fake host holds a package
# `openssl` that `placed.json` records for a service, and the simulation lists `hostkeeper`, the daemon's own package.
#
# Files read, staged by the BUCK `test_data` of this file: `fixtures/maintenance/apt/ubuntu_2404.txt`, from
# //crates/hostkeeper-daemon:tests/fixtures/maintenance (the same entry as test_look_apt_collect.mojo).
#
#  * the_scope_flag_decides_which_updates_the_look_reports -- with the scope the word `security` parses to (and the default)
#    the installed security updates and the kernel meta-package are due, and neither `vim-tiny`, an update of no security
#    origin, nor the new kernel image and modules, not installed yet, are; with the scope `all` they are due as well; in both,
#    `openssl` (recorded in `placed.json`) and `hostkeeper` are never due, the look did not fail and the package manager's lock
#    was never waited for. Catches a scope that is parsed and not passed to the look, and a sink that reads another
#    `placed.json` than the roots it was given.
#  * collectors_at_host_names_host_and_reboot_on_linux_and_openrc_and_the_six_on_a_mac -- a Linux and an OpenRC host get the
#    collectors `host` and `reboot` first, a Mac gets `macos`, `boot`, `mac`, `xcode`, `update-account` and `mdm`, in that order,
#    and a platform that is none of the three gets none. Catches a Mac given Linux collectors or none, a Linux host given none,
#    and a changed order of the Mac's. Nothing runs: the names are read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_placed.fs import RealFs
from hostkeeper_placed.roots import Roots
from hostkeeper_steps._sys import join, read_text

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.collectors import (
    HOST_LINUX,
    HOST_MACOS,
    HOST_OPENRC,
    collectors_at_host,
    linux_with,
)
from hostkeeper_daemon_maintenance.facts import of_host
from hostkeeper_daemon_maintenance.host import UNAME
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_apt import APT_GET
from hostkeeper_daemon_maintenance.testing_collectors import ManualDispatch
from hostkeeper_daemon_maintenance.testing_look import RecordingLog, START, labels_of, mkdir, put, put_empty, scratch
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, RecordedWaits, success
from hostkeeper_daemon_maintenance.unix_source import UnixSource

comptime _UBUNTU = "fixtures/maintenance/apt/ubuntu_2404.txt"
"""`apt-get --simulate -qq dist-upgrade` on an Ubuntu 24.04 host: security updates, a new kernel, `vim-tiny` from `noble-updates`
alone, and hostkeeper's own package."""

comptime _LOCK_WAIT_SECS: UInt64 = 600
"""How long the package manager's lock would be waited for."""

comptime _PLACED = '{"schema": 1, "installed": {"tls": {"installer": "apt", "package": "openssl"}}}'
"""A `placed.json` that records `openssl` as the package of the service `tls`."""


def _words(first: String) -> List[String]:
    var out = List[String]()
    out.append(first.copy())
    return out^


def _words2(first: String, second: String) -> List[String]:
    var out = _words(first)
    out.append(second.copy())
    return out^


def _words3(first: String, second: String, third: String) -> List[String]:
    var out = _words2(first, second)
    out.append(third.copy())
    return out^


def _reported(name: String, scope: LinuxScope) raises -> List[String]:
    """The labels due after one look under `scope` on a fake host whose `placed.json` records `openssl`."""
    var dir = scratch(name)
    put(dir, "/placed.json", _PLACED)
    put_empty(dir, "/usr/bin/apt-get")
    put(dir, "/etc/os-release", 'ID=ubuntu\nVERSION_ID="24.04"\n')
    mkdir(dir, "/lib/modules/6.8.0-40-generic/kernel")
    put(dir, "/proc/sys/kernel/random/boot_id", "00000000-0000-4000-8000-000000000000\n")
    var tool = KeyedToolRunner()
    tool.always(UNAME, _words("-r"), success("6.8.0-40-generic\n"))
    tool.always(APT_GET, _words2("update", "-qq"), success(""))
    tool.always(APT_GET, _words3("--simulate", "-qq", "dist-upgrade"), success(read_text(_UBUNTU)))
    var waits = RecordedWaits()
    var root = HostRoot.at(dir)
    var dispatch = ManualDispatch()
    var facts = of_host(
        linux_with(tool, waits, root.copy(), root.copy(), _LOCK_WAIT_SECS),
        Roots(dir, join(dir, "units"), join(dir, "packages")),
        RealFs("/"),
        scope,
        UnixSource.manual(START),
        dispatch.copy(),
        RecordingLog(),
    )
    assert_true(Bool(facts), "a host with collectors has facts")
    _ = facts.value().report()
    assert_true(dispatch.run_next())
    var report = facts.value().report()
    assert_equal(report.look_failed, "")
    assert_equal(len(waits.waits()), 0)
    return labels_of(report)


def test_the_scope_flag_decides_which_updates_the_look_reports() raises:
    var security = _words3("libc6", "libc-bin", "linux-generic")
    assert_equal(_reported("scope-default", LinuxScope(LinuxScope.SECURITY)), security)
    assert_equal(_reported("scope-security", LinuxScope.parse("security")), security)
    var all = _words3("libc6", "libc-bin", "linux-image-6.8.0-45-generic")
    all.append("linux-modules-6.8.0-45-generic")
    all.append("linux-generic")
    all.append("vim-tiny")
    assert_equal(_reported("scope-all", LinuxScope.parse("all")), all)


# Proves the collectors of each host in order: `host` then `reboot` on Linux and OpenRC; on a Mac exactly `macos`, `boot`, `mac`,
# `xcode`, `update-account` and `mdm`; none for a host kind it does not know. Catches a Mac report missing a collector, or one in
# another order.
def test_collectors_at_host_names_host_and_reboot_on_linux_and_openrc_and_the_six_on_a_mac() raises:
    var linux = collectors_at_host(HOST_LINUX, 0)
    assert_true(linux.count() >= 2)
    assert_equal(linux.name_at(0), "host")
    assert_equal(linux.name_at(1), "reboot")
    var openrc = collectors_at_host(HOST_OPENRC, 0)
    assert_true(openrc.count() >= 2)
    assert_equal(openrc.name_at(0), "host")
    assert_equal(openrc.name_at(1), "reboot")
    var mac = collectors_at_host(HOST_MACOS, 0)
    assert_equal(mac.count(), 6)
    var names = [String("macos"), String("boot"), String("mac"), String("xcode"), String("update-account"), String("mdm")]
    for i in range(6):
        assert_equal(mac.name_at(i), names[i])
    assert_equal(mac.name_at(6), "")
    var other = collectors_at_host(99, 0)
    assert_equal(other.count(), 0)
    assert_equal(other.name_at(0), "")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
