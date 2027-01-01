# =============================================================================
# test_failed_hosts_plan.mojo -- a group's `failed_hosts` and the ceiling of failures, over hosts that fail an update.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/failed_hosts_tests.rs that drive a coordinator holding groups through the heartbeats
# of enrolled hosts: a_failed_host_counts_as_done_failed_and_the_rest_of_the_group_is_ordered, under_stop_a_failed_host_holds_its_stage,
# failed_hosts_that_reach_the_ceiling_stop_the_plan, failures_the_host_can_clear_count_for_no_ceiling and
# a_ceiling_counts_only_the_failures_the_host_cannot_clear. The plan of a group is read through `group_plan`, which the status
# of a later step (H11) reads too.
#
# Not ported: the alert `Alerts.List` answers for the failed host in the first test (the step that raises the alerts, H12). The
# tests of the file that run over no coordinator are hostkeeper_decide's (the reasons a failure clears by itself, the streak of a
# deferral, the schedule of the retry) or the fleet package's test_failure_runs.mojo (the run of failures); the
# rest of the file is test_failed_hosts_slots.mojo's, test_failed_hosts_retry.mojo's,
# test_failed_hosts_backoff.mojo's and test_failed_hosts_deferral.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.hostgroups import FailThreshold, FailedHosts, RolloutPolicy
from hostkeeper_proto.rollouts import PlanWait

from hostkeeper_coordinator_groups.testing_failed_hosts import (
    busy,
    db_told,
    hosts_of,
    invalid,
    plan_waiting,
    rolls,
    six,
    slot_continue,
    told,
    told_failed,
    two_groups,
    web_failed,
)
from hostkeeper_coordinator_groups.testing_group_farm import stages_of, why_in_groups


def _two_stages(stop: Bool) -> RolloutPolicy:
    var policy = slot_continue()
    policy.stages = stages_of(50, 100)
    if stop:
        policy.failed_hosts = FailedHosts(FailedHosts.FAILED_HOSTS_STOP)
    return policy^


def _stops_at(hosts: List[String], ceiling: Int, var policy: RolloutPolicy) raises:
    """Has `hosts` of the group `build`, one updating at a time, fail `web` 2.0 one after the other up to `ceiling`: each failure
    below it lets the next host be ordered, and the one that reaches it leaves every host not yet ordered `stage_failed`, the plan
    `failed_host`, and `db` free to roll."""
    var world = two_groups(hosts, policy^)
    for i in range(ceiling):
        assert_equal(told(world, hosts[i], "1.0"), "update web 2.0", String(hosts[i], " is ordered after ", i, " failures"))
        assert_equal(why_in_groups(world, "db", "t1"), "rollout_elsewhere")
        assert_equal(told_failed(world, hosts[i], web_failed(invalid())), "nothing")
    for i in range(ceiling, len(hosts)):
        assert_equal(told(world, hosts[i], "1.0"), "nothing", hosts[i])
        assert_equal(why_in_groups(world, "web", hosts[i]), "stage_failed", hosts[i])
    assert_equal(plan_waiting(world, "build", "web"), PlanWait.PLAN_WAIT_FAILED_HOST)
    assert_equal(db_told(world), "update db 2.0")


# Proves the example of `docs/operations/rollout-plans.md` ("Example: one host fails, under `continue`"): in a group of six with
# `stages = [50, 100]` and `max_updating = 1`, under the default `failed_hosts`, the first host fails `manifest_invalid` and stays
# at 1.0 (`failed_here`); the stage counts it as done, failed, so the other two hosts of the first stage are ordered one at a time,
# then the three of the second stage. While `web` has a host to order it is the one live rollout, and `db` of another group, set
# after it, waits `rollout_elsewhere`; once `web` has none left, `db` is ordered and `web`'s plan says `nothing_to_order`,
# waiting on no service.
# Catches: a failed host that holds its stage (the others `stage_failed`) when its group named no `failed_hosts`, which left the
# rest of the group on the old version until an operator acted.
def test_a_failed_host_counts_as_done_failed_and_the_rest_of_the_group_is_ordered() raises:
    """A failed host counts as done, failed, and the rest of the group is ordered."""
    var world = two_groups(six(), _two_stages(False))
    assert_equal(told(world, "b1", "1.0"), "update web 2.0")
    assert_equal(told_failed(world, "b1", web_failed(invalid())), "nothing")
    assert_equal(why_in_groups(world, "web", "b1"), "failed_here")
    rolls(world, "b2")
    assert_equal(why_in_groups(world, "db", "t1"), "rollout_elsewhere")
    rolls(world, "b3")
    for host in ["b4", "b5", "b6"]:
        rolls(world, String(host))
    assert_equal(db_told(world), "update db 2.0")
    assert_equal(plan_waiting(world, "build", "web"), PlanWait.PLAN_WAIT_NOTHING_TO_ORDER)


# Proves: the same group with `failed_hosts = FAILED_HOSTS_STOP` stops where it did before the key: once the first stage's other
# two hosts are done, the failed host holds it, the next host waits `stage_failed`, the plan waits `failed_host` and takes no
# place, and `db` is ordered.
# Catches: `stop` read as `continue`, or a stopped plan that holds another group's rollout.
def test_under_stop_a_failed_host_holds_its_stage() raises:
    """Under `stop` a failed host holds its stage."""
    var world = two_groups(six(), _two_stages(True))
    assert_equal(told(world, "b1", "1.0"), "update web 2.0")
    assert_equal(told_failed(world, "b1", web_failed(invalid())), "nothing")
    rolls(world, "b2")
    rolls(world, "b3")
    assert_equal(told(world, "b4", "1.0"), "nothing")
    assert_equal(why_in_groups(world, "web", "b4"), "stage_failed")
    assert_equal(plan_waiting(world, "build", "web"), PlanWait.PLAN_WAIT_FAILED_HOST)
    assert_equal(db_told(world), "update db 2.0")


# Proves the worked examples of the ceiling (`docs/operations/rollout-plans.md`, A failed host): under `continue`,
# `rollback_after_failed` at its default (25 percent, at least 2 hosts) stops a plan of six hosts at its second failed host and one
# of four hosts at its second too (25 percent of four is one, under the two); a threshold of 50 percent and 1 host stops six at
# the third. Once it is reached, no host is ordered that was not, and the plan holds no other rollout.
# Catches: a release that fails on every host of a group, one after the other, because the plan went on past any number of
# failures; or a ceiling counted against another number of hosts.
def test_failed_hosts_that_reach_the_ceiling_stop_the_plan() raises:
    """Failed hosts that reach the ceiling stop the plan."""
    _stops_at(six(), 2, slot_continue())
    _stops_at(hosts_of("m1", "m2", "m3", "m4"), 2, slot_continue())
    var half = slot_continue()
    half.rollback_after_failed = Optional[FailThreshold](
        FailThreshold(Optional[UInt32](UInt32(50)), Optional[UInt32](UInt32(1)))
    )
    _stops_at(six(), 3, half^)


# Proves: failures the host can clear by itself count for no ceiling: in a group of six under `continue`, two hosts refused for a
# moment (`busy`) and the next is ordered all the same, though two failures of another reason would stop the plan.
# Catches: a plan stopped by hosts that were busy for a moment, which the coordinator orders again by itself and which say nothing
# of the release.
def test_failures_the_host_can_clear_count_for_no_ceiling() raises:
    """Failures the host can clear count for no ceiling."""
    var world = two_groups(six(), slot_continue())
    for host in ["b1", "b2"]:
        assert_equal(told(world, String(host), "1.0"), "update web 2.0")
        assert_equal(told_failed(world, String(host), web_failed(busy())), "nothing")
    assert_equal(told(world, "b3", "1.0"), "update web 2.0")


# Proves: in a group of six under `continue` with `max_updating = 1`, one failure the host can clear by itself (`busy`) and one it
# cannot (`manifest_invalid`) are one failure towards the ceiling of two: the next host is ordered; a second `manifest_invalid`
# reaches it, and the host after waits `stage_failed`.
# Catches: a ceiling that counts the failures the coordinator retries, or none at all.
def test_a_ceiling_counts_only_the_failures_the_host_cannot_clear() raises:
    """A ceiling counts only the failures the host cannot clear."""
    var world = two_groups(six(), slot_continue())
    var hosts = hosts_of("b1", "b2", "b3")
    for i in range(3):
        assert_equal(told(world, hosts[i], "1.0"), "update web 2.0", hosts[i])
        if i == 0:
            assert_equal(told_failed(world, hosts[i], web_failed(busy())), "nothing")
        else:
            assert_equal(told_failed(world, hosts[i], web_failed(invalid())), "nothing")
    assert_equal(told(world, "b4", "1.0"), "nothing")
    assert_equal(why_in_groups(world, "web", "b4"), "stage_failed")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
