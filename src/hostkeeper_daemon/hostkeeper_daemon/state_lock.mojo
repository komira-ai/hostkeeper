# =============================================================================
# state_lock.mojo -- the exclusive lock of the state directory.
# =============================================================================
#
# The port of `lock_state_dir` of crates/hostkeeper-daemon/src/start.rs (line 243): the daemon takes the exclusive lock of
# `<state_dir>/lock`, the state directory made mode 0700 when it is missing, and writes its pid in the file, which
# `hostkeeper activate` names when the lock is held (`local`). The lock is the kernel's: it goes with the process that held it.
# A leaf both `start` and `handover`, `seed` and `local` import.
#
# Linux only: the pid comes from `_sys.getpid`, which reads the link `/proc/self` (komira has no `getpid`, and this package
# makes no FFI). On macOS `handover`, `seed` and `local` fail until step H29 replaces `_sys.getpid`.
#
# Deviations from the Rust:
#   * The lock is a value that ends with `release()` (or when it is destroyed), where Rust holds a `File` until it is dropped.
#   * The pid is written as the fixed-width text `{pid:010}\n` at offset 0, with no `set_len(0)` (komira has no `ftruncate`,
#     SPEC S7 R29): a shorter or longer pid text an earlier daemon left is overwritten whole, and the reader's parse accepts
#     leading zeros.
#   * `try_hold` is the helper the Rust tests call `lock()`: it takes the lock without writing a pid.
#   * Rust's `file.try_lock()` error for a lock held is `ErrorKind::WouldBlock`, text `operation would block`.
#   * The two calls of the lock that a host cannot be made to fail (the `flock` and the write of the pid) are the static methods of
#     `LockCalls`, so a test can refuse them: `lock_state_dir` is `lock_state_dir_over[SystemLock]`.
# =============================================================================

from libc.owned_fd import OwnedFd

from hostkeeper_steps._sys import IoError, join

from hostkeeper_daemon._sys import getpid, open_state_lock, try_lock_exclusive, unlock, write_pid
from hostkeeper_daemon.files import make_private
from hostkeeper_daemon.settings import LOCK_FILE
from hostkeeper_daemon.start_error import StartError


trait LockCalls:
    """The two calls of taking the lock that are not about a path: the `flock` and the write of the pid."""

    @staticmethod
    def try_lock(fd: OwnedFd) raises IoError -> Bool:
        """Takes the exclusive lock of `fd` without waiting: `False` when another open file holds it."""
        ...

    @staticmethod
    def write_pid(fd: OwnedFd, pid: Int) raises IoError:
        """Writes `pid` in the file of `fd`."""
        ...


struct SystemLock(LockCalls):
    """The calls the daemon makes: the host's `flock(2)` and a write to the file."""

    @staticmethod
    def try_lock(fd: OwnedFd) raises IoError -> Bool:
        return try_lock_exclusive(fd)

    @staticmethod
    def write_pid(fd: OwnedFd, pid: Int) raises IoError:
        write_pid(fd, pid)


struct StateLock(Movable):
    """The open, locked file of the state directory's lock; the lock lasts as long as this value."""

    var _fd: OwnedFd

    def __init__(out self, var fd: OwnedFd):
        self._fd = fd^

    def release(deinit self):
        """Ends the lock: unlocks the file before it is closed."""
        unlock(self._fd)

    def __deinit__(deinit self):
        """Unlocks the file before it is closed: a child holding a copy of the descriptor would keep the lock otherwise."""
        unlock(self._fd)


def lock_state_dir(state_dir: String) raises StartError -> StateLock:
    """Takes the exclusive lock of the state directory, made private when it is missing, and writes this process's pid in its file."""
    return lock_state_dir_over[SystemLock](state_dir)


def lock_state_dir_over[C: LockCalls](state_dir: String) raises StartError -> StateLock:
    """`lock_state_dir` over the calls `C` makes for the `flock` and for the pid."""
    try:
        make_private(state_dir)
    except e:
        raise StartError.io(state_dir, e)
    var path = join(state_dir, LOCK_FILE)
    var fd: OwnedFd
    try:
        fd = open_state_lock(path)
    except e:
        raise StartError.io(path, e)
    var taken: Bool
    try:
        taken = C.try_lock(fd)
    except e:
        raise StartError.locked(path, e)
    if not taken:
        raise StartError.locked(path, IoError.own(IoError.OTHER, "operation would block"))
    try:
        C.write_pid(fd, getpid())
    except e:
        raise StartError.io(path, e)
    return StateLock(fd^)


def try_hold(state_dir: String) raises IoError -> Optional[StateLock]:
    """Takes the lock without writing a pid: the file is opened (made, mode 0600) and `None` is answered when another open file holds the lock."""
    var fd = open_state_lock(join(state_dir, LOCK_FILE))
    if try_lock_exclusive(fd):
        return Optional[StateLock](StateLock(fd^))
    return None
