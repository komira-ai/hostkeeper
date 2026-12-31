# =============================================================================
# test_moving.mojo -- the sequence of a host moved into another group: the admission by the new group's plans, the uninstalls of the
# old group's packages and the installs and updates of the new group's, and the end of the move.
# =============================================================================
#
# Ports eleven of the tests of crates/hostkeeper-coordinator/src/moving_tests.rs. The tests drive heartbeats of enrolled hosts over
# a transport that carries typed orders and say what the host was told as `verb package` (`World.told`). The two tests of the
# waits for a plan, `a_moving_host_waits_while_a_plan_it_needs_is_paused_halted_bad_or_full` and
# `a_moving_host_waits_for_a_free_place_in_the_stage_of_a_plan`, are in test_moving_waits.mojo. Not ported here, with the
# reason: `an_admitted_host_goes_past_the_plans_gate_and_under_every_other_rule`, `a_held_pair_is_left_alone_and_does_not_stop_the_move_ending`,
# `a_running_update_is_not_cut`, `a_package_staged_but_not_run_is_still_to_install`, `a_move_does_not_end_while_an_uninstall_is_to_run`,
# `an_intent_for_a_package_the_host_does_not_list_does_not_hold_the_move`, `a_host_the_group_forces_takes_no_place_and_waits_for_none`,
# `a_plan_that_has_rolled_every_other_host_admits_the_host`, `a_plan_waiting_for_its_first_advance_admits_no_one` and `an_update_outside_the_counted_services_holds_the_host_only_while_it_moves`:
# they set up pauses, halts, bad versions, holds, forces and plans through the operator's calls of the later rows (their halts, holds, forces
# and rollout calls), which are not yet in this package; `a_failed_write_of_the_end_of_a_move_is_tried_again_at_the_next_heartbeat`
# is ported with the enrollment's failing write (`break_writes`) in place of the Rust records' failing operation number.
# Differences: the reason a host is held (`Why::Gate(Gate::Moving)`) is whether the fleet holds the host back for its move
# (`World.moving`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import PolicyStage, RolloutPolicy
from hostkeeper_proto.rollouts import StageAdvance

from hostkeeper_decide.settings import GroupName as DecideName

from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_wire import HostId

from hostkeeper_coordinator_groups.moving import clear
from hostkeeper_coordinator_groups.testing_host_groups import REASON, World, empty_policy, operator_entry


def _wide() -> RolloutPolicy:
    """The wide policy: everything may go at once, in one stage."""
    var policy = empty_policy()
    policy.max_updating = Optional[UInt32](5)
    policy.live_rollouts = Optional[UInt32](4)
    policy.stages.append(PolicyStage(100, StageAdvance(StageAdvance.STAGE_ADVANCE_AUTO)))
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


def _farm() raises -> World:
    """The group `old`, which lists `oldsvc` and then its config `oldcfg`, and the group `new` with the wide policy, which lists
    `svc` and then its config `cfg`, both wanted at 2.0; the host `m1` is in `old` and runs its two packages, and has been heard
    so."""
    var world = World()
    _ = world.put_with("old", _packages("hostkeeper", "oldsvc", "oldcfg"), Optional[RolloutPolicy](_wide()))
    _ = world.put_with("new", _packages("hostkeeper", "svc", "cfg"), Optional[RolloutPolicy](_wide()))
    world.host("m1", "old")
    world.deploy("", "svc", "2.0", 1)
    world.deploy("", "cfg", "2.0", 2)
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "")
    return world^


def _matched() raises -> World:
    """The groups `old` and `new` both list `web`, wanted at 2.0; the host `m1`, in `old`, is moved into `new`."""
    var world = World()
    _ = world.put_with("old", _packages("hostkeeper", "web"), Optional[RolloutPolicy](_wide()))
    _ = world.put_with("new", _packages("hostkeeper", "web"), Optional[RolloutPolicy](_wide()))
    world.host("m1", "old")
    world.deploy("", "web", "2.0", 1)
    _ = world.move_to("m1", "new")
    return world^


# Proves: a move writes the one audit entry `host_move` for the host and the new group with the reason `from old to new: ...`, and
# the moved host is held back for its move at once, before it is heard.
# Catches: a moved host decided by the plans of the group it joined before it is admitted.
def test_a_move_is_audited_and_the_host_is_moving_from_the_call() raises:
    var world = _farm()
    var audited = len(world.audit())
    var moved = world.move_to("m1", "new")
    assert_equal(moved.from_host_group, "old")
    var after = world.audit_after(audited)
    assert_true(
        after[0]
        == operator_entry(
            UInt64(audited + 1),
            "host_move",
            Optional[String]("new"),
            Optional[String]("m1"),
            "from old to new: " + String(REASON),
        )
    )
    assert_equal(world.membership("m1"), "new <- old")
    assert_true(world.moving("m1"))


# Proves: an admitted host is ordered the uninstalls of the old group's packages first, the one listed last first, then the installs
# of the new group's in the order of its list, and once every package of the group is at its desired version the move ends: the
# host's record names the group and no move, no intent stands, and the fleet holds no move of the host.
# Catches: an install ordered before an uninstall, a config package uninstalled after its service, or a move that never ends.
def test_an_admitted_host_uninstalls_in_reverse_then_installs_in_order_and_the_move_ends() raises:
    var world = _farm()
    _ = world.move_to("m1", "new")
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "uninstall oldcfg")
    assert_equal(world.membership("m1"), "new <- old")
    assert_equal(world.told("m1", _on("oldsvc@1.0")), "uninstall oldsvc")
    assert_equal(world.told("m1", _on()), "install svc")
    assert_equal(world.told("m1", _on("svc@2.0")), "install cfg")
    assert_equal(world.membership("m1"), "new <- old")
    assert_equal(world.told("m1", _on("svc@2.0", "cfg@2.0")), "")
    assert_equal(world.membership("m1"), "new")
    assert_equal(len(world.intents()), 0)
    assert_false(world.rig.c.core.fleet_state().fleet.is_moving(HostId.parse("m1")))


# Proves: a package both groups list is updated to the new group's version, even down: a host at 3.0 of it, with 2.0 wanted, is
# ordered the hooked rollback, after the uninstall of what the new group does not list and before the install of its config.
# Catches: a package both groups list left at the old group's version, or a rollback refused for being a downgrade.
def test_a_package_both_groups_list_is_updated_to_the_new_groups_version_even_down() raises:
    var world = World()
    _ = world.put_with("old", _packages("hostkeeper", "shared", "oldcfg"), Optional[RolloutPolicy](_wide()))
    _ = world.put_with("new", _packages("hostkeeper", "shared", "cfg"), Optional[RolloutPolicy](_wide()))
    world.host("m1", "old")
    world.deploy("new", "shared", "2.0", 1)
    world.deploy("new", "cfg", "2.0", 2)
    assert_equal(world.told("m1", _on("shared@3.0", "oldcfg@1.0")), "")
    _ = world.move_to("m1", "new")
    assert_equal(world.told("m1", _on("shared@3.0", "oldcfg@1.0")), "uninstall oldcfg")
    # 2.0 is below the 3.0 it runs: the hooked rollback.
    assert_equal(world.told("m1", _on("shared@3.0")), "force_rollback shared")
    assert_equal(world.told("m1", _on("shared@2.0")), "install cfg")
    assert_equal(world.told("m1", _on("shared@2.0", "cfg@2.0")), "")
    assert_equal(world.membership("m1"), "new")


# Proves: a host the move leaves in the coordinator's quiet start is ordered nothing and stays moving, and once the quiet start is
# over the same heartbeat is admitted and ordered the first uninstall: a restart makes the admission again.
# Catches: an admission kept across a restart, or a host admitted by a coordinator that has not yet heard the fleet.
def test_a_restart_makes_the_admission_again() raises:
    var world = _farm()
    _ = world.move_to("m1", "new")
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "uninstall oldcfg")
    world.rig.at(2000)
    world.rig.restart()
    world.rig.at(2010)
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "")
    assert_true(world.moving("m1"))
    assert_equal(world.membership("m1"), "new <- old")
    world.rig.at(2100)
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "uninstall oldcfg")


# Proves: a host not heard for a long while stays moving, and its record keeps the move, until it is heard.
# Catches: a move that ends, or a host that stops being held, because the clock went by.
def test_a_silent_host_stays_moving_until_it_is_heard() raises:
    var world = _farm()
    _ = world.move_to("m1", "new")
    world.rig.at(9000)
    assert_equal(world.membership("m1"), "new <- old")
    assert_true(world.moving("m1"))
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "uninstall oldcfg")


# Proves: a second move replaces the target: the host's record names the first group as the one it moves from, the host is held back
# again for the newest group's plans, and it is ordered once those admit it.
# Catches: a second move that keeps the admission to the first group.
def test_a_second_move_starts_again_from_admission_into_the_newest_group() raises:
    var world = _farm()
    _ = world.put_with("third", _packages("hostkeeper", "tsvc"), Optional[RolloutPolicy](_wide()))
    world.deploy("third", "tsvc", "2.0", 3)
    _ = world.move_to("m1", "new")
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "uninstall oldcfg")
    _ = world.move_to("m1", "third")
    assert_equal(world.membership("m1"), "third <- new")
    assert_true(world.moving("m1"))
    assert_equal(world.told("m1", _on("oldsvc@1.0")), "uninstall oldsvc")


# Proves: a host with nothing to change ends its move at its first heartbeat: its record names the group and no move, and the
# fleet holds no move of it.
# Catches: a host that waits for a package it already runs.
def test_a_host_with_nothing_to_change_ends_its_move_at_once() raises:
    var world = _matched()
    assert_equal(world.told("m1", _on("web@2.0")), "")
    assert_equal(world.membership("m1"), "new")
    assert_false(world.rig.c.core.fleet_state().fleet.is_moving(HostId.parse("m1")))


# Proves: a move whose record cannot be written back leaves the move standing, and its end is tried again at the next heartbeat.
# Catches: a move that is dropped in memory while its record still says it is moving, or one never retried.
def test_a_failed_write_of_the_end_of_a_move_is_tried_again_at_the_next_heartbeat() raises:
    var world = _matched()
    world.enrolled.break_writes()
    assert_equal(world.told("m1", _on("web@2.0")), "")
    world.enrolled.mend()
    assert_equal(world.membership("m1"), "new <- old")
    assert_true(world.rig.c.core.fleet_state().fleet.is_moving(HostId.parse("m1")))
    assert_equal(world.told("m1", _on("web@2.0")), "")
    assert_equal(world.membership("m1"), "new")
    assert_false(world.rig.c.core.fleet_state().fleet.is_moving(HostId.parse("m1")))


# Proves: the end of a move clears the record only while the host is in the group the move was into: it leaves another group's
# move alone, and a host with no record is no error.
# Catches: a stale end of a move that overwrites a newer move.
def test_the_end_of_a_move_does_not_overwrite_another_group() raises:
    var world = _matched()
    clear(world.enrolled, HostId.parse("m1"), DecideName(_checked="old"))
    clear(world.enrolled, HostId.parse("nobody"), DecideName(_checked="old"))
    assert_equal(world.membership("m1"), "new <- old")


# Proves: a move puts every record of the host in the new group at once: its node and the records of the packages it was heard
# running are placed under the group it moves into, before the host is heard again.
# Catches: a host whose old records keep it counted in the group it left.
def test_a_move_puts_every_record_of_the_host_in_the_new_group_at_once() raises:
    var world = _farm()
    assert_equal(world.role_of("m1", "oldsvc"), "old")
    assert_equal(world.role_of("m1", "oldcfg"), "old")
    _ = world.move_to("m1", "new")
    var fleet = world.rig.c.core.fleet_state().fleet.copy()
    assert_equal(fleet.node(HostId.parse("m1")).value().role, "new")
    assert_equal(world.role_of("m1", "oldsvc"), "new")
    assert_equal(world.role_of("m1", "oldcfg"), "new")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
