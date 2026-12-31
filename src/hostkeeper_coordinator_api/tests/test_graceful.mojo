# =============================================================================
# test_graceful.mojo -- the count of open connections, the stop the listeners and their connections share, and the wait for the connections to end.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/graceful_tests.rs. Nothing here waits on a clock: each step is a call and a read.
#
#   the_count_follows_the_connections_open_on_any_handle                     -> same name
#   the_stop_reaches_every_waiter_on_any_handle_even_a_late_one              -> same name (`stopped` is `is_stopped`, polled, not awaited)
#   the_stop_says_how_many_are_open_and_the_end_says_none_is                 -> same name, without the two log lines
#   closed_waits_for_the_last_open_connection                                -> same name (`closed` is `is_closed`, polled)
#   accepting_is_dropped_at_the_stop_and_the_rest_goes_on                    -> a_loop_on_is_stopped_ends_at_the_stop_and_the_count_goes_on
#
# Differences from the Rust, stated:
#
# - Rust awaits `stopped()` and `closed()`; here the serve loop polls `is_stopped()` and the stop's wait polls `is_closed()`, so "does not resolve
#   while" is "reads false while" and "resolves" is "reads true".
# - The two log lines of `stop` (`stopping: the listeners accept no more connections, and the open ones finish`, with `open`) and of `closed`
#   (`stopped: every connection has ended`) are not read: the logger has no capture here.
# - `accept_until_stopped` takes a future of accepting and drops it at the stop; a Mojo accept loop is `while not graceful.is_stopped()` on its
#   lane, and the listener's own stop is tested in test_listen_loopback. The test of the loop condition is written here.
# - An `Open` is released by ending its life (`_ = guard^`), as a Rust guard is by `drop`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_api.graceful import Graceful


# Catches: a count that is per handle, so a listener's connections are not seen by the stop, or one that an ended guard leaves behind.
def test_the_count_follows_the_connections_open_on_any_handle() raises:
    """Proves: the count of open connections goes up by one for each `open` and down by one when each guard ends, in any order, and is shared by the copies of a handle."""
    var graceful = Graceful()
    var other = graceful.copy()
    assert_equal(graceful.count(), 0)
    var first = graceful.open()
    var second = other.open()
    assert_equal(graceful.count(), 2)
    assert_equal(other.count(), 2)
    _ = first^
    assert_equal(other.count(), 1)
    _ = second^
    assert_equal(graceful.count(), 0)


# Catches: a guard whose move counts it twice, or whose end subtracts when the guard was only handed on.
def test_a_guard_that_is_moved_counts_once_and_the_count_follows_the_order_of_the_ends() raises:
    """Proves: guards that end in the opposite order of opening leave the count right at each step, and a guard that is moved is still one connection."""
    var graceful = Graceful()
    var a = graceful.open()
    var b = graceful.open()
    var c = graceful.open()
    assert_equal(graceful.count(), 3)
    var moved = a^
    assert_equal(graceful.count(), 3)
    _ = c^
    assert_equal(graceful.count(), 2)
    _ = moved^
    assert_equal(graceful.count(), 1)
    _ = b^
    assert_equal(graceful.count(), 0)


# Catches: a stop that reaches only the handle that called it, one that a late connection (a handshake that ends after the stop) never hears, and a
# signal that fires on its own.
def test_the_stop_reaches_every_waiter_on_any_handle_even_a_late_one() raises:
    """Proves: `is_stopped` reads false while nobody has stopped the handle, reads true on every copy once `stop` runs on one (made before or after), and reads true at once for a copy made after."""
    var graceful = Graceful()
    var early = graceful.copy()
    assert_false(early.is_stopped())
    assert_false(graceful.is_stopped())
    graceful.copy().stop()
    assert_true(early.is_stopped())
    assert_true(graceful.is_stopped())
    var late = graceful.copy()
    assert_true(late.is_stopped())


# Catches: a stop that a second call or the last guard's end puts back, so the listeners would accept again.
def test_a_stop_is_never_taken_back() raises:
    """Proves: a stop only moves from false to true: stopping again leaves it stopped, and ending the connections does not clear it."""
    var graceful = Graceful()
    var guard = graceful.open()
    graceful.stop()
    graceful.stop()
    assert_true(graceful.is_stopped())
    _ = guard^
    assert_true(graceful.is_stopped())
    assert_equal(graceful.count(), 0)


# Catches: a stop whose wait is for a connection that does not exist, and a count read after the connections are gone.
def test_the_stop_says_how_many_are_open_and_the_end_says_none_is() raises:
    """Proves: with none open `is_closed` reads true at once, stopped or not, and with two open and the stop run it reads false and `count` says 2."""
    var graceful = Graceful()
    graceful.stop()
    assert_equal(graceful.count(), 0)
    assert_true(graceful.is_closed())
    var busy = Graceful()
    var first = busy.open()
    var second = busy.open()
    busy.stop()
    assert_equal(busy.count(), 2)
    assert_false(busy.is_closed())
    _ = first^
    _ = second^
    assert_true(busy.is_closed())


# Catches: a stop that returns at the first connection to end, or on the stop signal alone.
def test_closed_waits_for_the_last_open_connection() raises:
    """Proves: `is_closed` with two connections open reads false while one is still open, and reads true when the last has ended (ended through another copy)."""
    var graceful = Graceful()
    var first = graceful.open()
    var other = graceful.copy()
    var second = other.open()
    graceful.stop()
    assert_false(graceful.is_closed())
    _ = first^
    assert_false(graceful.is_closed())
    assert_false(other.is_closed())
    _ = second^
    assert_true(graceful.is_closed())
    assert_true(other.is_closed())


# Catches: accepting that goes on after the stop, so a connection is accepted that nothing waits for, and a stop that forgets the connections it found.
def test_a_loop_on_is_stopped_ends_at_the_stop_and_the_count_goes_on() raises:
    """Proves: a loop that polls `is_stopped` before each round (the shape of a listener's accept loop) runs its rounds while the handle is not stopped and ends at the stop, the connections already counted stay counted after it, and their end is what `is_closed` waits for."""
    var graceful = Graceful()
    var held = graceful.open()
    var rounds = 0
    while not graceful.is_stopped():
        rounds += 1
        if rounds == 3:
            graceful.stop()
    assert_equal(rounds, 3)
    assert_equal(graceful.count(), 1)
    assert_false(graceful.is_closed())
    _ = held^
    assert_true(graceful.is_closed())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
