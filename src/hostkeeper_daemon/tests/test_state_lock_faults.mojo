# =============================================================================
# test_state_lock_faults.mojo -- why the daemon cannot take the lock of its state directory: the directory is not one, the kernel
# refuses the lock, the pid cannot be written.
# =============================================================================
#
# The port of the failures of `lock_state_dir` of crates/hostkeeper-daemon/src/start.rs (line 243). The Rust tests of the daemon
# (tests/start.rs, tests/activate_lock.rs) take the lock and see it held; none makes the `flock` or the write of the pid fail.
#
# Changes from the Rust: the two calls a host cannot be made to fail (the `flock` and the write of the pid) are the static methods
# of `LockCalls`, and the doubles here (`RefusesLock`, `RefusesPid`) fail them with a text of their own; the directory that is not a
# directory is real (a regular file in its place).
#
# Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.owned_fd import OwnedFd

from hostkeeper_steps._sys import IoError, join, read_text

from hostkeeper_daemon._sys import try_lock_exclusive
from hostkeeper_daemon.settings import EXIT_FAILED, EXIT_LOCKED, LOCK_FILE
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.state_lock import LockCalls, SystemLock, lock_state_dir, lock_state_dir_over, try_hold
from hostkeeper_daemon_health.testing_scratch import Scratch


struct RefusesLock(LockCalls):
    """The host whose `flock` fails with an error that is not a lock held."""

    @staticmethod
    def try_lock(fd: OwnedFd) raises IoError -> Bool:
        raise IoError.other("the lock call was refused")

    @staticmethod
    def write_pid(fd: OwnedFd, pid: Int) raises IoError:
        raise IoError.other("no pid should be written")


struct RefusesPid(LockCalls):
    """The host whose `flock` works and whose write of the pid fails."""

    @staticmethod
    def try_lock(fd: OwnedFd) raises IoError -> Bool:
        return try_lock_exclusive(fd)

    @staticmethod
    def write_pid(fd: OwnedFd, pid: Int) raises IoError:
        raise IoError.other("the pid was refused")


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


def _refused[C: LockCalls](state_dir: String) -> Optional[StartError]:
    """The error `lock_state_dir_over[C](state_dir)` raises, none when the lock is taken (and then ended)."""
    try:
        var held = lock_state_dir_over[C](state_dir)
        held^.release()
    except e:
        return Optional[StartError](e.copy())
    return None


# Proves a state directory that is a regular file is refused with the `Io` kind naming the directory and what it is, exit status
# 1, and no lock file is made. Catches a lock taken beside a file in the directory's place, or an error that names another path.
def test_a_state_directory_that_is_a_file_is_an_io_error() raises:
    var scratch = Scratch.new("state_lock_file")
    var state = scratch.join("state")
    _put(state, "not a directory")
    var error = _refused[SystemLock](state)
    assert_true(Bool(error), "refused")
    assert_equal(error.value().kind, StartError.IO)
    assert_equal(error.value().path, state)
    assert_equal(String(error.value()), state + ": " + state + " is not a directory")
    assert_equal(error.value().exit_code(), EXIT_FAILED)
    assert_equal(read_text(state), "not a directory")
    _ = scratch^


# Proves a `flock` that fails for a reason other than a lock held is `Locked`, naming the lock file and the call's own text, with the
# lock's exit status, and that the state directory was made before. Catches a failed lock call taken for a lock held by nobody (the
# daemon would run unlocked) or reported as an `Io` error.
def test_a_lock_call_that_fails_is_a_locked_error() raises:
    var scratch = Scratch.new("state_lock_call")
    var state = scratch.join("state")
    var error = _refused[RefusesLock](state)
    assert_true(Bool(error), "refused")
    var path = join(state, LOCK_FILE)
    assert_equal(error.value().kind, StartError.LOCKED)
    assert_equal(error.value().path, path)
    assert_equal(
        String(error.value()), "another daemon holds " + path + ", or its lock cannot be taken: the lock call was refused"
    )
    assert_equal(error.value().exit_code(), EXIT_LOCKED)
    assert_equal(read_text(path), "")
    _ = scratch^


# Proves a pid that cannot be written is an `Io` error naming the lock file with the write's own text, and that the lock is not left
# held: the next taker of the lock gets it. Catches a daemon that serves with a lock file `activate` cannot name a pid from, or a
# failed start that keeps the state directory locked.
def test_a_pid_that_cannot_be_written_is_an_io_error_and_leaves_no_lock() raises:
    var scratch = Scratch.new("state_lock_pid")
    var state = scratch.join("state")
    var error = _refused[RefusesPid](state)
    assert_true(Bool(error), "refused")
    var path = join(state, LOCK_FILE)
    assert_equal(error.value().kind, StartError.IO)
    assert_equal(String(error.value()), path + ": the pid was refused")
    var free = try_hold(state)
    assert_true(Bool(free), "the lock is free again")
    _ = scratch^


# Proves the daemon's own calls take the lock and write the pid: while the lock is held a second taker is told another daemon holds
# it (`operation would block`) and `try_hold` finds it taken; the file holds 11 bytes (a pid of ten digits and a newline); once the
# lock is ended it is free. Catches a lock that is not exclusive, a held lock that is reported as another failure, or a pid text of
# another width.
def test_the_daemons_own_lock_is_exclusive_and_names_a_pid() raises:
    var scratch = Scratch.new("state_lock_own")
    var state = scratch.join("state")
    var first = lock_state_dir(state)
    var path = join(state, LOCK_FILE)
    var text = read_text(path)
    assert_equal(text.byte_length(), 11)
    assert_true(text.endswith("\n"), text)
    assert_false(Bool(try_hold(state)), "taken")
    var second = _refused[SystemLock](state)
    assert_true(Bool(second), "a second daemon is refused")
    assert_equal(second.value().kind, StartError.LOCKED)
    assert_equal(
        String(second.value()), "another daemon holds " + path + ", or its lock cannot be taken: operation would block"
    )
    first^.release()
    assert_true(Bool(try_hold(state)), "free")
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
