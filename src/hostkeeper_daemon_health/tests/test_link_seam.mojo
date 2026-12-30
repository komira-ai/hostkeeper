# =============================================================================
# test_link_seam.mojo -- the daemon's Unix clock of the link's stand-ins: the seconds it gives for a wall clock in milliseconds.
# =============================================================================
#
# Not a port of a Rust test: crates/hostkeeper-daemon/src/unix_clock.rs has no test of its own (its `SystemUnixClock` reads
# `SystemTime::now()`). The Mojo reads the seconds through `UnixClockOf` over a `WallMillis`, so the test sets the wall clock.
#
# Tests: the_unix_clock_gives_the_whole_seconds_of_its_wall_clock_and_none_before_the_epoch.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_health.link_seam import UnixClockOf, WallMillis, system_unix_clock


struct _Wall(WallMillis, Copyable, Movable):
    """A wall clock that reads what the test set."""

    var ms: Int64

    def __init__(out self, ms: Int64):
        self.ms = ms

    def unix_ms(self) -> Int64:
        return self.ms


def _secs(ms: Int64) -> UInt64:
    return UnixClockOf[_Wall](_Wall(ms)).unix_secs()


# Proves the Unix clock gives the whole seconds of its wall clock's milliseconds (cut down, not rounded: 1999 ms is second 1, 2000
# ms second 2), a time of the daemon's era to the second, and 0 for any reading before the epoch; and that the daemon's clock is
# that clock over the machine's wall clock (read once, its value not asserted against a time). Catches seconds rounded up (a
# record read a second ahead of when it was read), a clock set before the epoch giving a huge unsigned second, or milliseconds
# taken for seconds.
def test_the_unix_clock_gives_the_whole_seconds_of_its_wall_clock_and_none_before_the_epoch() raises:
    assert_equal(_secs(0), UInt64(0))
    assert_equal(_secs(999), UInt64(0))
    assert_equal(_secs(1000), UInt64(1))
    assert_equal(_secs(1999), UInt64(1))
    assert_equal(_secs(2000), UInt64(2))
    assert_equal(_secs(1_795_000_000_123), UInt64(1_795_000_000))
    assert_equal(_secs(-1), UInt64(0))
    assert_equal(_secs(Int64.MIN), UInt64(0))
    var system = system_unix_clock()
    assert_true(system.wall.unix_ms() > 0, "the machine's wall clock is after the epoch")
    assert_true(system.unix_secs() > 0, "and its seconds are too")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
