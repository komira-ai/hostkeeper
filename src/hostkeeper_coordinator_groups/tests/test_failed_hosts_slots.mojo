# =============================================================================
# test_failed_hosts_slots.mojo -- the update slots and the stages a plan that goes on past its failed hosts counts.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/failed_hosts_tests.rs that drive a coordinator holding groups:
# a_failed_host_that_is_not_healthy_holds_no_slot_of_a_plan_that_goes_on,
# under_continue_a_host_that_updates_or_waits_for_its_promotion_holds_its_slot and a_plan_that_entered_no_stage_has_no_stage_done.
#
# Not ported: nothing of these tests. The rest of the file is test_failed_hosts_plan.mojo's, test_failed_hosts_retry.mojo's,
# test_failed_hosts_backoff.mojo's and test_failed_hosts_deferral.mojo's, or of the tests that run over no coordinator.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import FailedHosts, PolicyStage, RolloutPolicy
from hostkeeper_proto.rollouts import StageAdvance
from hostkeeper_wire import ServiceBeat, Version

from hostkeeper_decide.stages import current
from hostkeeper_decide.testing import id, version

from hostkeeper_coordinator_fleet.testing import runs

from hostkeeper_coordinator_groups.testing_failed_hosts import (
    failed_in_place,
    invalid,
    six,
    slot_continue,
    told,
    told_failed,
    two_groups,
    web_failed,
)
from hostkeeper_coordinator_groups.testing_group_farm import why_in_groups
from hostkeeper_coordinator_groups.testing_host_groups import SELF, empty_policy


# Proves: with `max_updating = 1`, a host that failed after its switch and is not healthy holds the one slot under `stop` (the
# next host waits `no_slot`), and none under `continue` (the next host is ordered): the failed host runs nothing.
# Catches: a continuing plan held for good at `max_updating` by a failed host that is not healthy, though nothing of its update
# runs.
def test_a_failed_host_that_is_not_healthy_holds_no_slot_of_a_plan_that_goes_on() raises:
    """A failed host that is not healthy holds no slot of a plan that goes on."""
    for stop in [False, True]:
        var policy = slot_continue()
        if stop:
            policy.failed_hosts = FailedHosts(FailedHosts.FAILED_HOSTS_STOP)
        var world = two_groups(six(), policy^)
        assert_equal(told(world, "b1", "1.0"), "update web 2.0")
        assert_equal(told_failed(world, "b1", failed_in_place()), "nothing")
        if stop:
            assert_equal(told(world, "b2", "1.0"), "nothing")
            assert_equal(why_in_groups(world, "web", "b2"), "no_slot")
        else:
            assert_equal(told(world, "b2", "1.0"), "update web 2.0")


# Proves: under `continue`, with `max_updating = 1`, a host whose update runs, or that waits for its promotion, still holds the one
# slot (the next host waits `no_slot`); once it is up at the version, the next host is ordered. Only a failure alone holds no slot.
# Catches: a plan that goes on past its failed hosts and, with them, stops counting the hosts that are updating, ordering more at
# once than `max_updating`.
def test_under_continue_a_host_that_updates_or_waits_for_its_promotion_holds_its_slot() raises:
    """Under `continue` a host that updates or waits for its promotion holds its slot."""
    var world = two_groups(six(), slot_continue())
    assert_equal(told(world, "b1", "1.0"), "update web 2.0")
    var running = runs(String("web"), "1.0")
    running.updating = Optional[Version](version("2.0"))
    var beats = List[ServiceBeat]()
    beats.append(runs(String(SELF), "1.0"))
    beats.append(running^)
    assert_equal(told_failed(world, "b1", beats^), "nothing")
    assert_equal(told(world, "b2", "1.0"), "nothing")
    assert_equal(why_in_groups(world, "web", "b2"), "no_slot")
    var promoting = runs(String("web"), "2.0")
    promoting.promotion_pending = True
    var waiting = List[ServiceBeat]()
    waiting.append(runs(String(SELF), "1.0"))
    waiting.append(promoting^)
    assert_equal(told_failed(world, "b1", waiting^), "nothing")
    assert_equal(told(world, "b2", "1.0"), "nothing")
    assert_equal(why_in_groups(world, "web", "b2"), "no_slot")
    assert_equal(told(world, "b1", "2.0"), "nothing")
    assert_equal(told(world, "b2", "1.0"), "update web 2.0")


# Proves: a plan whose first stage waits for an operator's Advance has entered no stage, so no stage of it is done, though one of
# its hosts failed and the group goes on past failed hosts: the failure counts towards a stage only once the plan is in one.
# Catches: a failed host that counts as a done stage before any stage was entered, which would let the plan enter its second stage
# without the operator's Advance of the first.
def test_a_plan_that_entered_no_stage_has_no_stage_done() raises:
    """A plan that entered no stage has no stage done."""
    var policy = empty_policy()
    var stages = List[PolicyStage]()
    stages.append(PolicyStage(UInt32(50), StageAdvance(StageAdvance.STAGE_ADVANCE_MANUAL)))
    stages.append(PolicyStage(UInt32(100), StageAdvance(StageAdvance.STAGE_ADVANCE_AUTO)))
    policy.stages = stages^
    var world = two_groups(six(), policy^)
    assert_equal(told_failed(world, "b1", web_failed(invalid())), "nothing")

    var core_services = world.rig.c.core.services.copy()
    var seams = world.group_seams()
    var basis = seams.basis_of(id("b1"), core_services^, world.rig.c.core.in_group_mode())
    var all = world.rig.c.core.desired_for(basis.services)
    var state = world.rig.c.core.fleet_state()
    var def_ = basis.services.get("web").value().copy()
    var view = current(def_, all.get("web").value().copy(), state.fleet, world.rig.c.core.now())

    assert_equal(view.current, 0)
    assert_equal(view.failed(), 1)
    assert_false(view.stage_done())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
