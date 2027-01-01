# =============================================================================
# test_readiness_restart_never.mojo -- the readiness restart over a coordinator answering a host's heartbeats every 15 seconds.
# =============================================================================
#
# The port of the rig tests of crates/hostkeeper-coordinator/src/readiness_restart_tests.rs that need the fleet package alone,
# the hosts that are never restarted: a host heartbeats on the manual clock (`tell` of testing_calls repeats its last heartbeat
# every 15 seconds, so that no silence ends a window the test means to keep open) and the order of the reply is read. The
# decision itself, its audit and its queue are test_readiness_restart.mojo's, and the tracker's windows
# test_readiness_tracker.mojo's. Ported here: a_manifest_without_readiness_is_never_restarted (without its check of the audit and
# its heartbeats of `db`, a service the coordinator holds no desired version of),
# a_daemon_that_cannot_take_a_restart_is_never_sent_one and a_held_service_is_not_restarted.
# The tests of the same Rust file not ported are listed in the header of test_readiness_restart_rig.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.testing import WEB
from hostkeeper_coordinator_fleet.testing_calls import PERIOD, hold_host, installer, json_at, tell, unhold_host
from hostkeeper_coordinator_fleet.testing_readiness import AFTER, START, desired, one, readiness, restarts_web, unready

# Proves: a service whose manifest has no `readiness` is never restarted.
# Catches: a restart of every unhealthy service.
def test_a_manifest_without_readiness_is_never_restarted() raises:
    """A manifest without readiness is never restarted."""
    var host = desired(String())
    for step in range(3):
        assert_false(Bool(host.unready_at(START + step * AFTER)))
    assert_equal(host.restarted(), 0)


# Proves: a daemon that did not announce `forced-v1` is never ordered a restart, and nor is one that heartbeats over the JSON route,
# which carries no order; the daemon that takes it is ordered it once the window of its own heartbeats is over.
# Catches: an order sent to a daemon that refuses the verb, or queued for a transport that cannot carry it.
def test_a_daemon_that_cannot_take_a_restart_is_never_sent_one() raises:
    """A daemon that cannot take a restart is never sent one."""
    var host = desired(readiness(Optional[Int]()))
    var without = List[String]()
    var all = installer()
    for i in range(len(all)):
        if all[i] != "forced-v1":
            without.append(all[i].copy())
    for step in range(3):
        var told = host.tell(START + step * AFTER, without, one(unready(Optional[String](String("status_non_2xx")))))
        assert_false(Bool(told.order))
    for step in range(3, 5):
        _ = json_at(
            host.rig, host.said, START + step * AFTER, String("d1"), installer(), one(unready(Optional[String](String("status_non_2xx"))))
        )
    assert_equal(host.restarted(), 0)
    # The daemon that takes it is ordered it once the window of its own heartbeats is over.
    assert_false(Bool(host.unready_at(START + 5 * AFTER)))
    assert_true(restarts_web(host.unready_at(START + 6 * AFTER)))


# Proves: an operator's hold of the service on the host pauses the restart, and the first heartbeat after it is lifted starts the window.
# Catches: a restart that undoes an operator's hold of a host.
def test_a_held_service_is_not_restarted() raises:
    """A held service is not restarted."""
    var host = desired(readiness(Optional[Int]()))
    hold_host(host.rig, String(WEB), String("d1"))
    for step in range(3):
        assert_false(Bool(host.unready_at(START + step * AFTER)))
    unhold_host(host.rig, String(WEB), String("d1"))
    assert_false(Bool(host.unready_at(START + 2 * AFTER + PERIOD)))
    assert_false(Bool(host.unready_at(START + 3 * AFTER + PERIOD - 1)))
    assert_true(restarts_web(host.unready_at(START + 3 * AFTER + PERIOD)))
    assert_equal(host.restarted(), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
