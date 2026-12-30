# =============================================================================
# dispatch.mojo -- the production dispatcher of the maintenance look.
# =============================================================================
#
# The production `Dispatch` of the maintenance look: `ThreadDispatch` runs each job on a detached thread of komira's `NamedThread`
# named `hk-maint-look` (13 bytes; a thread name is at most 15). Port of `ThreadDispatch` of crates/hostkeeper-link (which spawns
# `std::thread::Builder`, named, detached); step H18 ports that crate and may unify.
#
# Deviations from the Rust:
#   * Rust drops a job it cannot start (its `Drop` ends the look); here `start` keeps a copy of the job (a `LookJob` is a handle,
#     `Copyable`) and calls `abandon()` on it when the thread cannot start, because `NamedThread` moves the body into the thread
#     before it starts it and the body is gone when the start fails.
#   * `named(name)` builds a dispatcher with another thread name, so that a test can make the start fail (a name over 15 bytes).
# =============================================================================

from async_rt.runtime.named_thread import NamedThread

from hostkeeper_daemon_maintenance.look_ports import Dispatch, LookJob


comptime LOOK_THREAD: String = "hk-maint-look"
"""The thread name of every look."""


struct ThreadDispatch(Dispatch, Copyable, Movable):
    """Runs each look on a detached thread named `name`."""

    var name: String

    def __init__(out self):
        self.name = String(LOOK_THREAD)

    @staticmethod
    def named(name: String) -> Self:
        """A dispatcher whose threads are named `name`; a name over 15 bytes cannot start, and the job is abandoned."""
        var out = Self()
        out.name = name.copy()
        return out^

    def start[J: LookJob](self, var job: J):
        """Runs `job.run()` once on a detached thread; when the thread cannot start, `job.abandon()` on the kept copy."""
        var spare = job.copy()
        try:
            var thread = NamedThread[J](self.name, job^)
            _ = thread^
        except:
            spare.abandon()
