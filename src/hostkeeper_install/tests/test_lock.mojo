# =============================================================================
# test_lock.mojo -- the host-wide installer lock.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/lock_tests.rs (all four tests, under the same
# names). `Held` is a value that unlocks the file when it is dropped (`_ = held^` drops it
# here, as `drop(held)` does in Rust); `hold` waits for the lock and `try_hold` answers
# nothing when someone holds it. The Rust test reaches the held file with `held._file`; the
# Mojo `Held` answers a second descriptor of it through `duplicate()`.
#
# New in the Mojo port: the lock is advisory on the file, so a holder that has the file
# open through another InstallerLock of the same path is told apart from a free one, and a
# lock whose path is a directory cannot be opened.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_false, assert_true

from hostkeeper_steps._sys import IoError, join, lstat
from hostkeeper_steps.fakes import scratch

from hostkeeper_install.lock import InstallerLock


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "lock_" + name)


# Proves a second lock on the same file cannot be taken while the first is held, and can
# once the first is dropped. Catches a second holder let in while the first still holds
# the lock.
def test_a_second_lock_on_the_same_file_cannot_be_taken_while_held() raises:
    var file = join(_dir("second"), "installer.lock")
    var first = InstallerLock(file)
    var second = InstallerLock(file)
    var held = first.hold()
    assert_false(Bool(second.try_hold()))
    _ = held^
    assert_true(Bool(second.try_hold()))


# Proves an unheld lock is taken by `try_hold` and its file is created. Catches a lock
# that is never taken, or a file that is not made.
def test_an_unheld_lock_is_taken_and_the_file_is_created() raises:
    var file = join(_dir("create"), "installer.lock")
    assert_false(Bool(lstat(file)))
    var lock = InstallerLock(file)
    var held = lock.try_hold()
    assert_true(Bool(held))
    var made = lstat(file)
    assert_true(Bool(made))


# Proves a lock whose file cannot be opened (its directory is not there) is an error from
# `hold` and from `try_hold`, not a lock held or an answer of nothing. Catches an open
# failure that is read as "someone holds it".
def test_a_lock_whose_file_cannot_be_opened_is_an_error() raises:
    var lock = InstallerLock(join(join(_dir("missing"), "missing"), "installer.lock"))
    var held_failed = False
    try:
        _ = lock.hold()
    except e:
        held_failed = e.kind == IoError.NOT_FOUND
    assert_true(held_failed)
    var try_failed = False
    try:
        _ = lock.try_hold()
    except e:
        try_failed = e.kind == IoError.NOT_FOUND
    assert_true(try_failed)


# Proves a dropped `Held` lets the next holder in while another descriptor of its open file
# still lives, as a child process spawned meanwhile holds a copy of every descriptor until
# its exec. Catches a lock released only by closing its descriptor, which a concurrent spawn
# keeps held for the moment the child takes to exec, so the next `try_hold` finds it held
# with no holder.
def test_a_dropped_lock_is_free_while_a_copy_of_its_descriptor_lives() raises:
    var lock = InstallerLock(join(_dir("copy"), "installer.lock"))
    var held = lock.hold()
    var copy = held.duplicate()
    _ = held^
    assert_true(Bool(lock.try_hold()), "the dropped lock is free")
    _ = copy^


# New in the Mojo port. Proves the lock can be taken again by the same process after it
# was released, any number of times, and that a lock path that is a directory is an error.
# Catches a lock that is left held by a release, and a directory taken for a lock file.
def test_a_lock_is_taken_again_after_each_release_and_a_directory_is_no_lock() raises:
    var file = join(_dir("again"), "installer.lock")
    var lock = InstallerLock(file)
    for _ in range(3):
        var held = lock.hold()
        assert_false(Bool(lock.try_hold()))
        _ = held^
    var dir_lock = InstallerLock(_dir("asdir"))
    var failed = False
    try:
        _ = dir_lock.try_hold()
    except e:
        failed = e.kind == IoError.IS_A_DIRECTORY
    assert_true(failed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
