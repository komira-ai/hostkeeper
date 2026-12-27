# =============================================================================
# test_installer.mojo -- the registry of this build's installers.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/installer.rs (its one test, under the same
# name). The Rust `backend_of` answers `Option<&dyn Backend>`; the Mojo one answers
# `Optional[Backend]`, the repository installer's backend struct of
# `hostkeeper_install.repository_backend` (the repository modules are ported by
# other steps of this area), which names its installer with `installer()`.
#
# New in the Mojo port: `REGISTERED` is a function (`registered()`), the order a native
# installer's `stage` is given is built and read back, and `macos-pkg` has no backend here.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_release.installer import Installer

from hostkeeper_install.installer import StageOrder, backend_of, registered


# Proves the registry holds apt's backend and nothing else: an installer has a backend
# exactly when it is registered, and the backend names the installer it is looked up by.
# Catches an installer registered with another's backend, and one that is registered with
# no backend or has a backend without being registered.
def test_the_registry_holds_apt_alone() raises:
    var listed = registered()
    assert_equal(len(listed), 1)
    assert_true(listed[0] == Installer.APT)
    for installer in Installer.all():
        var backend = backend_of(installer)
        var is_registered = False
        for r in listed:
            if r == installer:
                is_registered = True
        assert_equal(Bool(backend), is_registered, installer.as_str())
        if backend:
            assert_true(backend.value().installer() == installer)


# New in the Mojo port. Proves `macos-pkg` has no backend in the registry (its steps are the
# daemon's own, over its own ports), and apt has one. Catches a registry that lists the Mac's
# installer, whose steps are not a repository backend's.
def test_macos_pkg_has_no_backend_here() raises:
    assert_false(Bool(backend_of(Installer.MACOS_PKG)))
    assert_true(Bool(backend_of(Installer.APT)))


# New in the Mojo port. Proves the order a native installer's `stage` is given carries the
# service, the version and the package digest it was built with, and no entry by default.
# Catches an order whose fields are mixed up.
def test_a_stage_order_carries_its_service_version_and_digest() raises:
    var service = ServiceName.parse("tierstore")
    var version = Version.parse("1.5.0")
    var digest = Sha256Hex.parse("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef").value().copy()
    var order = StageOrder(service.copy(), version.copy(), digest.copy())
    assert_equal(order.service.as_str(), "tierstore")
    assert_equal(order.version.as_str(), "1.5.0")
    assert_equal(order.package_digest.as_str(), digest.as_str())
    assert_false(Bool(order.entry))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
