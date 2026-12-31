# =============================================================================
# test_readiness_tracker.mojo -- the windows and counts of the readiness restarts, on explicit times.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/readiness_restart_tracker_tests.rs, all three tests, as `test_<rust_name>`:
# a_window_is_over_after_the_seconds_given_and_the_hour_is_counted, a_reset_keeps_the_restarts_of_the_hour_and_nothing_else and
# a_silence_of_the_host_ends_the_window_and_keeps_the_restarts_of_the_hour. Times are whole seconds.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_decide.testing import id

from hostkeeper_coordinator_fleet.restart_tracker import Due, RestartTracker


def _wait(mut tracker: RestartTracker, host: String, span: Tuple[Int, Int], after: Int, max: Int) raises:
    """Looks at `web` of `host` every 30 seconds after the start of `span` and before its end, as a host that heartbeats does,
    and asserts that none of them finds a restart due."""
    for secs in range(span[0] + 30, span[1], 30):
        assert_equal(tracker.observe(id(host), "web", secs, after, max), Due(Due.WAIT, 0, 0), String("at ", secs))


# Proves: a window is over `after` seconds after the first heartbeat that saw the service unready; a restart starts it again and
# counts toward the hour; with the hour's restarts used up the cap is due once, and a restart is due again once the oldest is an
# hour old.
# Catches: a window or a count that is off by one, or a cap that is due at every heartbeat.
def test_a_window_is_over_after_the_seconds_given_and_the_hour_is_counted() raises:
    """A window is over after the seconds given and the hour is counted."""
    var host = id("d1")
    var tracker = RestartTracker()
    var wait = Due(Due.WAIT, 0, 0)
    assert_equal(tracker.observe(host, "web", 100, 60, 2), wait)
    _wait(tracker, "d1", (100, 159), 60, 2)
    assert_equal(tracker.observe(host, "web", 159, 60, 2), wait)
    assert_equal(tracker.observe(host, "web", 160, 60, 2), Due(Due.RESTART, 60, 1))
    tracker.restarted(host, "web", 160)
    _wait(tracker, "d1", (160, 219), 60, 2)
    assert_equal(tracker.observe(host, "web", 219, 60, 2), wait)
    assert_equal(tracker.observe(host, "web", 220, 60, 2), Due(Due.RESTART, 60, 2))
    tracker.restarted(host, "web", 220)
    _wait(tracker, "d1", (220, 280), 60, 2)
    assert_equal(tracker.observe(host, "web", 280, 60, 2), Due(Due.CAPPED, 60, 0))
    tracker.said_capped(host, "web")
    _wait(tracker, "d1", (280, 340), 60, 2)
    assert_equal(tracker.observe(host, "web", 340, 60, 2), wait)
    _wait(tracker, "d1", (340, 3759), 60, 2)
    assert_equal(tracker.observe(host, "web", 3759, 60, 2), wait)
    assert_equal(tracker.observe(host, "web", 3760, 60, 2), Due(Due.RESTART, 3540, 2))


# Proves: a reset ends the window and the cap said but keeps the restarts of the last hour, drops the entry when none is left, and
# `reset_unlisted` resets exactly the services of the host that its heartbeat does not list.
# Catches: a healthy heartbeat that forgets the restarts the cap counts, or one that leaves a window open.
def test_a_reset_keeps_the_restarts_of_the_hour_and_nothing_else() raises:
    """A reset keeps the restarts of the hour and nothing else."""
    var host = id("d1")
    var other = id("d2")
    var tracker = RestartTracker()
    var wait = Due(Due.WAIT, 0, 0)
    _ = tracker.observe(host, "web", 0, 60, 1)
    tracker.restarted(host, "web", 60)
    tracker.said_capped(host, "web")
    var times = List[Int]()
    times.append(0)
    times.append(40)
    times.append(80)
    for i in range(len(times)):
        _ = tracker.observe(host, "db", times[i], 60, 1)
        _ = tracker.observe(other, "web", times[i], 60, 1)
    var listed = List[String]()
    listed.append("db")
    tracker.reset_unlisted(host, listed, 100)
    # `web` of the host: window and cap said are gone, the restart counts.
    assert_equal(tracker.observe(host, "web", 100, 60, 1), wait)
    assert_equal(tracker.observe(host, "web", 130, 60, 1), wait)
    assert_equal(tracker.observe(host, "web", 160, 60, 1), Due(Due.CAPPED, 60, 0))
    # `db` of the host and `web` of the other host are as they were: windows from 0.
    assert_equal(tracker.observe(host, "db", 100, 60, 1), Due(Due.RESTART, 100, 1))
    assert_equal(tracker.observe(other, "web", 100, 60, 1), Due(Due.RESTART, 100, 1))
    # Reset an hour on: no restart is left, so nothing is kept.
    tracker.reset(host, "web", 4000)
    assert_false(tracker.is_watching(host, "web"))
    assert_equal(tracker.observe(host, "web", 4000, 60, 1), wait)
    tracker.reset(host, "web", 4001)
    tracker.reset(host, "web", 4002)
    assert_false(tracker.is_watching(host, "web"))
    assert_true(tracker.is_watching(host, "db"))


# Proves: a silence of the host of 45 seconds or more between two looks ends the window and the cap said, so the service is
# unready for a whole window from the look after it; a gap of 44 seconds keeps the window; the restarts of the hour are kept
# through a silence.
# Catches: a window that counts through the time a host was silent, or a cap that is forgotten by one.
def test_a_silence_of_the_host_ends_the_window_and_keeps_the_restarts_of_the_hour() raises:
    """A silence of the host ends the window and keeps the restarts of the hour."""
    var host = id("d1")
    var tracker = RestartTracker()
    var wait = Due(Due.WAIT, 0, 0)
    assert_equal(tracker.observe(host, "web", 0, 60, 2), wait)
    assert_equal(tracker.observe(host, "web", 44, 60, 2), wait)
    assert_equal(tracker.observe(host, "web", 88, 60, 2), Due(Due.RESTART, 88, 1))
    tracker.restarted(host, "web", 88)
    # The host is silent from 88 to 133, 45 seconds: the window starts again at 133.
    assert_equal(tracker.observe(host, "web", 133, 60, 2), wait)
    assert_equal(tracker.observe(host, "web", 177, 60, 2), wait)
    assert_equal(tracker.observe(host, "web", 193, 60, 2), Due(Due.RESTART, 60, 2))
    tracker.restarted(host, "web", 193)
    assert_equal(tracker.observe(host, "web", 223, 60, 2), wait)
    assert_equal(tracker.observe(host, "web", 253, 60, 2), Due(Due.CAPPED, 60, 0))
    tracker.said_capped(host, "web")
    assert_equal(tracker.observe(host, "web", 290, 60, 2), wait)
    # A silence ends the cap said too, and the two restarts of the hour still count.
    assert_equal(tracker.observe(host, "web", 400, 60, 2), wait)
    assert_equal(tracker.observe(host, "web", 430, 60, 2), wait)
    assert_equal(tracker.observe(host, "web", 460, 60, 2), Due(Due.CAPPED, 60, 0))


# Proves: what is due prints as the Rust prints it (`Wait`, `Restart { secs: 60, nth: 1 }`, `Capped { secs: 60 }`), and two
# answers are equal exactly when their kind and both numbers are.
# Catches: a failure of a test above that cannot say what it found, or an answer equal to another by its kind alone.
def test_what_is_due_prints_as_the_rust_prints_it_and_is_equal_by_every_field() raises:
    """What is due prints as the Rust prints it and is equal by every field."""
    assert_equal(String(Due(Due.WAIT, 0, 0)), "Wait")
    assert_equal(String(Due(Due.RESTART, 60, 1)), "Restart { secs: 60, nth: 1 }")
    assert_equal(String(Due(Due.CAPPED, 60, 0)), "Capped { secs: 60 }")
    assert_true(Due(Due.RESTART, 60, 1) != Due(Due.RESTART, 60, 2))
    assert_true(Due(Due.RESTART, 60, 1) != Due(Due.CAPPED, 60, 1))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
