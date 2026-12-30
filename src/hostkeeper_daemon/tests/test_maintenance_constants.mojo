# =============================================================================
# test_maintenance_constants.mojo -- the constants the apt install and the maintenance run both hold are one value: a copy cannot
# drift.
# =============================================================================
#
# `hostkeeper_daemon.apt_packages` (the apt install, kept from step H20) declares its own `ENV`, `APT_GET` and `INSTALL_DEADLINE_SECS`,
# and its own reading of a held dpkg lock (`_lock_held`, over the busy needles of `hostkeeper_install.apt_parse`); the maintenance
# package declares the same in `linux_apt`, `look_apt`, `linux` (and `look_apt.lock_held`), and the shutdown probe's `systemctl` is the
# maintenance reboot's. Neither package may import the other's copy, so this test holds them equal.
#
# Tests:
#   * test_the_apt_installs_constants_equal_those_of_the_maintenance_package: the `env` program, the `apt-get` program and the longest
#     an install runs of `apt_packages` equal those of `linux_apt`, `look_apt` and `linux`, and their values are the literal paths and
#     3600 seconds. Catches an apt path or an install deadline changed in one of the two places.
#   * test_a_held_lock_is_read_the_same_by_the_install_and_the_look: for every busy needle and every exit (0, 100, a signal), and for
#     text with none, `apt_packages._lock_held` and `look_apt.lock_held` answer alike. Catches the install and the look disagreeing
#     on when the package manager's lock is held.
#   * test_the_probe_and_the_reboot_run_the_same_systemctl: `shutdown_probe.SYSTEMCTL` is `linux_rebooter.SYSTEMCTL`,
#     `/usr/bin/systemctl`. Catches the probe asking one program and the reboot another.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_install.apt_parse import BUSY

from hostkeeper_daemon.apt_packages import APT_GET, ENV, INSTALL_DEADLINE_SECS, _lock_held
from hostkeeper_daemon_health.shutdown_probe import SYSTEMCTL as PROBE_SYSTEMCTL
from hostkeeper_daemon_maintenance.linux import INSTALL_DEADLINE_SECS as MAINTENANCE_INSTALL_DEADLINE_SECS
from hostkeeper_daemon_maintenance.linux_apt import ENV as MAINTENANCE_ENV
from hostkeeper_daemon_maintenance.linux_rebooter import SYSTEMCTL as REBOOT_SYSTEMCTL
from hostkeeper_daemon_maintenance.look_apt import APT_GET as MAINTENANCE_APT_GET
from hostkeeper_daemon_maintenance.look_apt import lock_held


# Proves the apt install's `env`, `apt-get` and install deadline are the maintenance package's, and the literal values the host has:
# `/usr/bin/env`, `/usr/bin/apt-get`, 3600 seconds. Catches an apt path or an install deadline changed in one of the two places.
def test_the_apt_installs_constants_equal_those_of_the_maintenance_package() raises:
    assert_equal(String(ENV), String(MAINTENANCE_ENV))
    assert_equal(String(APT_GET), String(MAINTENANCE_APT_GET))
    assert_equal(Int(INSTALL_DEADLINE_SECS), Int(MAINTENANCE_INSTALL_DEADLINE_SECS))
    assert_equal(String(ENV), "/usr/bin/env")
    assert_equal(String(APT_GET), "/usr/bin/apt-get")
    assert_equal(Int(INSTALL_DEADLINE_SECS), 3600)


# Proves the install and the look read a held lock alike: over every busy needle, with exit 0, exit 100 and no exit (a signal), and
# over text that holds none, `_lock_held` of the install and `lock_held` of the look give the same answer. Catches the install and the
# look disagreeing on when the package manager's lock is held.
def test_a_held_lock_is_read_the_same_by_the_install_and_the_look() raises:
    var texts = List[String]()
    var needles = BUSY()
    for i in range(len(needles)):
        texts.append("E: " + needles[i] + " (held by 41)")
    texts.append("E: Unable to locate package web")
    texts.append("")
    var codes = List[Optional[Int]]()
    codes.append(Optional[Int](0))
    codes.append(Optional[Int](100))
    codes.append(Optional[Int]())
    for text in texts:
        for code in codes:
            assert_equal(_lock_held(code, text), lock_held(code, text), text)


# Proves the shutdown probe and the reboot ask the same `systemctl`: `shutdown_probe.SYSTEMCTL` and `linux_rebooter.SYSTEMCTL` are
# `/usr/bin/systemctl`. Catches the probe asking one program and the reboot another.
def test_the_probe_and_the_reboot_run_the_same_systemctl() raises:
    assert_equal(String(PROBE_SYSTEMCTL), String(REBOOT_SYSTEMCTL))
    assert_equal(String(REBOOT_SYSTEMCTL), "/usr/bin/systemctl")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
