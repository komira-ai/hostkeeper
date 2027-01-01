# =============================================================================
# test_group_advance.mojo -- `Rollouts.Advance` once the coordinator holds host groups.
# =============================================================================
#
# The port of `an_advance_enters_the_stage_the_groups_plan_waits_at` of crates/hostkeeper-coordinator/src/group_calls_tests.rs: an
# advance of a group's plan that waits for an operator enters its stage, audited `rollout_advance` naming the group, answers the
# plan of that group and orders the group's hosts at their next heartbeat; a group whose plan does not wait refuses with
# `not_waiting`, as does one with no desired version. The other pause and resume tests of the file are test_group_rollouts.mojo's.
#
# Differences from the Rust: the rig's clock only moves forward, so the quiet start is the coordinator restarted at the clock it
# reads (a coordinator is quiet for 30 seconds after it starts) and the hosts heard again; the group's halt is cleared by the
# change the operator's clear makes to its marks (`seed_halt`), as the Rust's `seed_marks` does.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.hostgroups import PolicyStage, RolloutPolicy
from hostkeeper_proto.operator import UnmarkBadRequest
from hostkeeper_proto.rollouts import AdvanceRequest, AdvanceResponse, RolloutsRefusal, StageAdvance

from hostkeeper_coordinator_fleet.rollouts_calls import RolloutsRefused
from hostkeeper_coordinator_fleet.testing import web_db_services

from hostkeeper_coordinator_groups.group_rollouts import rollout_advance
from hostkeeper_coordinator_groups.operator_holds import unmark_bad
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_farm import halt_web, mark_web_bad
from hostkeeper_coordinator_groups.testing_host_groups import NONE, SELF, World, empty_policy, packages_of

comptime _R = RolloutsRefusal


def _on(*specs: String) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    for spec in specs:
        var at = String(spec).find("@").or_else(-1)
        out.append((String(String(spec)[byte = 0:at]), String(String(spec)[byte = at + 1 :])))
    return out^


def _advance(mut world: World, service: String, host_group: String) raises RolloutsRefused -> AdvanceResponse:
    return rollout_advance(
        world.rig.c, world.seams, caller(), AdvanceRequest(service.copy(), String("looks fine"), host_group.copy())
    )


def _advance_refusal(mut world: World, service: String, host_group: String) -> Int:
    try:
        _ = _advance(world, service, host_group)
    except why:
        return why.refusal.value
    return NONE


def _manual() -> RolloutPolicy:
    """A policy of one stage of every host, entered by an operator, with up to five hosts updating."""
    var policy = empty_policy()
    policy.max_updating = Optional[UInt32](5)
    var stages = List[PolicyStage]()
    stages.append(PolicyStage(UInt32(100), StageAdvance(StageAdvance.STAGE_ADVANCE_MANUAL)))
    policy.stages = stages^
    return policy^


# Proves: an advance of a group's plan that waits for an operator enters its stage, audited `rollout_advance` naming the group,
# answers the plan of that group, and orders the group's hosts at their next heartbeat; a version marked bad, a halted group and a
# coordinator within its quiet start each refuse with `not_waiting` and change nothing; a store that cannot be written refuses with
# `store_failed` and changes nothing; a group whose plan does not wait refuses with `not_waiting`, and one with no desired version
# with `no_desired`.
# Catches: an advance that enters the stage of the package alone, so that no group moves.
def test_an_advance_enters_the_stage_the_groups_plan_waits_at() raises:
    """An advance enters the stage the group's plan waits at."""
    var world = World()
    world.rig.c.core.services = web_db_services()
    _ = world.put_with("alpha", packages_of(SELF, "web"), Optional[RolloutPolicy](_manual()))
    _ = world.put("beta", packages_of(SELF, "db"))
    world.host("a1", "alpha")
    world.deploy("alpha", "web", "1.0", 1)
    assert_equal(world.told("a1", _on("web@1.0")), "")
    world.deploy("alpha", "web", "2.0", 2)
    assert_equal(world.told("a1", _on("web@1.0")), "")
    assert_equal(_advance_refusal(world, "db", "beta"), _R.ROLLOUTS_REFUSAL_NO_DESIRED)

    world.rig.restart()
    assert_equal(world.told("a1", _on("web@1.0")), "")
    assert_equal(_advance_refusal(world, "web", ""), _R.ROLLOUTS_REFUSAL_NOT_WAITING)
    world.rig.at(2031)

    mark_web_bad(world, "2.0", "broken")
    assert_equal(_advance_refusal(world, "web", ""), _R.ROLLOUTS_REFUSAL_NOT_WAITING)
    _ = unmark_bad(world.rig.c, world.seams, caller(), UnmarkBadRequest(String("web"), String("2.0"), String("fine")))
    halt_web(world, "a bad disk")
    assert_equal(_advance_refusal(world, "web", ""), _R.ROLLOUTS_REFUSAL_NOT_WAITING)
    world.seed_halt("alpha", "web", "2.0", False)
    var before = world.state()
    world.rig.fake.fail()
    assert_equal(_advance_refusal(world, "web", ""), _R.ROLLOUTS_REFUSAL_STORE_FAILED)
    world.rig.fake.heal()
    assert_true(world.state().same(before))

    var done = _advance(world, "web", "")

    var entry = done.entry.value().copy()
    assert_equal(entry.action, "rollout_advance")
    assert_equal(entry.host_group.value(), "alpha")
    assert_equal(done.plan.value().host_group, "alpha")
    assert_equal(world.told("a1", _on("web@1.0")), "update web")
    assert_equal(_advance_refusal(world, "web", "alpha"), _R.ROLLOUTS_REFUSAL_NOT_WAITING)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
