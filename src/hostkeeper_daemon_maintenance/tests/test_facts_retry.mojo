# =============================================================================
# test_facts_retry.mojo -- when a failed look is tried again: sooner than the hour, doubling, counted from the end of the failed
# look and never past the hour after it started; and the arithmetic of `retry_secs` at its ends.
# =============================================================================
#
# Port of the retry tests of crates/hostkeeper-daemon/src/maintenance_facts_tests.rs. The clock is a manual `UnixSource`, the
# slow collector moves it, and the dispatcher keeps each look until the test runs it, so nothing sleeps and nothing is timed.
#
#  * a_failed_look_is_tried_again_sooner_doubling_up_to_the_hour -- a look that fails is tried again 5 minutes after it ended,
#    then 10, 20, 40 minutes, then the hour, never a second before; a look that succeeds puts the next one an hour after it
#    and starts the count again, so the failure after it is tried again 5 minutes later. Catches a retry that is early, late,
#    does not double, passes the hour, or keeps counting after a success.
#  * the_retry_counts_from_the_end_of_the_failed_look_and_never_passes_the_hour -- a look that waited 200 seconds for a lock is
#    tried again 300 seconds after that (500 after it started), and one that failed after 3500 seconds is tried again at the
#    hour. Catches a retry counted from the start of the look, and one that runs past the hour after the start.
#  * look_again_during_a_failed_look_is_not_put_off_by_the_retry -- `look_again` while a look runs that then fails still starts
#    the next look at once. Catches a retry that puts off a look that was asked for.
#  * the_retry_doubles_from_five_minutes_and_stays_at_the_hour -- `RETRY_SECS` is 300; counts 0 and 1 give 300, 2 gives 600,
#    4 gives 2400, 5 and above give the hour, whatever the count (64, the largest `UInt32`). Catches a doubling that overflows
#    for a large count of failures in a row.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_maintenance.facts import LOOK_SECS, MaintenanceFacts, RETRY_SECS, retry_secs
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.testing_collectors import (
    ManualDispatch,
    ScriptedCollector,
    ScriptedSet,
    calls_notes,
    simple,
)
from hostkeeper_daemon_maintenance.testing_look import FixedOwn, RecordingLog, START
from hostkeeper_daemon_maintenance.collect import Section
from hostkeeper_daemon_maintenance.unix_source import UnixSource


def _after_a_slow_failed_look(secs: UInt64, due_after_start: UInt64) raises:
    """A look that takes `secs` of the clock and fails is not tried again before `due_after_start` seconds after it started."""
    var clock = UnixSource.manual(START)
    var dispatch = ManualDispatch()
    var sink = MaintenanceFacts[ScriptedSet, FixedOwn, UnixSource, ManualDispatch, RecordingLog](
        ScriptedSet.of(ScriptedCollector.slow(clock, secs, calls_notes())),
        FixedOwn.none(),
        LinuxScope(LinuxScope.SECURITY),
        clock.copy(),
        dispatch.copy(),
        RecordingLog(),
    )
    _ = sink.report()
    assert_true(dispatch.run_next())
    clock.set(START + due_after_start - 1)
    _ = sink.report()
    assert_equal(dispatch.pending(), 0, "a look of " + String(secs) + "s, one second early")
    clock.set(START + due_after_start)
    _ = sink.report()
    assert_equal(dispatch.pending(), 1, "a look of " + String(secs) + "s, on time")


def test_a_failed_look_is_tried_again_sooner_doubling_up_to_the_hour() raises:
    var calls = calls_notes()
    var apt = ScriptedCollector.failing("apt", "the lock was held", calls)
    var r = simple(ScriptedSet.of(apt))
    _ = r.sink.report()
    r.run_look()
    var waits = List[UInt64]()
    waits.append(300)
    waits.append(600)
    waits.append(1200)
    waits.append(2400)
    waits.append(3600)
    waits.append(3600)
    for i in range(len(waits)):
        var after = waits[i]
        r.clock.advance(after - 1)
        _ = r.sink.report()
        assert_equal(r.dispatch.pending(), 0, "not before " + String(after) + "s")
        r.clock.advance(1)
        _ = r.sink.report()
        assert_equal(r.dispatch.pending(), 1, "at " + String(after) + "s")
        r.run_look()
    assert_equal(apt.calls_made(), 7)
    apt.succeed(Section.empty())
    r.clock.advance(LOOK_SECS)
    _ = r.sink.report()
    r.run_look()
    assert_equal(r.sink.report().look_failed, "")
    apt.fail("the lock was held")
    r.clock.advance(LOOK_SECS - 1)
    _ = r.sink.report()
    assert_equal(r.dispatch.pending(), 0)
    r.clock.advance(1)
    _ = r.sink.report()
    r.run_look()
    r.clock.advance(RETRY_SECS)
    _ = r.sink.report()
    assert_equal(r.dispatch.pending(), 1)


def test_the_retry_counts_from_the_end_of_the_failed_look_and_never_passes_the_hour() raises:
    _after_a_slow_failed_look(200, 500)
    _after_a_slow_failed_look(3500, LOOK_SECS)


def test_look_again_during_a_failed_look_is_not_put_off_by_the_retry() raises:
    var calls = calls_notes()
    var r = simple(ScriptedSet.of(ScriptedCollector.failing("apt", "the lock was held", calls)))
    _ = r.sink.report()
    r.sink.look_again()
    r.run_look()
    _ = r.sink.report()
    assert_equal(r.dispatch.pending(), 1)


def test_the_retry_doubles_from_five_minutes_and_stays_at_the_hour() raises:
    assert_equal(RETRY_SECS, 300)
    assert_equal(retry_secs(0), 300)
    assert_equal(retry_secs(1), 300)
    assert_equal(retry_secs(2), 600)
    assert_equal(retry_secs(3), 1200)
    assert_equal(retry_secs(4), 2400)
    assert_equal(retry_secs(5), LOOK_SECS)
    assert_equal(retry_secs(6), LOOK_SECS)
    assert_equal(retry_secs(64), LOOK_SECS)
    assert_equal(retry_secs(UInt32.max), LOOK_SECS)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
