# =============================================================================
# unix_source.mojo -- the wall clock of the look and of the maintenance run, one handle for both.
# =============================================================================
#
# The wall clock of the look and of the maintenance run, one handle for both: `UnixSource.system()` reads the host's clock,
# `UnixSource.manual(secs)` is a clock a test moves (the Rust `SystemUnixClock` of crates/hostkeeper-link and its testing
# `FakeClock`). Copies share one reading.
#
# Deviations from the Rust:
#   * One type stands for the two Rust clocks. Production code never moves a system source; `set` and `advance` on one do nothing.
#   * `advance` saturates at the largest time.
# =============================================================================

from std.memory import ArcPointer

from clock import now_unix_ms
from sync import SpinMutex

from hostkeeper_daemon_maintenance.look_ports import UnixClock
from hostkeeper_daemon_maintenance.texts import sat_add_u64


struct _UnixState(Movable):
    var lock: SpinMutex
    var system: Bool
    var secs: UInt64

    def __init__(out self, system: Bool, secs: UInt64):
        self.lock = SpinMutex()
        self.system = system
        self.secs = secs


struct UnixSource(UnixClock, Copyable, Movable):
    """The host's clock, or a clock a test moves. A handle: copies share one reading."""

    var _state: ArcPointer[_UnixState]

    def __init__(out self, system: Bool, secs: UInt64):
        self._state = ArcPointer[_UnixState](_UnixState(system, secs))

    @staticmethod
    def system() -> Self:
        """The host's clock (a reading before the epoch is 0)."""
        return Self(True, 0)

    @staticmethod
    def manual(secs: UInt64) -> Self:
        """A clock at `secs`, moved only by `set` and `advance`."""
        return Self(False, secs)

    def set(self, secs: UInt64):
        """A manual clock reads `secs` from now on; a system clock is not moved."""
        if self._state[].system:
            return
        self._state[].lock.lock()
        self._state[].secs = secs
        self._state[].lock.unlock()

    def advance(self, secs: UInt64):
        """A manual clock moves on by `secs`, stopping at the largest time; a system clock is not moved."""
        if self._state[].system:
            return
        self._state[].lock.lock()
        self._state[].secs = sat_add_u64(self._state[].secs, secs)
        self._state[].lock.unlock()

    def unix_secs(self) -> UInt64:
        if self._state[].system:
            return UInt64(max(now_unix_ms(), 0)) // 1000
        self._state[].lock.lock()
        var secs = self._state[].secs
        self._state[].lock.unlock()
        return secs
