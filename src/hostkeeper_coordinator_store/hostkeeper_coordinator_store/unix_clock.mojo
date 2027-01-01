# =============================================================================
# unix_clock.mojo -- the clock of the operations store: the unix second its audit lines are stamped at.
# =============================================================================
#
# The port of `UnixClock` of crates/hostkeeper-coordinator/src/ops.rs (an `Arc<dyn Fn() -> u64>`).
#
# Differences from the Rust code: Mojo keeps no closure in a struct, so a clock is either the system's wall clock or a
# fixed second that `set` moves; copies of a clock share the cell the second is in (the `Arc`). The system clock reads
# 0 before the epoch, as `SystemTime::duration_since(UNIX_EPOCH)` is made to.
# =============================================================================

from std.memory import ArcPointer

from clock import now_unix_ms
from sync import SpinMutex


struct _Cell(Movable):
    var mutex: SpinMutex
    var system: Bool
    var at: UInt64

    def __init__(out self, system: Bool, at: UInt64):
        self.mutex = SpinMutex()
        self.system = system
        self.at = at


struct UnixClock(Copyable, Movable):
    """The unix second now. Copies of a clock share what it reads."""

    var _cell: ArcPointer[_Cell]

    def __init__(out self, system: Bool, at: UInt64):
        self._cell = ArcPointer[_Cell](_Cell(system, at))

    @staticmethod
    def system() -> Self:
        """The wall clock."""
        return Self(True, 0)

    @staticmethod
    def fixed(at: UInt64) -> Self:
        """A clock that reads `at` until `set` moves it."""
        return Self(False, at)

    def set(self, at: UInt64):
        """Moves the clock to `at` and makes it a fixed one, for every copy."""
        self._cell[].mutex.lock()
        self._cell[].system = False
        self._cell[].at = at
        self._cell[].mutex.unlock()

    def now(self) -> UInt64:
        """The unix second it reads."""
        self._cell[].mutex.lock()
        var system = self._cell[].system
        var at = self._cell[].at
        self._cell[].mutex.unlock()
        if not system:
            return at
        return UInt64(max(now_unix_ms(), 0)) // 1000
