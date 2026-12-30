# =============================================================================
# test_unit_links_native_installer.mojo -- which recorded installers the start's repair of dangling unit links reaches: a native one,
# and no other.
# =============================================================================
#
# The port of the filter of `repair` of crates/hostkeeper-daemon/src/unit_links.rs (the `BTreeSet` of services whose installer is
# native). The Rust tests of the repair (ported in test_archive_units_a.mojo and test_archive_units_b.mojo) run it over a record
# read from `placed.json`; the filter is `is_native_installer` here, over the installer the record names.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_false, assert_true

from hostkeeper_release.installer import ARCHIVE_INSTALLER

from hostkeeper_daemon.unit_links import is_native_installer


# Proves `apt` and `macos-pkg` are native installers. Catches a repair that reaches no service of a native installer.
def test_apt_and_macos_pkg_are_native() raises:
    assert_true(is_native_installer(Optional[String]("apt")))
    assert_true(is_native_installer(Optional[String]("macos-pkg")))


# Proves a service with no installer recorded, the archive installer's name and a name that is no installer are not native, so the
# repair leaves their links. Catches a repair that removes the links of a service it does not know the installer of.
def test_no_installer_the_archive_and_an_unknown_name_are_not_native() raises:
    assert_false(is_native_installer(Optional[String]()))
    assert_false(is_native_installer(Optional[String](String(ARCHIVE_INSTALLER))))
    assert_false(is_native_installer(Optional[String]("later-format")))
    assert_false(is_native_installer(Optional[String]("")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
