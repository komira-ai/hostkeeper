# =============================================================================
# test_validity.mojo -- the window a certificate is valid for, and the clock.
# =============================================================================
#
# The validity half of `the_small_parts` of crates/hostkeeper-enrollment/tests/
# units.rs (`Window::from_now` at its edges, `SystemClock`), with the bound the
# Mojo port adds: a time past an i64 is no certificate's time either. A test
# sets the time through `FixedClock`; no assertion here reads the wall clock
# but that the system clock is past the epoch.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_enrollment.validity import SystemClock, UnixClock, Window

# 9999-12-31T23:59:59Z, the last second a certificate's GeneralizedTime holds.
comptime LAST_SECOND = UInt64(253_402_300_799)


@fieldwise_init
struct FixedClock(Copyable, Movable, UnixClock):
    """A clock that reads what the test set."""

    var now: UInt64

    def now_unix(self) -> UInt64:
        return self.now


# Proves a window is `secs` seconds from `now`, both ends included, and that
# the clock the window is taken from is the one injected. Catches a window that
# starts anywhere but at the clock's now, or whose end is not now plus the secs.
def test_a_window_is_the_time_asked_from_now() raises:
    var window = Window.from_now(10, 5)
    assert_true(Bool(window))
    assert_equal(window.value().not_before, UInt64(10))
    assert_equal(window.value().not_after, UInt64(15))
    var empty = Window.from_now(0, 0)
    assert_true(Bool(empty))
    assert_equal(empty.value().not_after, UInt64(0))
        var from_clock = Window.from_now(FixedClock(1_800_000_000).now_unix(), 60)
    assert_equal(from_clock.value().not_before, UInt64(1_800_000_000))
    assert_equal(from_clock.value().not_after, UInt64(1_800_000_060))


# Proves a window whose end is past u64, past an i64 or past the year 9999 is
# none, and the last second of the year 9999 is a window. Catches a window that
# wraps around u64, one a certificate's four-digit year cannot hold, and the
# boundary read one second early or late.
def test_a_window_a_certificate_cannot_hold_is_none() raises:
    assert_false(Bool(Window.from_now(UInt64.MAX, 1)))
    assert_false(Bool(Window.from_now(UInt64.MAX, 0)))
    assert_false(Bool(Window.from_now(UInt64(1) << 63, 0)))
    var last = Window.from_now(LAST_SECOND, 0)
    assert_true(Bool(last))
    assert_equal(last.value().not_before, LAST_SECOND)
    assert_false(Bool(Window.from_now(LAST_SECOND, 1)))
    assert_false(Bool(Window.from_now(LAST_SECOND + 1, 0)))
    assert_false(Bool(Window.from_now(0, LAST_SECOND + 1)))
    assert_true(Bool(Window.from_now(0, LAST_SECOND)))


# Proves the system clock reads unix seconds past the epoch.
# Catches a system clock that reads 0 on a host whose clock is set.
def test_the_system_clock_reads_unix_seconds() raises:
    assert_true(SystemClock().now_unix() > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
