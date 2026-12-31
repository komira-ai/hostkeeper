# =============================================================================
# test_unix_source.mojo -- `UnixSource`, the wall clock of the look and of the maintenance run: the host's, and one a test moves.
# =============================================================================
#
# New in the Mojo port (the Rust has `SystemUnixClock` and a testing `FakeClock` in crates/hostkeeper-link). The system source reads
# the host's clock, so no test asserts a value of it beyond "later than 2026-09-01"; a manual source is moved only by `set` and
# `advance`, so nothing here waits for time to pass.
#
# Tests:
#   * test_the_system_clock_reads_a_time_after_the_port_began -- the host's reading is past 1_788_220_800 seconds (2026-09-01). Catches
#     a reading in milliseconds or in zero, from a clock read the wrong way.
#   * test_set_and_advance_on_a_system_source_do_nothing -- two reads around `set` and `advance` stay on the host's clock. Catches a
#     production source a stray call could move back to the epoch.
#   * test_a_manual_clock_reads_what_it_was_made_at_until_it_is_moved -- `manual(secs)` reads `secs`; `set` replaces it; `advance` adds.
#     Catches an `advance` that replaces and a `set` that adds.
#   * test_advance_saturates_at_the_largest_time -- advancing past the largest value stays at it. Catches a wrap to a small time.
#   * test_copies_of_a_manual_clock_share_one_reading -- a copy moved by `set` or `advance` moves the original. Catches a copy with a
#     clock of its own, which a look thread would then read stale.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_maintenance.look_ports import UnixClock
from hostkeeper_daemon_maintenance.unix_source import UnixSource


def _read[C: UnixClock](clock: C) -> UInt64:
    """The reading through the port, as a look reads it."""
    return clock.unix_secs()


# Proves the host's clock is a time after 2026-09-01 in seconds. Catches a reading in milliseconds (past the upper bound) or a clock that reads zero.
def test_the_system_clock_reads_a_time_after_the_port_began() raises:
    var now = UnixSource.system().unix_secs()
    assert_true(now > 1_788_220_800)
    assert_true(now < 10_000_000_000)


# Proves `set` and `advance` on a system source change nothing it reads: it stays the host's clock. Catches a production source that
# a stray call moves back to the epoch.
def test_set_and_advance_on_a_system_source_do_nothing() raises:
    var clock = UnixSource.system()
    clock.set(5)
    assert_true(clock.unix_secs() > 1_788_220_800)
    clock.advance(1_000)
    assert_true(clock.unix_secs() > 1_788_220_800)
    assert_true(_read(clock) < 10_000_000_000)


# Proves a manual clock reads the time it was made at until it is moved, `set` replaces the reading and `advance` adds to it, also
# through the `UnixClock` port. Catches an `advance` that replaces and a `set` that adds.
def test_a_manual_clock_reads_what_it_was_made_at_until_it_is_moved() raises:
    var clock = UnixSource.manual(2_000_000_000)
    assert_equal(clock.unix_secs(), 2_000_000_000)
    assert_equal(clock.unix_secs(), 2_000_000_000)
    clock.advance(30)
    assert_equal(clock.unix_secs(), 2_000_000_030)
    clock.set(7)
    assert_equal(_read(clock), 7)
    clock.advance(0)
    assert_equal(clock.unix_secs(), 7)
    clock.set(0)
    assert_equal(clock.unix_secs(), 0)


# Proves advancing a manual clock past the largest time leaves it at the largest time. Catches a wrap to a small time.
def test_advance_saturates_at_the_largest_time() raises:
    var clock = UnixSource.manual(UInt64.max - 5)
    clock.advance(3)
    assert_equal(clock.unix_secs(), UInt64.max - 2)
    clock.advance(10)
    assert_equal(clock.unix_secs(), UInt64.max)
    clock.advance(UInt64.max)
    assert_equal(clock.unix_secs(), UInt64.max)


# Proves the copies of a manual clock share one reading: moving the copy moves the original, and the other way. Catches a copy with a
# clock of its own, which the look's thread would read stale.
def test_copies_of_a_manual_clock_share_one_reading() raises:
    var clock = UnixSource.manual(100)
    var copy = clock.copy()
    copy.advance(5)
    assert_equal(clock.unix_secs(), 105)
    clock.set(900)
    assert_equal(copy.unix_secs(), 900)
    var third = copy.copy()
    third.advance(1)
    assert_equal(clock.unix_secs(), 901)
    assert_equal(copy.unix_secs(), 901)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
