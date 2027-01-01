# =============================================================================
# test_maintenance_packages.mojo -- packages wait for a host in its turn of a maintenance run, not the reverse
# (docs/design/maintenance-updates.md, section 5.1; service_maintain.mojo over the groups' gate).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/maintenance_packages_tests.rs, each through real heartbeats over `MaintainSeams`, the hosts' turns
# seeded in the store as a run leaves them: a_stage_is_done_without_the_draining_host_which_updates_after_its_turn,
# a_host_down_in_its_turn_holds_no_stage_open, a_host_keeps_the_place_it_took_through_its_turn, min_up_counts_a_host_in_its_turn_as_down,
# a_maintenance_run_takes_no_place_of_the_live_rollouts, only_a_host_in_its_turn_is_left_out_of_the_plan and
# an_uninstall_waits_for_the_hosts_turn (7 of 8).
# Differences: the Rust `plan` (`Releases.Status`: how many hosts the plan counts, whether it finished) has no Mojo counterpart until the
# status service (step H11), so the assertions on it are not ported; each test asserts what the hosts are told instead, which is what the
# plan counts decide. Not ported: a_moving_host_is_not_admitted_during_its_turn (its farm of a host moving between groups is
# hostkeeper_coordinator_groups' `moving` tests', which run over the groups' seams alone, where no turn is settled; the gate `moving`
# itself is proven there).
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.agent_maintenance import MaintenanceReport, MaintenanceStep
from hostkeeper_proto.hostgroups import PolicyStage, RolloutPolicy
from hostkeeper_proto.rollouts import StageAdvance

from hostkeeper_wire import Health, Version

from hostkeeper_coordinator_store.maintenance_runs import Kind, RunHost, Step

from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import runs as beat_runs

from hostkeeper_coordinator_groups.testing_group_farm import assert_why, host_in, stages_of, want
from hostkeeper_coordinator_groups.testing_host_groups import SELF, empty_policy, packages_of

from hostkeeper_coordinator_maintenance.testing_calls import GROUP, MaintRig, UNIX, host_at, run_of
from hostkeeper_coordinator_maintenance.testing_engine import RUN, at_step, beat_with, services_of, updates

comptime _S = MaintenanceStep


def _farm(packages: List[String], hosts: List[String], var policy: RolloutPolicy) raises -> MaintRig:
    """The group `GROUP` listing `packages` under `policy`, its hosts `hosts`, each heard once running every package at 1.0."""
    var rig = MaintRig()
    policy.stages = stages_of(100)
    var listed = packages_of(String(SELF))
    for i in range(len(packages)):
        listed.append(packages[i])
    _ = rig.farm.world.put_with(String(GROUP), listed^, Optional[RolloutPolicy](policy^))
    for i in range(len(hosts)):
        host_in(rig.farm.world, hosts[i], String(GROUP))
        assert_equal(_tell(rig, hosts[i], packages, "1.0"), "nothing")
    return rig^


def _wide(updating: UInt32 = 4, min_up: UInt32 = 0) -> RolloutPolicy:
    var policy = empty_policy()
    policy.max_updating = Optional[UInt32](updating)
    policy.min_up = min_up
    return policy^


def _tell(mut rig: MaintRig, host: String, packages: List[String], at: String) raises -> String:
    """What a heartbeat of `host` that lists `packages` healthy at `at` is told of packages: `update <service>` or `nothing`."""
    var listed = services_of(beat_runs(packages[0], at))
    if len(packages) == 2:
        listed.append(beat_runs(packages[1], at))
    return updates(beat_with(rig, host, listed^, False, Optional[MaintenanceReport]()))


def _turn_done(mut rig: MaintRig, host: String, packages: List[String], at: String) raises -> String:
    """What the heartbeat of `host` that announces `maintenance-v1`, lists `packages` at `at` and reports its turn of `RUN` done is told."""
    var listed = services_of(beat_runs(packages[0], at))
    if len(packages) == 2:
        listed.append(beat_runs(packages[1], at))
    return updates(beat_with(rig, host, listed^, True, Optional[MaintenanceReport](at_step(_S.MAINTENANCE_STEP_DONE))))


def _in_run(mut rig: MaintRig, hosts: List[String], steps: List[Step]) raises:
    """Puts `hosts` in `RUN` of `GROUP`, each at its step, as the run's decisions leave them."""
    var rows = List[RunHost]()
    for i in range(len(hosts)):
        rows.append(host_at(hosts[i], String(GROUP), steps[i], UNIX, _of_linux()))
    var held = rig.runs()
    held.append(run_of(String(RUN), rows^))
    rig.store_runs(held^)


def _of_linux() -> List[Kind]:
    var out = List[Kind]()
    out.append(Kind.LINUX)
    return out^


def _names(*items: String) -> List[String]:
    var out = List[String]()
    for n in items:
        out.append(String(n))
    return out^


def _steps(*items: Step) -> List[Step]:
    var out = List[Step]()
    for n in items:
        out.append(n.copy())
    return out^


def _web() -> List[String]:
    return _names("web")


# Proves: a stage of four hosts, one of them draining in its turn, is done once the other three run the desired version, and the fourth is
# told `busy_elsewhere` during its turn and ordered the update at the heartbeat that reports its turn done; once it runs the version it
# is told nothing more.
# Catches: a stage that waits for a draining host, which holds the package's rollout open for as long as the drain takes.
def test_a_stage_is_done_without_the_draining_host_which_updates_after_its_turn() raises:
    var rig = _farm(_web(), _names("a1", "a2", "a3", "a4"), _wide())
    _in_run(rig, _names("a4"), _steps(Step.DRAINING))
    want(rig.farm.world, String(GROUP), "web", "2.0")
    assert_equal(_tell(rig, "a4", _web(), "1.0"), "nothing")
    assert_why(rig.farm.world, "web", "a4", "busy_elsewhere")
    for h in _names("a1", "a2", "a3"):
        assert_equal(_tell(rig, h, _web(), "1.0"), "update web")
    for h in _names("a1", "a2", "a3"):
        assert_equal(_tell(rig, h, _web(), "2.0"), "nothing")
    assert_equal(_turn_done(rig, "a4", _web(), "1.0"), "update web", "its turn is over: it is ordered at once")
    assert_equal(_tell(rig, "a4", _web(), "2.0"), "nothing")


# Proves: a host of the current stage that runs the desired version and went down while it drains in its turn does not hold the stage
# open: with stages of half and every host, the first stage is done, and both hosts of the second stage are ordered at once; the drained
# host, back up at the version after its turn, is told nothing more.
# Catches: a stage that counts a draining host as an update still running, so no later host is ordered until the drain, the reboot and
# the checks are over.
def test_a_host_down_in_its_turn_holds_no_stage_open() raises:
    var policy = _wide()
    var rig = MaintRig()
    policy.stages = stages_of(50, 100)
    _ = rig.farm.world.put_with(String(GROUP), packages_of(String(SELF), "web"), Optional[RolloutPolicy](policy^))
    var hosts = _names("a1", "a2", "a3", "a4")
    for i in range(4):
        host_in(rig.farm.world, hosts[i], String(GROUP))
        assert_equal(_tell(rig, hosts[i], _web(), "1.0"), "nothing")
    want(rig.farm.world, String(GROUP), "web", "2.0")
    assert_equal(_tell(rig, "a1", _web(), "1.0"), "update web")
    assert_equal(_tell(rig, "a2", _web(), "1.0"), "update web")
    assert_equal(_tell(rig, "a1", _web(), "2.0"), "nothing")
    _in_run(rig, _names("a2"), _steps(Step.DRAINING))
    var down = beat_runs("web", "2.0")
    down.health = Health.UNHEALTHY
    var listed = services_of(down)
    assert_equal(updates(beat_with(rig, "a2", listed^, False, Optional[MaintenanceReport]())), "nothing")
    assert_equal(_tell(rig, "a3", _web(), "1.0"), "update web")
    assert_equal(_tell(rig, "a4", _web(), "1.0"), "update web")
    assert_equal(_turn_done(rig, "a2", _web(), "2.0"), "nothing")


# Proves: a host that took its place in a stage keeps it through its turn: with a first stage of one host and a second an operator enters,
# the host done in the first stage starts its turn and the next host is still told `advance_wait`, not ordered in its place.
# Catches: a done host left out of its stage when its turn starts, which frees its place and orders a second host past the operator's
# Advance.
def test_a_host_keeps_the_place_it_took_through_its_turn() raises:
    var policy = _wide()
    var rig = MaintRig()
    var stages = List[PolicyStage]()
    stages.append(PolicyStage(25, StageAdvance(StageAdvance.STAGE_ADVANCE_AUTO)))
    stages.append(PolicyStage(100, StageAdvance(StageAdvance.STAGE_ADVANCE_MANUAL)))
    policy.stages = stages^
    _ = rig.farm.world.put_with(String(GROUP), packages_of(String(SELF), "web"), Optional[RolloutPolicy](policy^))
    var hosts = _names("a1", "a2", "a3", "a4")
    for i in range(4):
        host_in(rig.farm.world, hosts[i], String(GROUP))
        assert_equal(_tell(rig, hosts[i], _web(), "1.0"), "nothing")
    want(rig.farm.world, String(GROUP), "web", "2.0")
    assert_equal(_tell(rig, "a1", _web(), "1.0"), "update web")
    assert_equal(_tell(rig, "a1", _web(), "2.0"), "nothing")
    assert_why(rig.farm.world, "web", "a2", "advance_wait")
    _in_run(rig, _names("a1"), _steps(Step.DRAINING))
    assert_equal(_tell(rig, "a2", _web(), "1.0"), "nothing")
    assert_why(rig.farm.world, "web", "a2", "advance_wait")


# Proves: `min_up` counts a host in its turn as down, though it still reports the package healthy: of four hosts that must keep two up,
# one draining, the first is ordered and the second is told `below_min_up`; once the first runs the version again, the second is
# ordered; and the drained host, its turn over, is ordered under the same count.
# Catches: a draining host counted as serving, which lets a package update take the last hosts of the group that serve.
def test_min_up_counts_a_host_in_its_turn_as_down() raises:
    var rig = _farm(_web(), _names("a1", "a2", "a3", "a4"), _wide(4, 2))
    _in_run(rig, _names("a4"), _steps(Step.DRAINING))
    want(rig.farm.world, String(GROUP), "web", "2.0")
    assert_equal(_tell(rig, "a4", _web(), "1.0"), "nothing")
    assert_equal(_tell(rig, "a1", _web(), "1.0"), "update web")
    assert_equal(_tell(rig, "a2", _web(), "1.0"), "nothing")
    assert_why(rig.farm.world, "web", "a2", "below_min_up")
    assert_equal(_tell(rig, "a1", _web(), "2.0"), "nothing")
    assert_equal(_tell(rig, "a2", _web(), "1.0"), "update web")
    assert_equal(_turn_done(rig, "a4", _web(), "1.0"), "update web", "a1 and a3 up: the fourth may go")


# Proves: with `--live-rollouts 1`, a package rollout starts while a host of the group drains in its turn: the first package's plan has
# rolled every host but the draining one, so it takes no place, and the second package is ordered; the drained host, its turn over, is
# ordered the first package.
# Catches: a run counted as a live rollout, or a plan held under way by a draining host, which keeps every other package of the cluster
# waiting `rollout_elsewhere` for the whole drain.
def test_a_maintenance_run_takes_no_place_of_the_live_rollouts() raises:
    var both = _names("web", "db")
    var rig = _farm(both, _names("a1", "a2"), _wide())
    rig.farm.world.flag(1)
    _in_run(rig, _names("a2"), _steps(Step.DRAINING))
    want(rig.farm.world, String(GROUP), "web", "2.0")
    want(rig.farm.world, String(GROUP), "db", "2.0")
    assert_equal(_tell(rig, "a1", both, "1.0"), "update web")
    var listed = services_of(beat_runs("web", "2.0"))
    listed.append(beat_runs("db", "1.0"))
    assert_equal(updates(beat_with(rig, "a1", listed^, False, Optional[MaintenanceReport]())), "update db", "web has rolled every host but the draining one")
    assert_equal(_turn_done(rig, "a2", both, "1.0"), "update web")


# Proves: only a host in its turn is left out: a host that waits in a run (not yet started) and a host whose turn is done are ordered the
# update, while a host whose turn halted (cordoned until an operator puts it back) is told `busy_elsewhere`.
# Catches: a host left out of its plans for as long as a run lists it, or a halted host's update ordered while it is still cordoned.
def test_only_a_host_in_its_turn_is_left_out_of_the_plan() raises:
    var rig = _farm(_web(), _names("a1", "a2", "a3", "a4"), _wide())
    _in_run(rig, _names("a1", "a2", "a3"), _steps(Step.WAITING, Step.DONE, Step.HALTED))
    want(rig.farm.world, String(GROUP), "web", "2.0")
    assert_equal(_tell(rig, "a1", _web(), "1.0"), "update web")
    assert_equal(_tell(rig, "a2", _web(), "1.0"), "update web")
    assert_equal(_tell(rig, "a3", _web(), "1.0"), "nothing")
    assert_why(rig.farm.world, "web", "a3", "busy_elsewhere")
    assert_equal(_tell(rig, "a4", _web(), "1.0"), "update web")


# Proves: an uninstall of a package the group took out waits for the host's turn as an update does: the host in its turn is told
# `busy_elsewhere`, the other host is ordered the uninstall, and the first is ordered it at the heartbeat that reports its turn done.
# Catches: a package taken off a host while it drains or reboots for maintenance.
def test_an_uninstall_waits_for_the_hosts_turn() raises:
    var rig = _farm(_names("cfg"), _names("a1", "a2"), _wide(2))
    _in_run(rig, _names("a1"), _steps(Step.DRAINING))
    _ = rig.farm.world.put_with(String(GROUP), packages_of(String(SELF)), Optional[RolloutPolicy](_wide(2)), Optional[UInt64](1))
    assert_why(rig.farm.world, "cfg", "a1", "busy_elsewhere")
    var kept = services_of(beat_runs("cfg", "1.0"))
    assert_equal(updates(beat_with(rig, "a2", kept^, False, Optional[MaintenanceReport]())), "uninstall cfg")
    var listed = services_of(beat_runs("cfg", "1.0"))
    assert_equal(updates(beat_with(rig, "a1", listed^, True, Optional[MaintenanceReport](at_step(_S.MAINTENANCE_STEP_DONE)))), "uninstall cfg")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
