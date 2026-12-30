# =============================================================================
# test_force_rollback.mojo -- the update to a version below the one a host runs.
# =============================================================================
#
# The port of the behaviour crates/hostkeeper-coordinator/src/force_rollback_tests.rs asserts of the decision that sends an
# `update` as a `force_rollback` (force_rollback.rs): `below_running` and the announcement of the feature. The refusal of an
# `update` below the version a host runs as no failure of the version (`refused_as_update`) is hostkeeper_decide's and tested in
# its suite (test_host.mojo).
#
# The Rust tests run a coordinator and read the `Order` of a reply (`Order::ForceRollback`, its stages, its holds and its
# bake), which is the orders step's: force_rollback_tests.rs (every test of it) and the force_rollback cases of
# force_tests.rs are deferred to the Core unit, with the typed order.
# =============================================================================

from std.testing import TestSuite, assert_false, assert_true

from hostkeeper_decide.testing import id

from hostkeeper_coordinator_fleet.force_rollback import below_running, rolls_back
from hostkeeper_coordinator_fleet.testing_forces import ForceHost, announce, forcing_state, withdraw


def _farm() -> List[ForceHost]:
    var hosts = List[ForceHost]()
    hosts.append(ForceHost("d1", "daemon", "1.10"))
    hosts.append(ForceHost("d2", "daemon", "", "1.0"))
    return hosts^


# Proves: a version is below the running one by the daemon's order of versions, not by the text (1.9 is below 1.10), and the
# version running and one above are not; a host that does not run the service, or that the fleet never heard, has none below.
# Catches: a rollback sent as an `update` that the daemon refuses `below_running`, or an update sent as a rollback.
def test_a_version_is_below_the_running_one_by_the_daemons_order() raises:
    """A version is below the running one by the daemon's order."""
    var state = forcing_state(_farm(), "2.0")
    assert_true(below_running(state.fleet, "web", id("d1"), "1.9"))
    assert_true(below_running(state.fleet, "web", id("d1"), "0.1.9"))
    assert_false(below_running(state.fleet, "web", id("d1"), "1.10"))
    assert_false(below_running(state.fleet, "web", id("d1"), "1.11"))
    assert_false(below_running(state.fleet, "web", id("d2"), "0.1"))
    assert_false(below_running(state.fleet, "web", id("nobody"), "0.1"))


# Proves: an update is a rollback only for a daemon that announced `force-rollback-v1`, and is one again once it announces it.
# Catches: a rollback sent to a daemon that does not know the order, which it would refuse for good, and the host left failed.
def test_an_update_is_a_rollback_only_for_a_daemon_that_announced_the_feature() raises:
    """An update is a rollback only for a daemon that announced the feature."""
    var state = forcing_state(_farm(), "2.0")
    assert_true(rolls_back(state.fleet, "web", id("d1"), "1.9"))
    assert_false(rolls_back(state.fleet, "web", id("d1"), "1.11"))
    withdraw(state, "d1", "force-rollback-v1")
    assert_false(rolls_back(state.fleet, "web", id("d1"), "1.9"))
    announce(state, "d1", "force-rollback-v1")
    assert_true(rolls_back(state.fleet, "web", id("d1"), "1.9"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
