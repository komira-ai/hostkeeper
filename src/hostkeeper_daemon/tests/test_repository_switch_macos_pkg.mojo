# =============================================================================
# test_repository_switch_macos_pkg.mojo -- the switch steps of the repository installer answer for an entry of the `macos-pkg`
# installer on a host that has none of its ports (every host but a Mac with the installer, its tools and a signers file): each is
# the `io_error` whose text is `NO_MACOS_PKG`, and nothing on the host changes.
# =============================================================================
#
# The port of the `macos-pkg` arms of `activate_installed`, `remove` and `drift` of crates/hostkeeper-daemon/src/repository.rs. In
# the Rust they call the Mac's installer, and on a host without its ports (`RepositoryPorts.macos_pkg` none) they refuse in the one
# way; the three steps with the ports are `test_repository_pkg_steps`. The Rust tests of the Mac's installer run on a Mac (the `macos-test` job of release.yml) and are not ported.
#
# Not ported: none whole.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import Version
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_proto.release import Target

from hostkeeper_daemon.macos_pkg import NO_MACOS_PKG
from hostkeeper_daemon.repository import Repository
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_repository_unit import RepoHost, drift_error, entry, remove_error


def _activate_error[
    P: DaemonPorts
](repository: Repository[P], service: String, dir: String, wanted: Target) raises -> Failure:
    """The failure of `activate_installed` of version 1.0.0; one that succeeds is an error of the test."""
    var version = Version.parse("1.0.0")
    try:
        repository.activate_installed(name(service), version, dir, wanted)
    except e:
        return e.copy()
    raise Error("a failure from activate_installed, got Ok")


# Proves the installer's `activate` of an entry staged for `macos-pkg` is refused as an `io_error` with the text of `NO_MACOS_PKG`,
# before the archive's paths are taken away or any tool is run: the service manager and the placed filesystem see no call. Catches a
# `macos-pkg` version run through the apt steps, or one that changes the host before it is refused.
def test_an_activate_of_a_macos_pkg_entry_is_an_io_error_that_changes_nothing() raises:
    var host = RepoHost[NoHook]("repo-switch-pkg-activate", NoHook())
    var failure = _activate_error(host.repository, "web", host.root(), entry("macos-pkg"))
    assert_true(failure.reason() == Reason.IO_ERROR, String(failure))
    assert_equal(failure.detail(), String(NO_MACOS_PKG))
    assert_equal(len(host.log.events()), 0)


# Proves the installer's `remove` of a service installed from a `macos-pkg` entry is the same `io_error`, whether or not the entry
# says anything of a purge. Catches a `macos-pkg` service purged by the package manager's steps.
def test_a_remove_of_a_macos_pkg_entry_is_an_io_error() raises:
    var host = RepoHost[NoHook]("repo-switch-pkg-remove", NoHook())
    var failure = remove_error(host.repository, name("web"), entry("macos-pkg"))
    assert_true(failure.reason() == Reason.IO_ERROR, String(failure))
    assert_equal(failure.detail(), String(NO_MACOS_PKG))
    assert_equal(len(host.log.events()), 0)


# Proves the heartbeat's drift read of a `macos-pkg` entry is the same `io_error`, not a read of the package manager. Catches a
# `macos-pkg` entry read as if it were an apt package.
def test_a_drift_read_of_a_macos_pkg_entry_is_an_io_error() raises:
    var host = RepoHost[NoHook]("repo-switch-pkg-drift", NoHook())
    var failure = drift_error(host.repository, name("web"), entry("macos-pkg"))
    assert_true(failure.reason() == Reason.IO_ERROR, String(failure))
    assert_equal(failure.detail(), String(NO_MACOS_PKG))
    assert_equal(len(host.log.events()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
