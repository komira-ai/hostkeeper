# =============================================================================
# test_moving_held.mojo -- the sequence of a host moved into another group, around the holds, forces and plans of the new group.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/moving_tests.rs that test_moving.mojo left until the operator's calls were in this
# package: an_admitted_host_goes_past_the_plans_gate_and_under_every_other_rule, a_held_pair_is_left_alone_and_does_not_stop_the_move_ending,
# a_running_update_is_not_cut, a_package_staged_but_not_run_is_still_to_install, a_move_does_not_end_while_an_uninstall_is_to_run,
# an_intent_for_a_package_the_host_does_not_list_does_not_hold_the_move, a_host_the_group_forces_takes_no_place_and_waits_for_none,
# a_plan_that_has_rolled_every_other_host_admits_the_host and a_plan_waiting_for_its_first_advance_admits_no_one.
#
# Not ported: an_update_outside_the_counted_services_holds_the_host_only_while_it_moves, which hostkeeper_decide's
# test_fleet_model.mojo holds (it reads the fleet alone). The host's `moving` is whether the fleet holds the host back for its move
# (`World.moving`), the status that shows it being the status's (H11); the gate's reason is read from the gate itself (`assert_why`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import PolicyStage, RolloutPolicy
from hostkeeper_proto.rollouts import StageAdvance

from hostkeeper_wire import Health, ServiceBeat, Version

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.testing import beat_of, runs
from hostkeeper_coordinator_groups.testing_assign import hold_on, scope_host
from hostkeeper_coordinator_groups.testing_group_farm import (
    ask_group,
    assert_why,
    group_with,
    one_stage,
    seed_force_of,
    seed_rollout_entered,
    stages_of,
)
from hostkeeper_coordinator_groups.testing_host_groups import SELF, World, empty_policy, packages_of
from hostkeeper_coordinator_groups.testing_farm import hosts_of


def _wide() -> RolloutPolicy:
    """The wide policy: everything may go at once, in one stage."""
    var policy = empty_policy()
    policy.max_updating = Optional[UInt32](5)
    policy.live_rollouts = Optional[UInt32](4)
    policy.stages = stages_of(100)
    return policy^


def _on(*specs: String) -> List[Tuple[String, String]]:
    """The packages a host runs, each as `name@version`."""
    var out = List[Tuple[String, String]]()
    for spec in specs:
        var at = String(spec).find("@").or_else(-1)
        out.append((String(String(spec)[byte = 0:at]), String(String(spec)[byte = at + 1 :])))
    return out^


def _packages(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


def _farm_of(var new: RolloutPolicy) raises -> World:
    """The group `old`, which lists `oldsvc` and then its config `oldcfg`, and the group `new` with `new`, which lists `svc` and
    then its config `cfg`, both wanted at 2.0; the host `m1` is in `old` and runs its two packages, and has been heard so."""
    var world = World()
    _ = world.put_with("old", _packages("hostkeeper", "oldsvc", "oldcfg"), Optional[RolloutPolicy](_wide()))
    _ = world.put_with("new", _packages("hostkeeper", "svc", "cfg"), Optional[RolloutPolicy](new^))
    world.host("m1", "old")
    world.deploy("", "svc", "2.0", 1)
    world.deploy("", "cfg", "2.0", 2)
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "")
    return world^


def _two_groups(var new: RolloutPolicy, hosts: Bool = True) raises -> World:
    """`old` listing `oldsvc`, `new` listing `svc` under `new`; `n1` in `new` and `m1` in `old`, each heard at 1.0."""
    var world = World()
    _ = world.put_with("old", _packages("hostkeeper", "oldsvc"), Optional[RolloutPolicy](_wide()))
    _ = world.put_with("new", _packages("hostkeeper", "svc"), Optional[RolloutPolicy](new^))
    world.host("n1", "new")
    world.host("m1", "old")
    assert_equal(world.told("n1", _on("svc@1.0")), "")
    assert_equal(world.told("m1", _on("oldsvc@1.0")), "")
    world.deploy("", "svc", "2.0", 1)
    return world^


# Proves: a host admitted by the new group goes past the plan's gate and under every other rule of the pair: with the new group's
# plan full of another host's update (`max_updating` 1) the moving host is still ordered its uninstalls, then the install of `svc`
# although the group's rollout of it is paused, and a pair an operator holds on the host (`cfg`) is left as it is and held.
# Catches: a moved host that waits for the new group's plan, or one that passes a hold of the operator.
def test_an_admitted_host_goes_past_the_plans_gate_and_under_every_other_rule() raises:
    var policy = empty_policy()
    policy.max_updating = Optional[UInt32](1)
    policy.live_rollouts = Optional[UInt32](4)
    policy.stages = stages_of(100)
    var world = _farm_of(policy^)
    world.host("n1", "new")
    assert_equal(world.told("n1", _on("svc@1.0", "cfg@1.0")), "update svc")
    _ = world.move_to("m1", "new")
    hold_on(world, "cfg", scope_host("m1"))

    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "uninstall oldcfg")
    world.seed_pause("new", "svc", True)
    assert_equal(world.told("m1", _on("oldsvc@1.0")), "uninstall oldsvc")
    assert_equal(world.told("m1", List[Tuple[String, String]]()), "install svc")
    assert_equal(world.told("m1", _on("svc@2.0")), "")
    assert_why(world, "cfg", "m1", "held")


# Proves: a pair an operator holds on the host is left as it is, removed or not, and the move goes on around it and ends: a held old
# package stays installed with its intent standing, a held new package is not installed, and the host's record is no longer moving.
# Catches: a move that waits for a held pair for good, or that touches one.
def test_a_held_pair_is_left_alone_and_does_not_stop_the_move_ending() raises:
    var world = _farm_of(_wide())
    _ = world.move_to("m1", "new")
    hold_on(world, "oldcfg", scope_host("m1"))
    hold_on(world, "cfg", scope_host("m1"))

    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "uninstall oldsvc")
    assert_equal(world.told("m1", _on("oldcfg@1.0")), "install svc")
    assert_equal(world.membership("m1"), "new <- old")
    assert_equal(world.told("m1", _on("oldcfg@1.0", "svc@2.0")), "")

    assert_equal(world.membership("m1"), "new")
    var intents = world.intents()
    assert_equal(len(intents), 1)
    assert_equal(intents[0], "oldcfg m1 1")


# Proves: an update running on the host is not cut: while the host reports one of the old group's packages updating it is ordered
# nothing, and the sequence goes on when the update has ended.
# Catches: an uninstall ordered over a running update.
def test_a_running_update_is_not_cut() raises:
    var world = _farm_of(_wide())
    _ = world.move_to("m1", "new")
    var busy = runs(String("oldsvc"), "1.0")
    busy.updating = Optional[Version](version("1.1"))
    var listed = List[ServiceBeat]()
    listed.append(runs(String(SELF), "1.0"))
    listed.append(busy^)
    listed.append(runs(String("oldcfg"), "1.0"))

    assert_equal(world.told_beats("m1", listed^), "")
    assert_why(world, "oldcfg", "m1", "busy_elsewhere")

    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "uninstall oldcfg")


# Proves: a package the host lists but does not run (staged, `absent`) at the wanted version is still to be installed, and the move
# does not end before it is.
# Catches: a staged copy taken for an installed package.
def test_a_package_staged_but_not_run_is_still_to_install() raises:
    var world = _farm_of(_wide())
    _ = world.move_to("m1", "new")
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "uninstall oldcfg")
    assert_equal(world.told("m1", _on("oldsvc@1.0")), "uninstall oldsvc")
    var staged = runs(String("svc"), "2.0")
    staged.health = Health.ABSENT
    var listed = List[ServiceBeat]()
    listed.append(runs(String(SELF), "1.0"))
    listed.append(staged^)

    assert_equal(world.told_beats("m1", listed^), "install svc")
    assert_equal(world.membership("m1"), "new <- old")


# Proves: a move does not end while an uninstall is to run even when every package of the new group is as wanted, and ends when it
# has run.
# Catches: a move ended before the old group's packages are gone.
def test_a_move_does_not_end_while_an_uninstall_is_to_run() raises:
    var world = World()
    _ = world.put_with("old", _packages("hostkeeper", "oldsvc"), Optional[RolloutPolicy](_wide()))
    _ = world.put_with("new", _packages("hostkeeper", "web"), Optional[RolloutPolicy](_wide()))
    world.host("m1", "old")
    world.deploy("", "web", "2.0", 1)
    assert_equal(world.told("m1", _on("oldsvc@1.0", "web@2.0")), "")
    _ = world.move_to("m1", "new")

    assert_equal(world.told("m1", _on("oldsvc@1.0", "web@2.0")), "uninstall oldsvc")
    assert_equal(world.membership("m1"), "new <- old")
    assert_equal(world.told("m1", _on("web@2.0")), "")

    assert_equal(world.membership("m1"), "new")


# Proves: an uninstall intent for a package the host does not list, which an agent that cannot report a package gone never settles,
# does not hold the move: it ends with the intent standing.
# Catches: a move that waits for good on a package that is not on the host.
def test_an_intent_for_a_package_the_host_does_not_list_does_not_hold_the_move() raises:
    var world = _farm_of(_wide())
    _ = world.move_to("m1", "new")
    assert_equal(len(world.intents()), 2)
    var features = List[String]()
    features.append(String("install-v1"))
    var listed = List[ServiceBeat]()
    listed.append(runs(String(SELF), "1.0"))
    var bare = beat_of(features^, listed^)

    assert_false(Bool(ask_group(world, "m1", bare^).order))

    assert_equal(world.membership("m1"), "new")
    assert_equal(len(world.intents()), 2)


# Proves: a host a standing force of the new group orders is no host of that package's plan, so the plan, full of another host's
# update, does not keep it waiting.
# Catches: a forced host kept out by a plan that does not count it.
def test_a_host_the_group_forces_takes_no_place_and_waits_for_none() raises:
    var policy = empty_policy()
    policy.max_updating = Optional[UInt32](5)
    policy.live_rollouts = Optional[UInt32](4)
    policy.stages = stages_of(50, 100)
    var world = _two_groups(policy^)
    _ = world.move_to("m1", "new")
    assert_equal(world.told("n1", _on("svc@1.0")), "update svc")
    assert_equal(world.told("m1", _on("oldsvc@1.0")), "")
    seed_force_of(world, "new", "svc", "2.0", 1, hosts_of("m1"))

    assert_equal(world.told("m1", _on("oldsvc@1.0")), "uninstall oldsvc")


# Proves: a plan that has rolled every other host admits the moving host although the stage after the last it entered waits for an
# operator: its current stage has no free place, and the plan is finished but for the host.
# Catches: a moving host that waits for an Advance on a plan that is done.
def test_a_plan_that_has_rolled_every_other_host_admits_the_host() raises:
    var policy = empty_policy()
    policy.max_updating = Optional[UInt32](5)
    policy.live_rollouts = Optional[UInt32](4)
    var stages = List[PolicyStage]()
    stages.append(PolicyStage(UInt32(50), StageAdvance(StageAdvance.STAGE_ADVANCE_AUTO)))
    stages.append(PolicyStage(UInt32(100), StageAdvance(StageAdvance.STAGE_ADVANCE_MANUAL)))
    policy.stages = stages^
    var world = _two_groups(policy^)
    assert_equal(world.told("n1", _on("svc@1.0")), "update svc")
    assert_equal(world.told("n1", _on("svc@2.0")), "")
    _ = world.move_to("m1", "new")

    assert_equal(world.told("m1", _on("oldsvc@1.0")), "uninstall oldsvc")


# Proves: a plan whose first stage waits for an operator's Advance and has rolled no host has no place for the moving host, though
# no other host is in it: the host is held back for its move, and is admitted once the stage is entered.
# Catches: an empty plan read as a finished one.
def test_a_plan_waiting_for_its_first_advance_admits_no_one() raises:
    var policy = empty_policy()
    policy.max_updating = Optional[UInt32](5)
    policy.live_rollouts = Optional[UInt32](4)
    var stages = List[PolicyStage]()
    stages.append(PolicyStage(UInt32(100), StageAdvance(StageAdvance.STAGE_ADVANCE_MANUAL)))
    policy.stages = stages^
    var world = _farm_of(policy^)
    _ = world.move_to("m1", "new")

    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "")
    assert_true(world.moving("m1"))
    assert_why(world, "svc", "m1", "moving")

    seed_rollout_entered(world, "new", "svc", "2.0", 1)
    seed_rollout_entered(world, "new", "cfg", "2.0", 1)
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "uninstall oldcfg")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
