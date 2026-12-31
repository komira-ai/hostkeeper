# =============================================================================
# test_builtin_b.mojo -- the settle of a force: the units seen active when the run set was live are watched for
# `force_settle_secs`, and each is started once more when it drops.
# =============================================================================
#
# The port of the last eight tests of crates/hostkeeper-daemon/src/builtin_tests.rs (the first twenty-five are in
# test_builtin_a.mojo): a_unit_that_stays_active_settles_without_a_second_start,
# a_unit_that_drops_once_is_started_again_and_the_window_begins_again, a_unit_that_drops_twice_fails_the_settle,
# a_standby_never_seen_active_is_left_out_of_the_settle, two_units_that_drop_at_different_looks_are_each_started_once_more,
# only_the_unit_that_dropped_twice_is_named, a_second_start_that_errors_fails_the_settle and
# a_unit_that_stops_answering_is_a_unit_that_stopped. Every test of the Rust file is ported, in test_builtin_a.mojo or
# test_builtin_b.mojo; none is left out.
#
# Changes from the Rust: `Scripted` and `Goes` (the test's local `Goes`) are testing_builtin's handles; the second start that
# fails is given to `Scripted.new()` as its number; the error of the settle is read as the text the library raises. No test
# asserts a time: the clock moves only by what it is slept on, and the tests read its seconds.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.builtin_wait import start_and_settle
from hostkeeper_daemon.testing_builtin import Goes, Scripted, bools, text, units
from hostkeeper_daemon.testing_clock import TestClock

from hostkeeper_placed.unit_control import UnitControl
from hostkeeper_steps.clock import StepClock


def _settled[
    U: UnitControl, C: StepClock
](
    units: U,
    clock: C,
    run: List[String],
    start_secs: UInt64,
    start_name: String,
    settle_secs: UInt64,
) -> Optional[String]:
    """`start_and_settle`'s error text; none when the settle succeeded."""
    try:
        start_and_settle(units, clock, run, start_secs, start_name, settle_secs)
        return None
    except why:
        return Optional[String](why)


def _dropped_twice(unit: String, secs: String) -> String:
    """The error that names `unit` as one that was started again and was not active."""
    return (
        unit
        + ": was active, stopped, and was not active again after one more start, within force_settle_secs ("
        + secs
        + ")"
    )


# Proves a unit that stays active through the settle window is started once and the settle succeeds, ending when the window is
# over on the clock.
def test_a_unit_that_stays_active_settles_without_a_second_start() raises:
    var manager = Scripted.new()
    var clock = TestClock.new()
    var result = _settled(manager, clock, units("web.service"), 3, "the bound", 5)
    assert_true(not result, msg="the settle succeeds")
    assert_equal(text(manager.starts()), "web.service")
    assert_equal(clock.mono_secs(), UInt64(1005))


# Proves a unit that is active at the start and gone at a look of the window is started once more, and the settle succeeds once
# it stays active: the window begins again at the restart, here at the third look, so the settle ends five seconds after it.
# Catches a settle that ends the window where it began, or fails on the first drop.
def test_a_unit_that_drops_once_is_started_again_and_the_window_begins_again() raises:
    var manager = Scripted.new()
    manager.script("web.service", bools(True, True, True, True, False, True))
    var clock = TestClock.new()
    var result = _settled(manager, clock, units("web.service"), 3, "the bound", 5)
    assert_true(not result, msg="the settle succeeds")
    assert_equal(text(manager.starts()), "web.service | web.service")
    assert_equal(clock.mono_secs(), UInt64(1000 + 3 + 5))


# Proves a unit that is not active at a look after its second start fails the settle, naming the unit and `force_settle_secs`,
# with no third start.
def test_a_unit_that_drops_twice_fails_the_settle() raises:
    var manager = Scripted.new()
    manager.script("web.service", bools(True, False, True, False))
    var clock = TestClock.new()
    var result = _settled(manager, clock, units("web.service"), 3, "the bound", 5)
    assert_true(Bool(result), msg="the settle fails")
    assert_equal(result.value(), _dropped_twice("web.service", "5"))
    assert_equal(text(manager.starts()), "web.service | web.service")


# Proves a standby that was never active is not watched: with `a` active and `b` never, the settle succeeds and `b` is not
# started again.
def test_a_standby_never_seen_active_is_left_out_of_the_settle() raises:
    var manager = Scripted.new()
    manager.script("b.service", bools(False))
    var clock = TestClock.new()
    var result = _settled(manager, clock, units("a.service", "b.service"), 3, "the bound", 4)
    assert_true(not result, msg="the settle succeeds")
    assert_equal(text(manager.starts()), "a.service | b.service")


# Proves each watched unit has its own one restart: `a` drops at the first look of the window and `b` at a later look, after `a`
# was started again; both are started once more and the settle succeeds when both stay active.
def test_two_units_that_drop_at_different_looks_are_each_started_once_more() raises:
    var manager = Scripted.new()
    manager.script("a.service", bools(True, False, True))
    manager.script("b.service", bools(True, True, True, False, True))
    var clock = TestClock.new()
    var result = _settled(manager, clock, units("a.service", "b.service"), 3, "the bound", 5)
    assert_true(not result, msg="the settle succeeds")
    assert_equal(text(manager.starts()), "a.service | b.service | a.service | b.service")


# Proves a unit that was started again and drops once more fails the settle while another unit that never dropped is not named.
def test_only_the_unit_that_dropped_twice_is_named() raises:
    var manager = Scripted.new()
    manager.script("a.service", bools(True, False, True, False))
    manager.script("b.service", bools(True))
    var clock = TestClock.new()
    var result = _settled(manager, clock, units("a.service", "b.service"), 3, "the bound", 5)
    assert_true(Bool(result), msg="the settle fails")
    assert_equal(result.value(), _dropped_twice("a.service", "5"))


# Proves a second start that errors fails the settle with the manager's words and the unit.
def test_a_second_start_that_errors_fails_the_settle() raises:
    var manager = Scripted(2)
    manager.script("web.service", bools(True, False))
    var clock = TestClock.new()
    var result = _settled(manager, clock, units("web.service"), 3, "the bound", 5)
    assert_true(Bool(result), msg="the settle fails")
    assert_equal(
        result.value(),
        "web.service: was active, stopped, and starting it again failed: start web.service failed: the manager refuses",
    )


# Proves a unit that does not answer in the window counts as not active, so the settle starts it again and then fails it: the
# one unit seen active through the live check goes mute.
def test_a_unit_that_stops_answering_is_a_unit_that_stopped() raises:
    var manager = Goes()
    var clock = TestClock.new()
    var result = _settled(manager, clock, units("web.service"), 3, "the bound", 5)
    assert_true(Bool(result), msg="the settle fails")
    assert_true(result.value().startswith("web.service: was active, stopped"), msg=result.value())
    assert_equal(text(manager.starts()), "web.service | web.service")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
