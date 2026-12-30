# =============================================================================
# test_repository_adopt_refusals.mojo -- what the adoption of an installed package does when the order cannot be checked or the
# installer lock cannot be taken: the first is no adoption and touches nothing, the second is a failure of the host's files.
# =============================================================================
#
# The port of `installed_unrecorded` and `adoptable` of crates/hostkeeper-daemon/src/repository/adopt.rs. The Rust tests of the
# adoption (ported in test_apt_adopt.mojo) run whole orders; the two arms here have no Rust test of their own: an entry whose own
# checks fail is `Ok(None)`, and a lock that cannot be opened is `Failure(IoError)` with the error's text.
#
# The repository installer is the one of a daemon on a rig (`RepoHost`).
# Not ported: none.
# =============================================================================

from hostkeeper_config.names import Version
from hostkeeper_install.repository_lock import InstallerLock
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_steps._sys import join, lstat, mkdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.repository_adopt import installed_unrecorded
from hostkeeper_daemon.repository_verdict import backend_of_entry
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_repository_unit import RepoHost, entry, order


# Proves an entry whose own checks fail is no adoption: `adoptable` answers none for an entry with no digest (the checks of the
# order refuse it), and neither takes the installer lock nor asks the package manager, so nothing is on the host's disk for it.
# Catches an adoption that looks for an installed package for an order the stage is to refuse, and so reports the refusal as an
# adoption's.
def test_an_entry_that_fails_its_own_checks_is_no_adoption_and_touches_nothing() raises:
    var host = RepoHost[NoHook]("adopt-checks", NoHook())
    var backend = backend_of_entry(entry("apt"))
    assert_true(Bool(backend), "a backend")
    var staged = order(host.root(), "web", "2.0.0").staged.copy()
    var found = host.repository.adoptable(
        backend.value(), name("web"), Version.parse("2.0.0"), entry("apt"), staged
    )
    assert_false(Bool(found))
    assert_false(Bool(lstat(join(host.root(), "installer.lock"))), "the installer lock was taken")


# Proves a lock that cannot be opened (a directory where its file belongs) is a failure of the host's files that says why: the
# look for an installed package fails `io_error` with the text of the error of opening the lock, and nothing is looked for. Catches
# a look that goes on without the lock, or one that hides why it could not take it.
def test_an_installer_lock_that_cannot_be_opened_fails_the_look_with_its_error() raises:
    var host = RepoHost[NoHook]("adopt-lock", NoHook())
    var lock = join(host.root(), "installer.lock")
    mkdir(lock)
    var expected = String()
    try:
        _ = InstallerLock(lock).hold()
    except e:
        expected = String(e)
    assert_true(expected.byte_length() > 0, "the lock opens")

    var failure = Optional[Failure]()
    try:
        _ = installed_unrecorded(host.repository.parts, name("web"), "web-pkg")
    except e:
        failure = Optional[Failure](e.copy())
    assert_true(Bool(failure), "the look went on without the lock")
    assert_true(failure.value().reason() == Reason.IO_ERROR)
    assert_equal(failure.value().detail(), expected)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
