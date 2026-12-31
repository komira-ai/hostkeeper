# =============================================================================
# test_repositories_only_registered.mojo -- the native repository installer a host is capable of is announced only when the build
# registers its backend.
# =============================================================================
#
# The port of the filter of `capable` of crates/hostkeeper-daemon/src/repositories.rs (`registered().contains(&found)`). The Rust
# test of `capable` (ported in test_repository_capable.mojo) runs on a build that registers apt, so the arm of a build that does not
# is not reached there; `only_registered` is that filter taking the build's installers, so a test can give it another list.
#
# Not ported: none.
# =============================================================================

from hostkeeper_install.installer import registered
from hostkeeper_release.installer import Installer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.repositories import only_registered


# Proves the installer a host is capable of is kept when the build registers it: this build's own list holds apt, so apt is kept,
# and nothing found stays nothing found. Catches a filter that drops an installer the build has the backend of.
def test_a_registered_installer_is_kept_and_nothing_stays_nothing() raises:
    var kept = only_registered(Optional[Installer](Installer.APT), registered())
    assert_true(Bool(kept))
    assert_true(kept.value() == Installer.APT)
    assert_false(Bool(only_registered(Optional[Installer](), registered())))


# Proves an installer the build does not register is not announced: with a list that holds only `macos-pkg`, or none, apt is
# dropped, and with a list that holds both it is kept. Catches an announcement of an installer whose steps the build cannot run.
def test_an_installer_the_build_does_not_register_is_dropped() raises:
    var only_mac = List[Installer]()
    only_mac.append(Installer.MACOS_PKG)
    assert_false(Bool(only_registered(Optional[Installer](Installer.APT), only_mac)))
    assert_false(Bool(only_registered(Optional[Installer](Installer.APT), List[Installer]())))
    var both = List[Installer]()
    both.append(Installer.MACOS_PKG)
    both.append(Installer.APT)
    var kept = only_registered(Optional[Installer](Installer.APT), both)
    assert_equal(String(kept.value()), "apt")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
