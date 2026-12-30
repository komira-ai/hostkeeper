# =============================================================================
# lock.mojo -- the lock of `placed.json`, held until it is dropped.
# =============================================================================
#
# The port of `PlacedLock` of crates/hostkeeper-placed/src/placer.rs. `Store.save()` asks for one. It is an exclusive `flock`
# on `<state dir>/placed.lock`, opened without following a link; `Placer.lock` takes it. Mojo destroys a value at the end of
# its last use, so dropping it is `_ = lock^` (or the end of the function that holds it).
# =============================================================================

from libc.owned_fd import OwnedFd

from hostkeeper_placed._sys import IoError, dup_fd, unlock


struct PlacedLock(Movable):
    """The lock of `placed.json`, held until it is dropped."""

    var _fd: OwnedFd
    var _path: String

    def __init__(out self, var fd: OwnedFd, host_path: String):
        self._fd = fd^
        self._path = host_path.copy()

    def path(self) -> String:
        """The lock file on disk this lock holds, which says whose record the lock is for."""
        return self._path.copy()

    def try_clone_fd(self) raises IoError -> OwnedFd:
        """A second descriptor of the lock's open file, as a child process spawned while the lock is held holds one until it
        execs: the seam of the test of a dropped lock."""
        return dup_fd(self._fd)

    def __deinit__(deinit self):
        """Unlocks the file before it is closed: a child process spawned while the lock was held holds a copy of its descriptor
        until it execs, and that copy would keep the lock held after this one is closed."""
        unlock(self._fd)
