# =============================================================================
# test_readiness_restart_rig.mojo -- the readiness restart over a coordinator answering a host's heartbeats every 15 seconds.
# =============================================================================
#
# The port of the rig tests of crates/hostkeeper-coordinator/src/readiness_restart_tests.rs that need the fleet package alone,
# the windows: a host heartbeats on the manual clock (`tell` of testing_calls repeats its last heartbeat every 15 seconds, so that no
# silence ends a window the test means to keep open) and the order of the reply is read. The decision itself, its audit and its
# queue are test_readiness_restart.mojo's, and the tracker's windows test_readiness_tracker.mojo's. Ported here: an_unready_service_is_restarted_once_its_window_is_over_and_again_after_another (without its read of `Releases.Status`), a_heartbeat_in_the_quiet_start_opens_no_window, a_host_that_was_silent_starts_its_window_again, an_unreachable_service_is_restarted and a_healthy_heartbeat_starts_the_window_again.
# The rest of the file is in test_readiness_restart_cap.mojo (the_restarts_of_an_hour_are_capped_and_the_cap_said_once),
# test_readiness_restart_reasons.mojo (other_reasons_are_never_restarted) and test_readiness_restart_never.mojo
# (a_manifest_without_readiness_is_never_restarted, a_daemon_that_cannot_take_a_restart_is_never_sent_one and
# a_held_service_is_not_restarted): one file each, since a test file that runs long is killed under coverage.
#
# Not ported here, and asserted at the decision in test_readiness_restart.mojo instead:
# an_updating_or_halted_service_is_not_restarted, the_agents_own_service_is_not_restarted,
# a_queued_restart_is_dropped_for_a_heartbeat_that_cannot_carry_it, a_restart_that_cannot_be_audited_is_not_ordered,
# a_running_version_with_no_pick_is_not_restarted, a_standing_force_of_an_operator_wins_over_the_restart and
# a_restart_carries_the_generation_issued_and_raises_none. Ported in the groups package's test_group_self_heal.mojo:
# a_group_that_paused_self_healing_is_not_restarted and a_host_a_halt_saw_or_an_excluded_host_is_not_restarted.
# Not ported: a_service_with_an_update_outstanding_is_not_restarted, and
# a_restart_waits_behind_an_abort_and_is_sent_at_the_next_heartbeat (the reply's order queue is orders.mojo's).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_decide.testing import digest

from hostkeeper_coordinator_fleet.testing import WEB, runs
from hostkeeper_coordinator_fleet.testing_calls import entries, installer, tell, beat_at
from hostkeeper_coordinator_fleet.testing_readiness import AFTER, START, desired, one, readiness, restarts_web, unready

# Proves: a service that stays unhealthy with `status_non_2xx` is not ordered anything before the manifest's window is over; at the
# window the reply carries the force of that service at the version it runs, with the entry picked for it, the generation no halt has
# raised and the order id `readiness-restart-<n>` of the audit line, `readiness_restart` by the coordinator naming the host, the service
# and why; the next restart comes only after another window, and numbers itself second.
# Catches: a restart ordered at the first unhealthy beat, one with no audit line, or one ordered at every heartbeat once the window is over.
def test_an_unready_service_is_restarted_once_its_window_is_over_and_again_after_another() raises:
    """An unready service is restarted once its window is over and again after another."""
    var host = desired(readiness(Optional[Int]()))
    assert_false(Bool(host.unready_at(START)))
    assert_false(Bool(host.unready_at(START + AFTER - 1)))
    assert_equal(host.restarted(), 0)

    var order = host.unready_at(START + AFTER)
    var first = entries(host.rig, String("readiness_restart"))
    assert_equal(len(first), 1)
    assert_true(restarts_web(order))
    var o = order.value().copy()
    assert_equal(o.digest, digest(7))
    assert_false(Bool(o.index_digest))
    assert_equal(o.halt_generation, 0)
    assert_equal(o.order_id, String("readiness-restart-", first[0].seq))
    assert_equal(o.order_try, 1)
    assert_true(Bool(o.target))
    assert_equal(first[0].by, "coordinator")
    assert_equal(first[0].service.value(), String(WEB))
    assert_equal(first[0].node_id.value(), "d1")
    assert_equal(first[0].reason.value(), "not ready for 300 s (status_non_2xx): restart 1 of at most 3 in an hour")

    # Sent once, and the window starts again.
    assert_false(Bool(host.unready_at(START + AFTER)))
    assert_false(Bool(host.unready_at(START + 2 * AFTER - 1)))
    assert_true(restarts_web(host.unready_at(START + 2 * AFTER)))
    var all = entries(host.rig, String("readiness_restart"))
    assert_equal(len(all), 2)
    assert_equal(all[1].reason.value(), "not ready for 300 s (status_non_2xx): restart 2 of at most 3 in an hour")


# Proves: a heartbeat in the coordinator's quiet start starts no window, whether or not it shows the service unready: the first
# unready beat after the quiet start opens the window, and the restart comes a whole window later.
# Catches: a restart decided from a fleet the coordinator is still hearing, or a window that opens in the quiet start.
def test_a_heartbeat_in_the_quiet_start_opens_no_window() raises:
    """A heartbeat in the quiet start opens no window."""
    var host = desired(readiness(Optional[Int]()))
    host.rig.restart()
    var first = host.tell(START, installer(), one(runs(String(WEB), String("2.0"))))
    assert_false(Bool(first.order))
    assert_false(Bool(host.unready_at(START + 10)))
    # The first unready heartbeat after the quiet start opens the window.
    assert_false(Bool(host.unready_at(START + 40)))
    assert_false(Bool(host.unready_at(START + 10 + AFTER)))
    assert_equal(host.restarted(), 0)
    assert_true(restarts_web(host.unready_at(START + 40 + AFTER)))


# Proves: a host that was silent for 45 seconds or more and is heard unready again starts its window at that heartbeat: no restart is
# ordered at it however long the window it opened before, and the restart comes a whole window after it; a silence of 44 seconds keeps
# the window.
# Catches: a window held open over a host that went quiet or rebooted, whose service is starting when it is heard again, restarted at once.
def test_a_host_that_was_silent_starts_its_window_again() raises:
    """A host that was silent starts its window again."""
    var host = desired(readiness(Optional[Int]()))
    assert_false(Bool(host.unready_at(START)))
    var silent = beat_at(
        host.rig, host.said, START + 2 * AFTER, String("d1"), installer(), one(unready(Optional[String](String("unreachable"))))
    )
    assert_false(Bool(silent.order))
    assert_equal(host.restarted(), 0)
    assert_false(Bool(host.unready_at(START + 3 * AFTER - 1)))
    assert_true(restarts_web(host.unready_at(START + 3 * AFTER)))

    var brief = desired(readiness(Optional[Int]()))
    assert_false(Bool(brief.unready_at(START)))
    var times = List[Int]()
    times.append(START + 44)
    times.append(START + 88)
    for i in range(len(times)):
        var told = beat_at(
            brief.rig, brief.said, times[i], String("d1"), installer(), one(unready(Optional[String](String("status_non_2xx"))))
        )
        assert_false(Bool(told.order))
    assert_true(restarts_web(brief.unready_at(START + AFTER)))


# Proves: `unreachable` is restarted as `status_non_2xx` is, and the reason of the audit line names it.
# Catches: a restart that reads only one of the two reasons.
def test_an_unreachable_service_is_restarted() raises:
    """An unreachable service is restarted."""
    var host = desired(readiness(Optional[Int]()))
    var unreachable = Optional[String](String("unreachable"))
    assert_false(Bool(host.unready_at(START, unreachable.copy())))
    assert_true(restarts_web(host.unready_at(START + AFTER, unreachable.copy())))
    assert_equal(
        entries(host.rig, String("readiness_restart"))[0].reason.value(),
        "not ready for 300 s (unreachable): restart 1 of at most 3 in an hour",
    )


# Proves: a heartbeat that shows the service healthy ends the window: the service that is unready again is restarted a whole window
# after it was first seen so again, not before.
# Catches: a window that keeps counting through a healthy beat.
def test_a_healthy_heartbeat_starts_the_window_again() raises:
    """A healthy heartbeat starts the window again."""
    var host = desired(readiness(Optional[Int]()))
    _ = host.unready_at(START)
    var healthy = host.tell(START + 200, installer(), one(runs(String(WEB), String("2.0"))))
    assert_false(Bool(healthy.order))
    assert_false(Bool(host.unready_at(START + 250)))
    assert_false(Bool(host.unready_at(START + AFTER)))
    assert_false(Bool(host.unready_at(START + 250 + AFTER - 1)))
    assert_true(restarts_web(host.unready_at(START + 250 + AFTER)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
