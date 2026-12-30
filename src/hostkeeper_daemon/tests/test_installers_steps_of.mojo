# =============================================================================
# test_installers_steps_of.mojo -- the steps of an installer a service is recorded as installed by, read from the installer itself
# (`steps_of`, the second half of `steps_for`): the repository installer's, the `macos-pkg` installer's, and the refusal of an
# installer this daemon has no steps of.
# =============================================================================
#
# The port of the second half of `steps_for` of crates/hostkeeper-daemon/src/installers.rs. Its Rust tests read installers from
# `placed.json` text (ported in test_installers_unit.mojo), where an unknown name is refused when it is parsed; these tests take the
# installer value itself, which a name read from `placed.json` never gives but a caller that has read the installer may.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_config.names import ServiceName
from hostkeeper_release.installer import Installer

from hostkeeper_daemon.installers import Steps, steps_of


# Proves `apt` has the repository installer's steps and `macos-pkg` the `macos-pkg` installer's, each saying which installer it is
# of. Catches steps of the wrong kind for an installer.
def test_a_known_installer_has_its_steps() raises:
    var web = ServiceName.parse("web")
    var apt = steps_of(web, Installer.APT)
    assert_equal(apt.kind, Steps.REPOSITORY)
    assert_true(apt.installer() == Installer.APT)
    var mac = steps_of(web, Installer.MACOS_PKG)
    assert_equal(mac.kind, Steps.MACOS_PKG)
    assert_true(mac.installer() == Installer.MACOS_PKG)


# Proves an installer value that is neither a repository installer of this build nor `macos-pkg` is refused with a text that names
# the service and says this daemon has no steps of the installer, and that no steps are made for it. Catches an installer value of
# a newer build run as the `macos-pkg` installer, or refused without the service's name.
def test_an_installer_with_no_steps_is_refused_naming_the_service() raises:
    var web = ServiceName.parse("web")
    var text = String()
    try:
        _ = steps_of(web, Installer(2))
    except e:
        text = String(e)
    assert_true(text.startswith("web is installed by the installer "), text)
    assert_true(text.endswith(", which this daemon has no steps of"), text)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
