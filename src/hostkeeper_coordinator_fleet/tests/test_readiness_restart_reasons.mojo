# =============================================================================
# test_readiness_restart_reasons.mojo -- the readiness restart over a coordinator answering a host's heartbeats every 15 seconds.
# =============================================================================
#
# The port of the rig tests of crates/hostkeeper-coordinator/src/readiness_restart_tests.rs that need the fleet package alone,
# the reasons: a host heartbeats on the manual clock (`tell` of testing_calls repeats its last heartbeat every 15 seconds, so that no
# silence ends a window the test means to keep open) and the order of the reply is read. The decision itself, its audit and its
# queue are test_readiness_restart.mojo's, and the tracker's windows test_readiness_tracker.mojo's. Ported here: other_reasons_are_never_restarted.
# The tests of the same Rust file not ported are listed in the header of test_readiness_restart_rig.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false

from hostkeeper_wire import Health

from hostkeeper_coordinator_fleet.testing_calls import installer, tell
from hostkeeper_coordinator_fleet.testing_readiness import AFTER, START, desired, one, readiness, unready

# Proves: no other health reason is restarted, nor an unhealthy service that gives none: `url_invalid`, `stopped`, `redirect` and a
# missing reason order nothing in any window and audit nothing; nor does a service that gives a reason and is not unhealthy.
# Catches: a restart of a service whose restart cannot help (the URL is wrong, the unit is stopped on purpose).
def test_other_reasons_are_never_restarted() raises:
    """Other reasons are never restarted."""
    var host = desired(readiness(Optional[Int]()))
    var reasons = List[Optional[String]]()
    reasons.append(Optional[String](String("url_invalid")))
    reasons.append(Optional[String](String("stopped")))
    reasons.append(Optional[String](String("redirect")))
    reasons.append(Optional[String]())
    var at = START
    for i in range(len(reasons)):
        for step in range(3):
            assert_false(Bool(host.unready_at(at + step * AFTER, reasons[i].copy())))
        at += 3 * AFTER
    var healthy = unready(Optional[String](String("status_non_2xx")))
    healthy.health = Health.HEALTHY
    var times = List[Int]()
    times.append(at)
    times.append(at + AFTER)
    for i in range(len(times)):
        assert_false(Bool(host.tell(times[i], installer(), one(healthy.copy())).order))
    assert_equal(host.restarted(), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
