# =============================================================================
# lock.mojo -- the host-wide installer lock (packages design section 5.2).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/lock.rs. `activate` and `remove` of a native installer hold it for their tool
# runs, so two services never run `installer` at once. It is an advisory lock on one file of the daemon's state directory,
# waited for; the deadline of the step that holds it bounds the wait.
#
# Deviations from the Rust: `Held` unlocks the file when it is destroyed (`_ = held^` ends it, as `drop(held)` does), and
# answers a second descriptor of its file through `duplicate()`, where the Rust test reaches the file as `held._file`.
# =============================================================================

from libc.at_calls import OpenFlags
from libc.owned_fd import OwnedFd

from hostkeeper_steps._sys import IoError

from hostkeeper_install._sys import dup, lock_try, lock_wait, open_path, unlock


struct Held(Movable):
    """The lock while it is held; destroying it lets the next holder in."""

    var _file: OwnedFd

    def __init__(out self, var file: OwnedFd):
        self._file = file^

    def duplicate(self) raises IoError -> OwnedFd:
        """A second descriptor of the locked file, as a child process spawned while the lock is held has until it execs."""
        return dup(self._file)

    def __deinit__(deinit self):
        """Unlocks the file before it is closed: a child process spawned while the lock was held holds a copy of its
        descriptor until it execs, and that copy would keep the lock held after this one is closed."""
        unlock(self._file)


struct InstallerLock(Copyable, Movable):
    """The lock's file, which the daemon creates when it first takes it."""

    var _path: String

    def __init__(out self, path: String):
        self._path = path.copy()

    def _open(self) raises IoError -> OwnedFd:
        return open_path(self._path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE)

    def hold(self) raises IoError -> Held:
        """Waits for the lock, and holds it until the value returned is destroyed."""
        var file = self._open()
        lock_wait(file)
        return Held(file^)

    def try_hold(self) raises IoError -> Optional[Held]:
        """Takes the lock if no one holds it; `None` when someone does."""
        var file = self._open()
        if lock_try(file):
            return Optional[Held](Held(file^))
        return None
