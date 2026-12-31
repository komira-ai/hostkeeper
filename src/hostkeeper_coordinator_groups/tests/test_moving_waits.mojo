# =============================================================================
# test_moving_waits.mojo -- a host that moves waits while a plan of its new group does not let it in.
# =============================================================================
#
# Ports `a_moving_host_waits_while_a_plan_it_needs_is_paused_halted_bad_or_full` and
# `a_moving_host_waits_for_a_free_place_in_the_stage_of_a_plan` of crates/hostkeeper-coordinator/src/moving_tests.rs. The check
# that the host is shown `moving` in the status (`farm.why`) is the status's, a later step (H11); here the host is held back as
# `moving` in the fleet and is told nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.hostgroups import PolicyStage, RolloutPolicy
from hostkeeper_proto.rollouts import StageAdvance

from hostkeeper_coordinator_groups.testing_host_groups import World, empty_policy


def _stages(*percents: Int) -> List[PolicyStage]:
    var out = List[PolicyStage]()
    for percent in percents:
        out.append(PolicyStage(UInt32(percent), StageAdvance(StageAdvance.STAGE_ADVANCE_AUTO)))
    return out^


def _wide() -> RolloutPolicy:
    var policy = empty_policy()
    policy.max_updating = Optional[UInt32](5)
    policy.live_rollouts = Optional[UInt32](4)
    policy.stages = _stages(100)
    return policy^


def _on(*specs: String) -> List[Tuple[String, String]]:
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


def _farm(new_policy: RolloutPolicy) raises -> World:
    """The group `old`, which lists `oldsvc` and then its config `oldcfg`, and the group `new` with the policy `new_policy`, which
    lists `svc` and then its config `cfg`; the host `m1`, in `old`, runs its two packages and has been heard so."""
    var world = World()
    _ = world.put_with("old", _packages("hostkeeper", "oldsvc", "oldcfg"), Optional[RolloutPolicy](_wide()))
    _ = world.put_with("new", _packages("hostkeeper", "svc", "cfg"), Optional[RolloutPolicy](new_policy.copy()))
    return world^


# Proves: a host is ordered nothing and is held as moving while a plan of the new group it needs is paused, halted, or at a
# version marked bad, and is admitted, and uninstalls, at the heartbeat after the plan lets it in.
# Catches: a host half moved while the plan of its new package waits.
def test_a_moving_host_waits_while_a_plan_it_needs_is_paused_halted_bad_or_full() raises:
    var world = _farm(_wide())
    world.host("m1", "old")
    world.deploy("", "svc", "2.0", 1)
    world.deploy("", "cfg", "2.0", 2)
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "")
    _ = world.move_to("m1", "new")

    world.seed_pause("new", "svc", True)
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "")
    assert_true(world.moving("m1"))
    world.seed_pause("new", "svc", False)

    world.seed_halt("new", "cfg", "2.0", True)
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "")
    assert_true(world.moving("m1"))
    world.seed_halt("new", "cfg", "2.0", False)

    world.seed_bad("svc", "2.0", True)
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "")
    assert_true(world.moving("m1"))
    world.seed_bad("svc", "2.0", False)

    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "uninstall oldcfg")


# Proves: a plan whose current stage is full admits no moving host: with a stage of one host that another host of the group already
# started, the moving host is told nothing and is held as moving; once that host is done the stage after it is entered and has a
# place, and the moving host is admitted and uninstalls.
# Catches: a moving host that takes a place no stage has, or one that waits for a stage that is open.
def test_a_moving_host_waits_for_a_free_place_in_the_stage_of_a_plan() raises:
    var policy = _wide()
    policy.stages = _stages(25, 100)
    var world = _farm(policy)
    world.flag(4)
    for host in _packages("n1", "n2", "n3"):
        world.host(host, "new")
    world.host("m1", "old")
    var base = _on("svc@1.0", "cfg@1.0")
    for host in _packages("n1", "n2", "n3"):
        assert_equal(world.told(host, base.copy()), "")
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "")
    world.deploy("", "svc", "2.0", 1)
    world.deploy("", "cfg", "2.0", 2)
    _ = world.move_to("m1", "new")

    assert_equal(world.told("n1", base.copy()), "update svc")
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "")
    assert_true(world.moving("m1"))

    assert_equal(world.told("n1", _on("svc@2.0", "cfg@1.0")), "update cfg")
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "")
    assert_true(world.moving("m1"))
    assert_equal(world.told("n1", _on("svc@2.0", "cfg@2.0")), "")
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "uninstall oldcfg")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
