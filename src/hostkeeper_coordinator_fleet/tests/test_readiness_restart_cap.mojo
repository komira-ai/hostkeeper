# =============================================================================
# test_readiness_restart_cap.mojo -- the readiness restart over a coordinator answering a host's heartbeats every 15 seconds.
# =============================================================================
#
# The port of the rig tests of crates/hostkeeper-coordinator/src/readiness_restart_tests.rs that need the fleet package alone,
# the cap an hour: a host heartbeats on the manual clock (`tell` of testing_calls repeats its last heartbeat every 15 seconds, so that no
# silence ends a window the test means to keep open) and the order of the reply is read. The decision itself, its audit and its
# queue are test_readiness_restart.mojo's, and the tracker's windows test_readiness_tracker.mojo's. Ported here: the_restarts_of_an_hour_are_capped_and_the_cap_said_once.
# The tests of the same Rust file not ported are listed in the header of test_readiness_restart_rig.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.testing_calls import entries
from hostkeeper_coordinator_fleet.testing_readiness import AFTER, START, desired, one, readiness, restarts_web, unready

# Proves: with at most 2 restarts an hour, the third window of an unready service is not restarted: `readiness_restart_capped` is
# audited once, however many heartbeats follow, no order is sent until an hour after the oldest restart, and then the next restart is
# ordered and numbers itself past the one that aged out.
# Catches: a cap that is not kept, one audited at every heartbeat, or one that never ends.
def test_the_restarts_of_an_hour_are_capped_and_the_cap_said_once() raises:
    """The restarts of an hour are capped and the cap said once."""
    var host = desired(readiness(Optional[Int](2)))
    var first = START + AFTER
    _ = host.unready_at(START)
    assert_true(restarts_web(host.unready_at(first)))
    assert_true(restarts_web(host.unready_at(first + AFTER)))
    assert_false(Bool(host.unready_at(first + 2 * AFTER)))
    assert_false(Bool(host.unready_at(first + 3 * AFTER)))
    assert_false(Bool(host.unready_at(first + 4 * AFTER)))
    var capped = entries(host.rig, String("readiness_restart_capped"))
    assert_equal(len(capped), 1)
    assert_equal(capped[0].by, "coordinator")
    assert_equal(capped[0].node_id.value(), "d1")
    assert_equal(
        capped[0].reason.value(),
        "not ready for 300 s (status_non_2xx): 2 restarts in the last hour already; no more until an hour after the oldest",
    )
    assert_equal(host.restarted(), 2)

    # The first restart ages out an hour after it was ordered, not before.
    assert_false(Bool(host.unready_at(first + 3_599)))
    assert_true(restarts_web(host.unready_at(first + 3_600)))
    var all = entries(host.rig, String("readiness_restart"))
    assert_equal(len(all), 3)
    assert_equal(all[2].reason.value(), "not ready for 3300 s (status_non_2xx): restart 2 of at most 2 in an hour")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
