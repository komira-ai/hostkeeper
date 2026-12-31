# =============================================================================
# shared_clock.mojo -- a unix clock whose copies share one settable time.
# =============================================================================
#
# The port of the injected wall clock of crates/hostkeeper-enroll/tests/enroll/support.rs (`Wall`, `FakeWall`): the
# CA a test builds (`Ca[SharedClock]`) and the test itself move one time. It never advances by itself and reads no
# clock after it is made. `SharedClock()` starts at the real time of its making, because a certificate a TLS stand-in
# presents is checked by s2n against the real clock; `SharedClock(at=...)` starts anywhere, for tests that only read
# certificates.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_enrollment import SystemClock, UnixClock


struct _ClockCell(Movable):
    var lock: SpinMutex
    var secs: UInt64

    def __init__(out self, secs: UInt64):
        self.lock = SpinMutex()
        self.secs = secs


struct SharedClock(Copyable, Movable, UnixClock):
    """A `UnixClock` whose copies share one time, which only `set` and `advance` move."""

    var _cell: ArcPointer[_ClockCell]

    def __init__(out self):
        """A clock that reads the system's time as of now, and then stands still."""
        self._cell = ArcPointer[_ClockCell](_ClockCell(SystemClock().now_unix()))

    def __init__(out self, *, at: UInt64):
        """A clock that reads `at` seconds."""
        self._cell = ArcPointer[_ClockCell](_ClockCell(at))

    def now_unix(self) -> UInt64:
        """The seconds since the epoch the clock reads now."""
        self._cell[].lock.lock()
        var secs = self._cell[].secs
        self._cell[].lock.unlock()
        return secs

    def set(self, secs: UInt64):
        """Makes every copy of this clock read `secs`."""
        self._cell[].lock.lock()
        self._cell[].secs = secs
        self._cell[].lock.unlock()

    def advance(self, secs: UInt64):
        """Moves every copy of this clock `secs` seconds on."""
        self._cell[].lock.lock()
        self._cell[].secs += secs
        self._cell[].lock.unlock()
