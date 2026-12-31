# =============================================================================
# test_inventory_window.mojo -- the approval window of an inventory record.
# =============================================================================
#
# Ports the part of crates/hostkeeper-coordinator/src/inventory_window_tests.rs that is `RecordWindow` itself: the limits of
# `--record-approve-for` and `--record-approve-max` and the end `RecordWindow::end` chooses (the Rust tests reach it through
# `Enrollment.AddRecord` and `Enrollment.OpenRecord`: the fleet's). Its refusal is the raise of `InvalidWindow` here.
# Not ported: the states a window shows (`state_at`, `mark_used`) and the calls, which are the fleet's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.inventory_window import (
    DEFAULT_APPROVE_FOR_SECS,
    DEFAULT_APPROVE_MAX_SECS,
    InvalidWindow,
    RecordWindow,
    WindowAboveMax,
)

comptime NOW: UInt64 = 1_800_000_000


def _refused(window: RecordWindow, until: UInt64, for_secs: UInt64, has_role: Bool) -> Bool:
    try:
        _ = window.end(until, for_secs, has_role, NOW)
    except:
        return True
    return False


# Proves: the defaults are a day and at most a week, and a window made of two limits keeps them.
# Catches: the flags' defaults drifting from the documented ones.
def test_the_default_window_is_a_day_and_at_most_a_week() raises:
    var window = RecordWindow()
    assert_equal(window.for_secs(), 86_400)
    assert_equal(window.max_secs(), 604_800)
    assert_equal(DEFAULT_APPROVE_FOR_SECS, 86_400)
    assert_equal(DEFAULT_APPROVE_MAX_SECS, 604_800)
    var made = RecordWindow.new(600, 3600)
    assert_equal(made.for_secs(), 600)
    assert_equal(made.max_secs(), 3600)
    assert_equal(RecordWindow.new(3600, 3600).for_secs(), 3600)


# Proves: a default window longer than the longest is refused with the text the flag's error shows, naming both.
# Catches: a coordinator that starts with a default window it would then refuse to open.
def test_a_default_window_above_the_most_is_refused_with_both_numbers() raises:
    var text = String()
    try:
        _ = RecordWindow.new(7200, 3600)
    except why:
        text = String(why)
        assert_equal(why, WindowAboveMax(7200, 3600))
    assert_equal(
        text,
        "--record-approve-for: 7200 seconds is longer than --record-approve-max, 3600 seconds: a record's default window"
        " may not outlast the longest one",
    )


# Proves: a record that names a role and asks for nothing is open for the default from now, one asking for seconds for them,
# one asking for an end ahead and within the most for that end; a record that names no role and asks for nothing has no window (0).
# Catches: a window that starts from the epoch, or one with an end the caller did not ask for.
def test_the_end_of_a_window_is_the_one_asked_for_or_the_default() raises:
    var window = RecordWindow.new(600, 3600)
    assert_equal(window.end(0, 0, True, NOW), NOW + 600)
    assert_equal(window.end(0, 90, True, NOW), NOW + 90)
    assert_equal(window.end(0, 3600, True, NOW), NOW + 3600)
    assert_equal(window.end(NOW + 120, 0, True, NOW), NOW + 120)
    assert_equal(window.end(NOW + 3600, 0, True, NOW), NOW + 3600)
    assert_equal(window.end(0, 0, False, NOW), 0)


# Proves: every window that is not allowed is refused as `InvalidWindow`: any window asked for a record with no role, an end
# and seconds together, an end not after now, an end or seconds beyond the most.
# Catches: a window longer than the operator allowed, and a past end that opens a window already closed.
def test_every_window_not_allowed_is_refused() raises:
    var window = RecordWindow.new(600, 3600)
    assert_true(_refused(window, NOW + 60, 0, False))
    assert_true(_refused(window, 0, 60, False))
    assert_true(_refused(window, NOW + 60, 60, True))
    assert_true(_refused(window, NOW, 0, True))
    assert_true(_refused(window, NOW - 1, 0, True))
    assert_true(_refused(window, NOW + 3601, 0, True))
    assert_true(_refused(window, 0, 3601, True))
    assert_false(_refused(window, 0, 0, False))
    var text = String()
    try:
        _ = window.end(0, 3601, True, NOW)
    except why:
        text = String(why)
        assert_equal(why, InvalidWindow())
    assert_equal(text, "invalid_window")


# Proves: a window that would pass the largest second ends at the largest second, not before it.
# Catches: an arithmetic wrap that turns a far end into a window already closed.
def test_a_window_past_the_largest_second_saturates() raises:
    var window = RecordWindow.new(UInt64.max, UInt64.max)
    assert_equal(window.end(0, 0, True, UInt64.max - 5), UInt64.max)
    assert_equal(window.end(0, 10, True, UInt64.max - 5), UInt64.max)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
