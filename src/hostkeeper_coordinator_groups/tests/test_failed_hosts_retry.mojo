# =============================================================================
# test_failed_hosts_retry.mojo -- the retry of a failure the host can clear by itself, in a plan that holds a canary or a stop.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/failed_hosts_tests.rs that drive a coordinator holding groups:
# a_canary_holds_the_plan_only_while_it_is_the_current_stage and
# under_stop_a_failure_the_host_can_clear_holds_its_stage_until_its_retry.
#
# Not ported here: the rest of the file, which is test_failed_hosts_plan.mojo's, test_failed_hosts_slots.mojo's,
# test_failed_hosts_backoff.mojo's and test_failed_hosts_deferral.mojo's, and, for the tests that run over no coordinator,
# hostkeeper_decide's test_failed_hosts.mojo and test_failed_ceiling.mojo and test_failure_runs.mojo of the fleet package. The
# lines of those that read the `failed_update` and `repeated_deferral` alerts are the step that raises the alerts's (H12), and
# are named in their headers.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.hostgroups import Canary, FailedHosts

from hostkeeper_coordinator_groups.testing_failed_hosts import (
    at,
    busy,
    invalid,
    rolls,
    six,
    slot_continue,
    told,
    told_failed,
    two_groups,
    web_failed,
)
from hostkeeper_coordinator_groups.testing_group_farm import stages_of, why_in_groups


# Proves: under `continue` a canary holds the plan only while it is the current stage: a canary host that refused for a moment
# (`busy`) leaves the next host `stage_failed` until it is ordered again by itself after the backoff (300 s), and once the canary
# is done, a host of the next stage that fails `manifest_invalid` leaves the plan going on: the host after it is ordered.
# Catches: a canary that stops nothing under `continue`, or a plan that keeps the canary's stop for every later failure.
def test_a_canary_holds_the_plan_only_while_it_is_the_current_stage() raises:
    """A canary holds the plan only while it is the current stage."""
    var policy = slot_continue()
    policy.canary = Optional[Canary](Canary(UInt32(1)))
    var world = two_groups(six(), policy^)
    at(world, 2010)
    assert_equal(told(world, "b1", "1.0"), "update web 2.0")
    assert_equal(told_failed(world, "b1", web_failed(busy())), "nothing")
    assert_equal(told(world, "b2", "1.0"), "nothing")
    assert_equal(why_in_groups(world, "web", "b2"), "stage_failed")
    at(world, 2309)
    assert_equal(told_failed(world, "b1", web_failed(busy())), "nothing")
    at(world, 2310)
    assert_equal(told_failed(world, "b1", web_failed(busy())), "update web 2.0")
    assert_equal(told(world, "b1", "2.0"), "nothing")
    assert_equal(told(world, "b2", "1.0"), "update web 2.0")
    assert_equal(told_failed(world, "b2", web_failed(invalid())), "nothing")
    assert_equal(told(world, "b3", "1.0"), "update web 2.0")


# Proves: under `stop`, a failure the host can clear by itself holds its stage only until the coordinator orders the host again
# (300 s): then the host rolls, and the next stage is ordered.
# Catches: a retry that runs only under `continue`, leaving a `stop` group held by a moment's refusal until an operator acts.
def test_under_stop_a_failure_the_host_can_clear_holds_its_stage_until_its_retry() raises:
    """Under `stop` a failure the host can clear holds its stage until its retry."""
    var policy = slot_continue()
    policy.stages = stages_of(50, 100)
    policy.failed_hosts = FailedHosts(FailedHosts.FAILED_HOSTS_STOP)
    var world = two_groups(six(), policy^)
    at(world, 2010)
    assert_equal(told(world, "b1", "1.0"), "update web 2.0")
    assert_equal(told_failed(world, "b1", web_failed(busy())), "nothing")
    rolls(world, "b2")
    rolls(world, "b3")
    assert_equal(why_in_groups(world, "web", "b4"), "stage_failed")
    at(world, 2310)
    assert_equal(told_failed(world, "b1", web_failed(busy())), "update web 2.0")
    assert_equal(told(world, "b1", "2.0"), "nothing")
    assert_equal(told(world, "b4", "1.0"), "update web 2.0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
