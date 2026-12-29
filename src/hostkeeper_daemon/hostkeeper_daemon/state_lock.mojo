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
# =============================================================================

from libc.owned_fd import OwnedFd

from hostkeeper_steps._sys import IoError, join

from hostkeeper_daemon._sys import getpid, open_state_lock, try_lock_exclusive, unlock, write_pid
from hostkeeper_daemon.files import make_private
from hostkeeper_daemon.settings import LOCK_FILE
from hostkeeper_daemon.start_error import StartError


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
        taken = try_lock_exclusive(fd)
    except e:
        raise StartError.locked(path, e)
    if not taken:
        raise StartError.locked(path, IoError.own(IoError.OTHER, "operation would block"))
    try:
        write_pid(fd, getpid())
    except e:
        raise StartError.io(path, e)
    return StateLock(fd^)


def try_hold(state_dir: String) raises IoError -> Optional[StateLock]:
    """Takes the lock without writing a pid: the file is opened (made, mode 0600) and `None` is answered when another open file holds the lock."""
    var fd = open_state_lock(join(state_dir, LOCK_FILE))
    if try_lock_exclusive(fd):
        return Optional[StateLock](StateLock(fd^))
    return None
