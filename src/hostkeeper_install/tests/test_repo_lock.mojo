# =============================================================================
# test_repo_lock.mojo -- the repository installer's host-wide lock: `try_hold` takes it when
# it is free and never waits when it is not.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/repository_lock.rs (both tests, under the same
# names) and of crates/hostkeeper-install/src/repository/lock_tests.rs (its one test, under its
# name). It is `hostkeeper_install.repository_lock`, the lock of the repository installer that
# is a module of its own (the Rust `repository::lock`), beside `hostkeeper_install.lock`, the
# installer lock of the `macos-pkg` installer. `Held` unlocks the file when it is dropped
# (`_ = held^`), and answers a second descriptor of its open file through `duplicate()`, which
# the Rust test reaches with `held._file.try_clone()`.
#
# New in the Mojo port: a lock whose path is a directory is an error from `hold` and from
# `try_hold`, and the lock is taken again after each release.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_false, assert_true

from hostkeeper_steps._sys import IoError, join
from hostkeeper_steps.fakes import scratch

from hostkeeper_install.repository_lock import InstallerLock


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "repolock_" + name)


# Proves `try_hold` answers nothing while another holder has the lock, at once, and takes it
# once the holder lets go. Catches a `try_hold` that waits for the holder, or one that is
# never free again.
def test_try_hold_never_waits_for_a_held_lock() raises:
    var file = join(_dir("never_waits"), "installer.lock")
    var first = InstallerLock(file)
    var second = InstallerLock(file)
    var held = first.hold()
    assert_false(Bool(second.try_hold()))
    _ = held^
    assert_true(Bool(second.try_hold()))


# Proves a lock file that cannot be opened is an error, not an answer of nothing.
# Catches an open failure that is read as "someone holds it".
def test_try_hold_on_a_file_that_cannot_be_opened_is_an_error() raises:
    var lock = InstallerLock(join(join(_dir("open"), "missing"), "installer.lock"))
    var failed = False
    try:
        _ = lock.try_hold()
    except e:
        failed = e.kind == IoError.NOT_FOUND
    assert_true(failed)


# Proves a dropped `Held` lets the next holder in while another descriptor of its open file
# still lives, as a child process spawned meanwhile holds a copy of every descriptor until its
# exec. Catches a lock released only by closing its descriptor, which a concurrent spawn keeps
# held for the moment the child takes to exec, so the next `try_hold` finds it held with no
# holder.
def test_a_dropped_lock_is_free_while_a_copy_of_its_descriptor_lives() raises:
    var lock = InstallerLock(join(_dir("copy"), "installer.lock"))
    var held = lock.hold()
    var copy = held.duplicate()
    _ = held^
    assert_true(Bool(lock.try_hold()), "the dropped lock is free")
    _ = copy^


# New in the Mojo port. Proves `hold` of a missing directory's file is an error too, the lock
# is taken again after each release, and a lock whose path is a directory is an error.
# Catches a lock that stays held after a release, and a directory taken for a lock file.
def test_a_lock_is_taken_again_after_each_release_and_a_directory_is_no_lock() raises:
    var file = join(_dir("again"), "installer.lock")
    var lock = InstallerLock(file)
    for _ in range(3):
        var held = lock.hold()
        assert_false(Bool(lock.try_hold()))
        _ = held^
    var missing = join(join(_dir("again_missing"), "x"), "l")
    var held_failed = False
    try:
        _ = InstallerLock(missing).hold()
    except e:
        held_failed = e.kind == IoError.NOT_FOUND
    assert_true(held_failed)
    var directory = _dir("again_dir")
    var dir_failed = False
    try:
        _ = InstallerLock(directory).try_hold()
    except e:
        dir_failed = e.kind == IoError.IS_A_DIRECTORY
    assert_true(dir_failed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
