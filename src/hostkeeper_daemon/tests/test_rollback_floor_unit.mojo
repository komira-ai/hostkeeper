# =============================================================================
# test_rollback_floor_unit.mojo -- the compiled table of the rollback of hostkeeper below an installer of what the host holds.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-daemon/src/rollback_floor_tests.rs, all five:
# each_installer_has_the_release_it_arrived_in, only_a_rollback_is_judged,
# a_rollback_below_the_native_self_update_is_refused_where_hostkeeper_moved,
# a_rollback_below_an_installer_of_a_service_is_refused and
# an_old_record_naming_the_archive_installer_refuses_no_rollback.
#
# Not ported: none.
#
# Deviations from the Rust: `INSTALLER_FLOORS[i].1` is `installer_floors()[i].floor` and `SELF_NATIVE_FLOOR` is read as
# `self_native_floor()` (the same release).
# =============================================================================

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_placed.store import InstalledEntry, PlacedRecord
from hostkeeper_release.installer import ARCHIVE_INSTALLER, Installer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.rollback_floor import below, floor_of, installer_floors, self_native_floor


def _v(text: String) raises -> HostkeeperVersion:
    return HostkeeperVersion.parse(text)


# A `placed.json` whose `installed` entries are `entries`, `(service, installer)`.
def _holding(services: List[String], installers: List[String]) -> PlacedRecord:
    var record = PlacedRecord()
    for i in range(len(services)):
        record.put_installed(services[i], InstalledEntry.new(installers[i]))
    return record^


# `version` with its patch number one lower.
def _one_older(version: HostkeeperVersion) -> HostkeeperVersion:
    return HostkeeperVersion(version.major, version.minor, version.patch - 1)


# Proves `apt` and `macos-pkg` have the release their steps came in (0.1.223 for `macos-pkg`), the rows are in release order, and the
# native self-update floor is after the first. Catches a table row that is missing, changed, or out of order.
def test_each_installer_has_the_release_it_arrived_in() raises:
    var rows = installer_floors()
    var apt = floor_of(Installer.APT)
    assert_true(Bool(apt), "apt has a row")
    assert_true(apt.value() == rows[0].floor)
    var mac = floor_of(Installer.MACOS_PKG)
    assert_true(Bool(mac), "macos-pkg has a row")
    assert_true(mac.value() == _v("0.1.223"))
    assert_true(rows[1].floor > rows[0].floor)
    assert_true(self_native_floor() > rows[0].floor)


# Proves a release that is not older than the binary that runs, or whose version is not `major.minor.patch`, is no rollback and is never
# refused; nor is a rollback on a host that holds nothing. Catches a forward move, or a malformed target, refused as a rollback.
def test_only_a_rollback_is_judged() raises:
    var record = _holding(["web", "hostkeeper"], ["apt", "apt"])
    var running = _v("0.2.0")
    var targets: List[String] = ["0.2.0", "0.3.0", "not.a.version", ""]
    for target in targets:
        assert_false(Bool(below(record, running, target)), target)
    assert_false(Bool(below(PlacedRecord(), running, "0.0.1")))


# Proves, where hostkeeper itself runs from its native package, a rollback below the first release that updates itself through one is
# refused with the text naming both releases, one to that release goes on, and an installer this release has no steps of for hostkeeper
# refuses the same rollback. Catches a native host handed back to a binary that cannot update its package.
def test_a_rollback_below_the_native_self_update_is_refused_where_hostkeeper_moved() raises:
    var running = _v("1.0.0")
    var moved = _holding(["hostkeeper"], ["apt"])
    var floor = self_native_floor()
    var older = _one_older(floor)
    var refused = below(moved, running, String(older))
    assert_true(Bool(refused), "refused")
    assert_equal(
        refused.value(),
        "hostkeeper runs from its native package here, which no release before "
        + String(floor)
        + " updates; "
        + String(older)
        + " is older",
    )
    assert_false(Bool(below(moved, running, String(floor))))
    var unknown = _holding(["hostkeeper"], ["later-format"])
    assert_true(Bool(below(unknown, running, String(older))))


# Proves a rollback below the release an installer of a service's version arrived in is refused naming the service, one to that release
# goes on, and an installer with no row refuses every rollback. Catches a service's version left behind by a rollback to a binary that
# cannot run it.
def test_a_rollback_below_an_installer_of_a_service_is_refused() raises:
    var running = _v("1.0.0")
    var apt = installer_floors()[0].floor
    var older = _one_older(apt)
    var record = _holding(["web"], ["apt"])
    var refused = below(record, running, String(older))
    assert_true(Bool(refused), "refused")
    assert_equal(
        refused.value(),
        "web is installed by apt, which no release before " + String(apt) + " has; " + String(older) + " is older",
    )
    assert_false(Bool(below(record, running, String(apt))))
    var later = _holding(["db"], ["later-format"])
    var unknown = below(later, running, "0.9.0")
    assert_true(Bool(unknown), "refused")
    assert_equal(
        unknown.value(),
        'db is installed by "later-format", which this release has no steps of; 0.9.0 is older than this release',
    )


# Proves an old record that names the archive installer holds no version this binary runs, so no rollback is judged below it, while any
# other name this release has no steps of still refuses. Catches the deleted archive installer blocking every rollback.
def test_an_old_record_naming_the_archive_installer_refuses_no_rollback() raises:
    var running = _v("1.0.0")
    var archive = _holding(["web", "hostkeeper"], [String(ARCHIVE_INSTALLER), String(ARCHIVE_INSTALLER)])
    assert_false(Bool(below(archive, running, "0.0.1")))
    var mixed = _holding(["web", "db"], [String(ARCHIVE_INSTALLER), "later-format"])
    assert_true(Bool(below(mixed, running, "0.0.1")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
