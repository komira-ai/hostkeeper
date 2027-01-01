# =============================================================================
# test_deadline.mojo -- the write deadline of a listener's connections: a write that makes no progress for the patience times out, one that makes
# progress does not, and a peer that keeps reading slowly is never cut off.
# =============================================================================
#
# The port of the WriteDeadline tests of crates/hostkeeper-coordinator/src/listen_tests.rs, over a `Deadline` on a manual clock (komira's
# `ManualClock`: the time moves only when a test moves it, and nothing here sleeps):
#
#   a_write_the_peer_does_not_take_times_out_after_the_patience   -> same name
#   a_peer_that_keeps_reading_is_not_cut_off                     -> same name (the progress is a flag, the peer's reads are the test's steps)
#
# Not ported, and why:
#
# - `a_released_connection_is_not_held_to_the_patience`: `Patience` is the upgrade hook of the console and the terminal (step H13); the Mojo
#   `Deadline` has none.
# - `flush_shutdown_and_read_reach_the_connection`: the Rust `WriteDeadline` wraps a stream and forwards read, flush and shutdown; the Mojo
#   `Deadline` is the clock rule alone and wraps nothing, so there is no forwarding to test (a stream's reads and writes are test_serve_http's).
#
# The rule of `Deadline.limit(progressed)`, as the contract of the Rust `Deadline::limit`: True when the write has waited for the patience, False
# otherwise. A write that progressed stops the clock; the first one that did not starts it (at that moment, not before); one that did not, with
# the patience passed since the start (exactly the patience is passed), is expired and stops the clock again.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from clock import ManualClock

from hostkeeper_coordinator_api.deadline import Deadline

comptime _PATIENCE: UInt64 = 200_000_000
"""The patience of the tests, in nanoseconds of the manual clock (the Rust tests use 200 ms)."""


def _deadline(clock: ManualClock) -> Deadline[ManualClock]:
    return Deadline[ManualClock](clock.copy(), _PATIENCE)


# Catches: a write that waits for ever on a peer that does not read.
def test_a_write_the_peer_does_not_take_times_out_after_the_patience() raises:
    """Proves: a write that waits on a peer that does not read never expires while the patience has not passed (however often it is looked at), then expires; a write that made progress first is not limited."""
    var clock = ManualClock()
    var deadline = _deadline(clock)
    assert_false(deadline.limit(True))
    assert_false(deadline.limit(False))
    clock.advance_ns(_PATIENCE // 2)
    assert_false(deadline.limit(False))
    assert_false(deadline.limit(False))
    clock.advance_ns(_PATIENCE)
    assert_true(deadline.limit(False))


# Catches: an off-by-one at the boundary, so a peer is cut one tick early or granted one more.
def test_the_patience_is_measured_to_the_nanosecond_from_the_first_wait() raises:
    """Proves: the patience is measured from the first write that waited, to the nanosecond: one nanosecond short of it is not expired, the patience itself is."""
    var clock = ManualClock(5_000)
    var deadline = _deadline(clock)
    assert_false(deadline.limit(False))
    clock.advance_ns(_PATIENCE - 1)
    assert_false(deadline.limit(False))
    clock.advance_ns(1)
    assert_true(deadline.limit(False))


# Catches: a deadline that runs from the connection's start, which would cut every connection that sat idle longer than the patience.
def test_the_clock_starts_at_the_first_wait_and_not_at_the_start() raises:
    """Proves: the clock starts when a write first has to wait and not when the deadline is made: a long quiet time before the first wait costs nothing."""
    var clock = ManualClock()
    var deadline = _deadline(clock)
    clock.advance_ns(_PATIENCE * 10)
    assert_false(deadline.limit(True))
    assert_false(deadline.limit(False))
    clock.advance_ns(_PATIENCE - 1)
    assert_false(deadline.limit(False))


# Catches: the deadline running from the first byte of a long response instead of from the last write that made progress.
def test_a_peer_that_keeps_reading_is_not_cut_off() raises:
    """Proves: a write that makes progress stops the clock, and the next wait starts it afresh: a peer that keeps reading, slowly, is never cut off."""
    var clock = ManualClock()
    var deadline = _deadline(clock)
    # Five reads, each three quarters of the patience after the last: the Rust reader's pace.
    for _ in range(5):
        assert_false(deadline.limit(False))
        clock.advance_ns(_PATIENCE * 3 // 4)
        assert_false(deadline.limit(False))
        assert_false(deadline.limit(True))
    # The same pace without the progress is cut off at the second look.
    var stalled = _deadline(clock)
    assert_false(stalled.limit(False))
    clock.advance_ns(_PATIENCE * 3 // 4)
    assert_false(stalled.limit(False))
    clock.advance_ns(_PATIENCE * 3 // 4)
    assert_true(stalled.limit(False))


# Catches: an expired deadline that stays expired and cuts every later write at once, or one that reads a copy of the clock frozen at its start.
def test_an_expired_deadline_starts_again_at_the_next_wait() raises:
    """Proves: after it expires the clock is stopped: the next wait starts a new patience, and a deadline over a clock a test copied reads that clock."""
    var clock = ManualClock()
    var deadline = _deadline(clock)
    assert_false(deadline.limit(False))
    clock.advance_ns(_PATIENCE)
    assert_true(deadline.limit(False))
    assert_false(deadline.limit(False))
    clock.advance_ns(_PATIENCE - 1)
    assert_false(deadline.limit(False))
    clock.advance_ns(1)
    assert_true(deadline.limit(False))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
