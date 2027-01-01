# =============================================================================
# graceful.mojo -- the count of open connections, and the stop the listeners and their connections share.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/graceful.rs. A `Graceful` is a handle (its copies share one state) of two things: how many connections are
# open, and whether the coordinator is stopping. A listener counts a connection with `open` the moment it accepts it, so a stop that ends the accept loop
# leaves no accepted connection uncounted; the guard it returns gives the count back when it ends. `stop` says the coordinator stops (it never goes back),
# and `is_closed` tells whether the last open connection has ended.
#
# Differences from the Rust, stated:
#   * The Rust awaits `stopped()` and `closed()`; here the serve loop polls `is_stopped()` before each round and the stop's wait polls `is_closed()`.
#   * `accept_until_stopped` takes a future of accepting and drops it at the stop; a Mojo accept loop is `while not graceful.is_stopped()` on its lane.
#   * The line `closed` logs when it resolves is `log_closed`, which the caller that polls `is_closed` writes once.
# =============================================================================

from std.memory import ArcPointer

from atomic_alias import AtomicI64
from log import ArgU64, Field, info


struct _GracefulCell(Movable):
    """What the copies of a `Graceful` share: the open count and the stop flag, one atomic word each."""

    var open: AtomicI64
    var stopping: AtomicI64

    def __init__(out self):
        self.open = AtomicI64(Int64(0))
        self.stopping = AtomicI64(Int64(0))


struct Open(Movable):
    """One connection counted open: ending it (or letting it go out of use) counts it out. Moving it keeps it one connection."""

    var _cell: ArcPointer[_GracefulCell]

    def __init__(out self, var cell: ArcPointer[_GracefulCell]):
        self._cell = cell^

    def __del__(deinit self):
        _ = self._cell[].open.fetch_add(Int64(-1))


struct Graceful(Copyable, Movable):
    """The open connections and the stop of a coordinator. A copy is another handle to the same."""

    var _cell: ArcPointer[_GracefulCell]

    def __init__(out self):
        """No connection open, not stopping."""
        self._cell = ArcPointer[_GracefulCell](_GracefulCell())

    def open(self) -> Open:
        """Counts one more connection open now, and returns the guard that counts it out when it ends."""
        _ = self._cell[].open.fetch_add(Int64(1))
        return Open(self._cell.copy())

    def count(self) -> Int:
        """How many connections are open."""
        return Int(self._cell[].open.load())

    def stop(self):
        """Says the coordinator stops: the listeners accept no more connections and the open ones finish. It only moves from not stopping to stopping."""
        if self._cell[].stopping.load() == Int64(0):
            _ = self._cell[].stopping.fetch_add(Int64(1))
        info["stopping: the listeners accept no more connections, and the open ones finish", "hostkeeper_coordinator_api.graceful"](
            Field("open", ArgU64(UInt64(self.count())))
        )

    def is_stopped(self) -> Bool:
        """Whether `stop` has run on any handle."""
        return self._cell[].stopping.load() != Int64(0)

    def is_closed(self) -> Bool:
        """Whether no connection is open."""
        return self._cell[].open.load() == Int64(0)

    def log_closed(self):
        """Writes the line that says every connection has ended; the caller that polled `is_closed` writes it once."""
        info["stopped: every connection has ended", "hostkeeper_coordinator_api.graceful"]()
