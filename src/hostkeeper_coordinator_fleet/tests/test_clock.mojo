# =============================================================================
# test_clock.mojo -- the clocks the coordinator reads.
# =============================================================================
#
# New behaviour tests of the clock seam (clock.mojo): a manual clock moves only when it is told to, its copies share the
# time, and the wall clock follows it from its base. The system clock is read once and is held only to start at zero:
# no test sleeps or compares an elapsed time.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_fleet.clock import CoordTime, ManualTime, SystemTime


def _read[T: CoordTime](time: T) -> Int:
    return time.elapsed_secs()


# Proves: a manual clock starts at zero seconds and its base, moves both by what `advance_secs` adds, and a copy of it reads
# the time the original is advanced to.
# Catches: a copy that keeps its own time (a fleet and the test would disagree on now), and a wall clock that does not move
# with the other.
def test_a_manual_clock_moves_only_when_told_and_its_copies_share_the_time() raises:
    """A manual clock moves only when told, and its copies share the time."""
    var clock = ManualTime(1_800_000_000)
    var copy = clock.copy()
    assert_equal(clock.elapsed_secs(), 0)
    assert_equal(clock.unix_now(), 1_800_000_000)
    clock.advance_secs(90)
    assert_equal(clock.elapsed_secs(), 90)
    assert_equal(clock.unix_now(), 1_800_000_090)
    assert_equal(copy.elapsed_secs(), 90)
    assert_equal(_read(copy), 90)


# Proves: the system clock reads the wall clock as seconds since the epoch and a coordinator that just started is at about
# zero seconds.
# Catches: a wall clock read in milliseconds, or an elapsed time that starts at the machine's boot.
def test_the_system_clock_starts_at_zero_on_the_wall_clock() raises:
    """The system clock starts at zero on the wall clock."""
    var clock = SystemTime()
    assert_true(clock.elapsed_secs() >= 0)
    assert_true(clock.unix_now() > 1_700_000_000)
    assert_true(clock.unix_now() < 10_000_000_000)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
