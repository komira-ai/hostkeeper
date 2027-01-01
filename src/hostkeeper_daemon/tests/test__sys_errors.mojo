# =============================================================================
# test__sys_errors.mojo -- how the daemon's own libc layer turns a failed call into an `IoError`: the errno read out of komira's
# error text, the descriptor calls on a descriptor that is not open, the lock and the pid text, and the process id.
# =============================================================================
#
# New in the Mojo port, with no Rust test: crates/hostkeeper-daemon calls `std::fs` and `libc` directly, where this package calls
# komira and turns its text into the `io::Error` Rust gives. Every test asserts what the code does: the error (its errno, kind and
# text), or the file's bytes.
# Deviations from the Rust: the descriptor that is not open is `OwnedFd(-1)`, which komira never closes; the text of komira's own
# write error (the one that does not end in an errno) is compared by its first words, since the rest names a byte count.
# Not ported: none.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError, join, mkdir_p, read_text, symlink, write_private

from hostkeeper_daemon._sys import (
    _from_text,
    getpid,
    open_state_lock,
    pid_named_by,
    stat_fd,
    stat_follow,
    sync_fd,
    try_lock_exclusive,
    unlock,
    write_all_fd,
    write_pid,
)
from hostkeeper_daemon_health.testing_scratch import Scratch


# Proves komira's error text ending `(errno <n>)` is the operating-system error of `n`, whatever its number of digits and what
# comes before it, and that any other text is the package's own error with the text unchanged. Catches a parse that takes a
# text that merely ends in a bracket, or digits with another marker, or an empty number, for an errno.
def test_a_text_ending_in_an_errno_is_that_os_error_and_any_other_is_the_packages_own() raises:
    assert_equal(_from_text("flock_try(fd 3, exclusive): EBADF (errno 9)"), IoError.os(9))
    assert_equal(_from_text("(errno 7)"), IoError.os(7))
    assert_equal(_from_text("openat: ENOTSUP (errno 95)"), IoError.os(95))
    assert_equal(_from_text("write(fd 3): EBADF (errno 110)"), IoError.os(110))
    var own = List[String]()
    own.append("no errno here")
    own.append("an empty number (errno )")
    own.append("a bracket only (12)")
    own.append("another marker 12)")
    own.append("(errno 12")
    own.append("")
    for i in range(len(own)):
        assert_equal(_from_text(own[i]), IoError.other(own[i]), own[i])
    assert_equal(_from_text("x (errno 13)").kind, IoError.PERMISSION_DENIED)


# Proves the lock, the sync, the write and the stat on a descriptor that is not open fail with the operating-system error `EBADF` (9) for the
# first two and with the package's own error naming `write` for the third. Catches a failure dropped as success, which would let the
# daemon believe it holds the state lock.
def test_the_descriptor_calls_on_a_descriptor_that_is_not_open_fail() raises:
    var closed = OwnedFd(Int32(-1))
    var locked = IoError.other("not failed")
    try:
        _ = try_lock_exclusive(closed)
    except e:
        locked = e.copy()
    assert_equal(locked, IoError.os(9))

    var synced = IoError.other("not failed")
    try:
        sync_fd(closed)
    except e:
        synced = e.copy()
    assert_equal(synced, IoError.os(9))

    var written = IoError.other("not failed")
    try:
        write_all_fd(closed, String("x").as_bytes())
    except e:
        written = e.copy()
    assert_equal(written.kind, IoError.OTHER)
    assert_equal(written.errno, 0)
    assert_true(written.message.startswith("write: write(2) returned"), written.message)
    var statted = IoError.other("not failed")
    try:
        _ = stat_fd(closed)
    except e:
        statted = e.copy()
    assert_equal(statted, IoError.os(9))


# Proves the exclusive lock is taken once per open file: a second open of the same file is told it is held, and it is taken after
# the first lets go. Catches a lock that two daemons can hold at once.
def test_the_exclusive_lock_is_held_by_one_open_file_at_a_time() raises:
    var scratch = Scratch.new("sys-lock")
    var path = scratch.join("lock")
    var first = open_state_lock(path)
    var second = open_state_lock(path)
    assert_true(try_lock_exclusive(first))
    assert_false(try_lock_exclusive(second))
    unlock(first)
    assert_true(try_lock_exclusive(second))
    _ = first^
    _ = second^
    _ = scratch^


# Proves the pid is written as ten digits and a line end at offset 0, and that a shorter pid written after a longer one leaves no
# digit of the longer. Catches a pid text that is not fixed in width, which would leave "7" followed by what the earlier pid had.
def test_the_pid_text_is_fixed_in_width_and_covers_an_earlier_one() raises:
    var scratch = Scratch.new("sys-pid")
    var path = scratch.join("pid")
    var fd = open_state_lock(path)
    write_pid(fd, 123456789)
    assert_equal(read_text(path), "0123456789\n")
    var again = open_state_lock(path)
    write_pid(again, 7)
    assert_equal(read_text(path), "0000000007\n")
    _ = fd^
    _ = again^
    _ = scratch^


# Proves the process id is the number the link names: a link to a number is that number, a link that is not there or that leads to
# text is 0, and the process's own is the one `/proc/self` names and is not 0. Catches an id of 0 for a link that works, or a
# number made out of text.
def test_the_pid_is_the_number_the_link_names_and_0_when_it_names_none() raises:
    var scratch = Scratch.new("sys-getpid")
    var number = scratch.join("number")
    var text = scratch.join("text")
    symlink("4242", number)
    symlink("not-a-number", text)
    assert_equal(pid_named_by(number), 4242)
    assert_equal(pid_named_by(text), 0)
    assert_equal(pid_named_by(scratch.join("missing")), 0)
    assert_true(getpid() > 0)
    # `/proc/self` is Linux's: a Mac has no such link (it names no number), and its pid is the package's.
    comptime if CompilationTarget.is_macos():
        assert_equal(pid_named_by("/proc/self"), 0)
    else:
        assert_equal(getpid(), pid_named_by("/proc/self"))
    _ = scratch^


# Proves the facts of what a path leads to: a link is followed to what it names, a missing path is `None`, and a path below a
# file is an error of the operating system (`ENOTDIR`, 20). Catches a stat that describes the link, or an error dropped as absent.
def test_stat_follow_follows_a_link_and_reports_a_missing_path_and_a_bad_one() raises:
    var scratch = Scratch.new("sys-stat-follow")
    var dir = scratch.join("dir")
    mkdir_p(dir)
    var link = scratch.join("link")
    symlink(dir, link)
    var followed = stat_follow(link)
    assert_true(Bool(followed))
    assert_true(followed.value().kind == FileKind.DIRECTORY)
    assert_false(Bool(stat_follow(scratch.join("missing"))))
    var file = scratch.join("file")
    write_private(file, String("x").as_bytes())
    var below = IoError.other("not failed")
    try:
        _ = stat_follow(join(file, "below"))
    except e:
        below = e.copy()
    assert_equal(below, IoError.os(20))
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
