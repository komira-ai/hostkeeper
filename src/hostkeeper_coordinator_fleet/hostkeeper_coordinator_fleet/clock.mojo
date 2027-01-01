# =============================================================================
# clock.mojo -- the clock seam of the coordinator: seconds since it started, and the wall clock.
# =============================================================================
#
# The port of the two readings of time the coordinator's fleet is driven by in crates/hostkeeper-coordinator: the
# coordinator's own monotonic time (`Instant` since it started, which every `Fleet` method takes as a `Duration`) and the
# wall clock (`SystemTime`, `unix_now`). A test drives the manual clock; the coordinator, the system clock; no test sleeps.
#
# Differences from the Rust: the Rust reads `Instant::now()` and `SystemTime::now()` where it needs them; here one trait
# says both, so the fleet's callers take it as a parameter. `ManualTime` is built on komira's `ManualClock`, whose copies
# share the time they are advanced by.
# =============================================================================

from clock import ManualClock, MonotonicClock

from hostkeeper_coordinator_store.unix_clock import UnixClock


trait CoordTime:
    """The two readings of time the coordinator needs."""

    def elapsed_secs(self) -> Int:
        """Whole seconds since the coordinator started: the time every `Fleet` method takes."""
        ...

    def unix_now(self) -> UInt64:
        """Seconds since the epoch by the wall clock."""
        ...


struct SystemTime(CoordTime, Copyable, Movable):
    """The system's clocks: the monotonic clock since this value was made, and the wall clock."""

    var _start_ns: Int

    def __init__(out self):
        self._start_ns = Int(MonotonicClock().now_ns())

    def elapsed_secs(self) -> Int:
        return (Int(MonotonicClock().now_ns()) - self._start_ns) // 1_000_000_000

    def unix_now(self) -> UInt64:
        return UnixClock.system().now()


struct ManualTime(CoordTime, Copyable, Movable):
    """A clock a test drives: it reads what it was set to and what `advance_secs` added; its copies share the time."""

    var _clock: ManualClock
    var _unix_base: UInt64

    def __init__(out self, unix_base: UInt64):
        """A clock at the coordinator's start, which the wall clock read as `unix_base`."""
        self._clock = ManualClock()
        self._unix_base = unix_base

    def advance_secs(self, secs: Int):
        """Moves both readings on by `secs` seconds."""
        self._clock.advance_ns(UInt64(secs) * 1_000_000_000)

    def elapsed_secs(self) -> Int:
        return Int(self._clock.now_ns()) // 1_000_000_000

    def unix_now(self) -> UInt64:
        return self._unix_base + UInt64(self.elapsed_secs())


struct Time(CoordTime, Copyable, Movable):
    """The clock a `Core` reads: the system's, or a manual one a test drives. Copies of a manual `Time` share the time."""

    var _system: Optional[SystemTime]
    var _manual: Optional[ManualTime]

    def __init__(out self, var system: Optional[SystemTime], var manual: Optional[ManualTime]):
        self._system = system^
        self._manual = manual^

    @staticmethod
    def system() -> Self:
        """The coordinator's own clocks, started now."""
        return Self(Optional[SystemTime](SystemTime()), Optional[ManualTime]())

    @staticmethod
    def manual(unix_base: UInt64) -> Self:
        """A clock a test drives, which starts at 0 seconds and whose wall clock reads `unix_base` then."""
        return Self(Optional[SystemTime](), Optional[ManualTime](ManualTime(unix_base)))

    def is_manual(self) -> Bool:
        """Whether a test drives it."""
        return Bool(self._manual)

    def advance_secs(self, secs: Int):
        """Moves a manual clock on by `secs` seconds; the system's does not move."""
        if self._manual:
            self._manual.value().advance_secs(secs)

    def elapsed_secs(self) -> Int:
        if self._manual:
            return self._manual.value().elapsed_secs()
        return self._system.value().elapsed_secs()

    def unix_now(self) -> UInt64:
        if self._manual:
            return self._manual.value().unix_now()
        return self._system.value().unix_now()
