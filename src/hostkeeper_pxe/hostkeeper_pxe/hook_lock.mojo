# =============================================================================
# hook_lock.mojo -- the lock a step holds on the boot directory: an exclusive, non-blocking `flock` on the open directory,
# released when the step ends (the descriptor is closed, also when the step dies). The port of
# crates/hostkeeper-pxe/src/hook/lock.rs.
# =============================================================================
#
# Mojo destroys a value after its last use, not at the end of its scope, so a step holds its lock to the end by a last
# call of `hold` (the Rust `_lock` binding lives to the end of its function).
# =============================================================================

from libc.at_calls import OpenFlags
from libc.fd_calls import FlockAnswer, FlockMode, flock_try
from libc.owned_fd import OwnedFd

from hostkeeper_steps._sys import IoError, _open

from hostkeeper_pxe.hook_boot import make_dirs
from hostkeeper_pxe.hook_host import Failure

comptime _WOULD_BLOCK: Int = 11
"""`EWOULDBLOCK` on Linux: what `flock` answers for a lock another open file holds."""


struct Lock(Movable):
    """The held lock."""

    var _directory: OwnedFd

    def __init__(out self, var directory: OwnedFd):
        self._directory = directory^

    @staticmethod
    def create(dir: String) raises Failure -> Lock:
        """Makes `dir` (mode 0755, its parents too) if it is not there, and locks it."""
        try:
            make_dirs(dir)
        except e:
            raise Failure.io(dir, e)
        return Lock.open(dir)

    @staticmethod
    def open(dir: String) raises Failure -> Lock:
        """Locks the existing directory `dir`; a lock held by another step is the reason `locked`."""
        var directory: OwnedFd
        try:
            directory = _open(dir, OpenFlags.READ_ONLY)
        except e:
            raise Failure.io(dir, e)
        var why = String()
        try:
            if flock_try(directory.raw(), FlockMode.EXCLUSIVE) == FlockAnswer.HELD:
                why = String(IoError.os(_WOULD_BLOCK))
        except e:
            why = String(e)
        if why.byte_length() > 0:
            raise Failure.release("locked", dir + " is locked by another step: " + why)
        return Lock(directory^)

    def hold(self):
        """Keeps the lock to this call: a step ends with it."""
        pass
