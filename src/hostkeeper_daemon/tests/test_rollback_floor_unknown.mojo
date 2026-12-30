# =============================================================================
# test_rollback_floor_unknown.mojo -- the first release that has an installer, for an installer the table has no row of.
# =============================================================================
#
# The port of `floor_of` of crates/hostkeeper-daemon/src/rollback_floor.rs. The Rust `floor_of` looks the installer up in
# `INSTALLER_FLOORS` and gives `None` for one with no row; its tests (ported in test_rollback_floor_unit.mojo) read the rows of the
# two installers and the archive installer's name, and have no installer value without a row, which the Rust enum has none of and
# the Mojo `Installer` (a number) can hold.
#
# Not ported: none.
# =============================================================================

from hostkeeper_release.installer import Installer
from std.testing import TestSuite, assert_false, assert_true

from hostkeeper_daemon.rollback_floor import floor_of, installer_floors


# Proves an installer with no row has no floor, and that each installer with a row has one, so that the missing row is the only
# cause. Catches a floor of 0.0.0 given to an installer a newer binary installed, which would let every rollback pass it.
def test_an_installer_with_no_row_has_no_floor() raises:
    var rows = installer_floors()
    for i in range(len(rows)):
        assert_true(Bool(floor_of(rows[i].installer)), String(rows[i].installer))
    assert_false(Bool(floor_of(Installer(len(rows) + 5))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
