# =============================================================================
# test_unix_clock.mojo -- the clock the operations store stamps its audit lines by.
# =============================================================================
#
# The Rust store holds `Arc<dyn Fn() -> u64>` (`OpsStore::with_unix`); `UnixClock` is the one Mojo type that stands for it, with
# the wall clock and a clock a test sets. These tests are written for the port: the Rust has no test of the closure itself.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_coordinator_store.unix_clock import UnixClock


# Proves: a fixed clock reads the second it was made with, until it is moved; moving it changes what every copy of it reads.
# Catches: a copy of the clock that keeps its own second, so the store and the test read two times.
def test_a_fixed_clock_reads_what_it_was_set_to_in_every_copy() raises:
    var clock = UnixClock.fixed(1_800_000_000)
    var copy = clock.copy()
    assert_equal(clock.now(), 1_800_000_000)
    clock.set(1_800_000_060)
    assert_equal(clock.now(), 1_800_000_060)
    assert_equal(copy.now(), 1_800_000_060)


# Proves: moving the wall clock makes it a fixed clock that every copy of it reads, whatever the wall clock was.
# Catches: a system clock that ignores `set`, so that a test could not stamp the audit lines it asserts on.
def test_moving_the_system_clock_makes_it_a_fixed_clock() raises:
    var clock = UnixClock.system()
    var copy = clock.copy()
    _ = clock.now()  # the wall clock is read, and nothing is asserted of what it says
    clock.set(5)
    assert_equal(clock.now(), 5)
    assert_equal(copy.now(), 5)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
