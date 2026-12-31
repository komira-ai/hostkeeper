# =============================================================================
# test_installers_unit.mojo -- the installer of each installed service, and the steps that run it.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-daemon/src/installers_tests.rs, both:
# a_service_with_no_installer_recorded_has_none and
# a_recorded_installer_is_read_apt_and_macos_pkg_have_steps_and_one_without_is_refused.
#
# Not ported: none.
#
# Deviations from the Rust: an error is the `String` the functions raise, where Rust returns `Err(String)`; `Steps` is the struct with a
# `kind` (`Steps.REPOSITORY`, `Steps.MACOS_PKG`) where Rust has the enum `Steps::Repository(_)` and `Steps::MacosPkg`.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.names import ServiceName
from hostkeeper_placed.store import InstalledEntry, PlacedRecord
from hostkeeper_release.installer import Installer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.installers import Steps, installer_of, steps_for


def _web() raises -> ServiceName:
    return ServiceName.parse("web")


# The error `installer_of` raises for `record`, none when it answers.
def _installer_error(record: PlacedRecord) raises -> Optional[String]:
    try:
        _ = installer_of(record, _web())
    except e:
        return Optional[String](String(e))
    return None


# The error `steps_for` raises for `record`, none when it answers.
def _steps_error(record: PlacedRecord) raises -> Optional[String]:
    try:
        _ = steps_for(record, _web())
    except e:
        return Optional[String](String(e))
    return None


# The installer of `record`'s `web`, which must be recorded and known.
def _installer(record: PlacedRecord) raises -> Installer:
    var found = installer_of(record, _web())
    assert_true(Bool(found), "an installer")
    return found.value()


# The steps of `record`'s `web`, which must have some.
def _steps(record: PlacedRecord) raises -> Steps:
    var found = steps_for(record, _web())
    assert_true(Bool(found), "steps")
    return found.take()


# Proves a service with no installer recorded has no installer and no steps. Catches a record with no entry read as an installer or as an
# error.
def test_a_service_with_no_installer_recorded_has_none() raises:
    var record = PlacedRecord()
    assert_false(Bool(installer_of(record, _web())))
    assert_false(Bool(steps_for(record, _web())))


# Proves a recorded `apt` has the repository installer's steps, a recorded `macos-pkg` the `macos-pkg` installer's, and an installer this
# daemon has no steps of (`oci-image`, `later-format`) is refused with the text naming the service and the installer, from both
# `installer_of` and `steps_for`. Catches a service installed by an unknown installer being treated as the repository installer's, or
# refused without what is recorded.
def test_a_recorded_installer_is_read_apt_and_macos_pkg_have_steps_and_one_without_is_refused() raises:
    var record = PlacedRecord()
    record.put_installed("web", InstalledEntry.new("apt"))
    assert_true(_installer(record) == Installer.APT)
    var steps = _steps(record)
    assert_equal(steps.kind, Steps.REPOSITORY)
    assert_true(steps.installer() == Installer.APT)
    record.put_installed("web", InstalledEntry.new("macos-pkg"))
    assert_true(_installer(record) == Installer.MACOS_PKG)
    var mac = _steps(record)
    assert_equal(mac.kind, Steps.MACOS_PKG)
    assert_true(mac.installer() == Installer.MACOS_PKG)
    var names: List[String] = ["oci-image", "later-format"]
    for name in names:
        record.put_installed("web", InstalledEntry.new(name))
        var refused = "web is installed by the installer " + debug_str(name) + ", which this daemon has no steps of"
        var of_error = _installer_error(record)
        assert_true(Bool(of_error), name)
        assert_equal(of_error.value(), refused)
        var steps_error = _steps_error(record)
        assert_true(Bool(steps_error), name)
        assert_equal(steps_error.value(), refused)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
