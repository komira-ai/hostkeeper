# =============================================================================
# test_linux_apt_look.mojo -- the apt install and the apt look agree: what the security install names is what the look reports due.
# =============================================================================
#
# The port of `the_security_install_names_what_the_security_look_reports` of
# crates/hostkeeper-daemon/src/maintenance_linux/apt_tests.rs. Files read, staged by the BUCK `test_data` of this file:
# `fixtures/maintenance/apt/{ubuntu_2404,debian12_security,debian12_held,nothing_to_do,ubuntu_2404_new_packages}.txt` from
# //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the look's runner is a `KeyedToolRunner` answering the look's two argument lists (no lock option), and
# its lock wait is `BoundedWaits` (a waiter that records and never sleeps); the Rust used `RecordedWaits::bounded(300)`.
#
# Tests:
#   test_the_security_install_names_what_the_security_look_reports  -- for each of six simulations, the packages
#       `security_names` gives the install equal, in the same order, the labels of the due items the `Apt` collector reports under
#       the security scope. Catches a look that reports a package the install leaves out (so the check after the install halts the
#       host on `update_due`), or an install of a package the look never reported.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_maintenance.collect import Look
from hostkeeper_daemon_maintenance.linux_apt import security_names
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_apt import APT_GET, Apt, parse_apt_simulation
from hostkeeper_daemon_maintenance.testing_tool import BoundedWaits, KeyedToolRunner, RecordedWaits, success
from hostkeeper_steps._sys import read_text

comptime FIXTURES = "fixtures/maintenance/apt/"
comptime ONLY_NEW = (
    "Inst libdrm-amdgpu1 (2.4.125-1ubuntu0.1~24.04.2 Ubuntu:24.04/noble-updates, Ubuntu:24.04/noble-security [amd64])\n"
    "Inst linux-image-6.8.0-151-generic (6.8.0-151.151 Ubuntu:24.04/noble-updates [amd64])\n"
)


def _fixture(name: String) raises -> String:
    return read_text(String(FIXTURES) + name + ".txt")


def test_the_security_install_names_what_the_security_look_reports() raises:
    var simulations = List[String]()
    simulations.append(_fixture("ubuntu_2404"))
    simulations.append(_fixture("debian12_security"))
    simulations.append(_fixture("debian12_held"))
    simulations.append(_fixture("nothing_to_do"))
    simulations.append(_fixture("ubuntu_2404_new_packages"))
    simulations.append(String(ONLY_NEW))
    var own: List[String] = ["hostkeeper"]
    for i in range(len(simulations)):
        var tool = KeyedToolRunner()
        tool.always(APT_GET, ["update", "-qq"], success(""))
        tool.always(APT_GET, ["--simulate", "-qq", "dist-upgrade"], success(simulations[i]))
        var waits = BoundedWaits(300)
        var look = Apt[KeyedToolRunner, RecordedWaits](tool.copy(), waits.lock.copy())
        var section = look.collect(Look(LinuxScope(LinuxScope.SECURITY), own.copy()))
        var reported = List[String]()
        for j in range(len(section.due)):
            reported.append(section.due[j].label)
        var installed = security_names(parse_apt_simulation(simulations[i]).updates, own)
        assert_equal(installed, reported, msg=simulations[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
