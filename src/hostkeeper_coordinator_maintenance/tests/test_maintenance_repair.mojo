# =============================================================================
# test_maintenance_repair.mojo -- a repair run through a host's heartbeats: when its turn starts, what it holds back, and what a cordoned
# host is told of packages (service_maintain.mojo over decide_maintenance.mojo and the groups' gate).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/maintenance_repair_tests.rs (docs/design/host-health-alerts.md, section 6), the repair run
# seeded as the coordinator's cordon stores it, each through real heartbeats over `MaintainSeams`:
# a_repair_turn_starts_past_the_batch_and_serving_count_once_its_daemon_lists_repair,
# a_repair_turn_waits_for_a_package_update_running_on_its_host, a_cordoned_host_holds_no_place_of_its_groups_other_runs,
# a_host_waiting_in_two_runs_is_offered_its_repair_first, a_host_in_another_runs_turn_finishes_it_before_its_repair,
# a_cordoned_host_is_ordered_no_update_until_put_back, a_waiting_repair_turn_cordons_nothing and a_cordoned_host_is_ordered_no_uninstall
# (8 of 15).
# Ported by H9 in the fleet's tests (hostkeeper_coordinator_fleet/tests): a_cordoned_host_holds_no_convergence_of_its_group as
# test_converge_repair.mojo::test_a_host_cordoned_for_repair_is_in_no_count; a_host_put_back_counts_again_until_it_runs_the_version as
# test_a_host_put_back_is_counted_again_until_it_reaches_the_version; a_group_whose_every_host_is_cordoned_is_never_converged as
# test_a_service_every_host_of_which_is_cordoned_is_never_converged (and test_group_converge.mojo::
# test_a_group_every_host_of_which_is_cordoned_is_not_converged); a_waiting_repair_turn_is_counted_in_its_groups_convergence as
# test_bridge.mojo::test_a_repair_run_cordons_a_host_from_its_turn_on.
# Ported earlier by M2/M3: a_repair_run_is_not_cancelled as test_maintenance_calls.mojo::
# test_a_repair_run_is_not_cancelled_and_a_store_that_will_not_begin_is_refused.
# Not ported: a_cordoned_host_missing_a_package_holds_no_convergence and a_wait_does_not_list_a_cordoned_host, whose `Releases.Converge`
# `hosts.missing` and wait listing (`not_yet`) are the releases service's (step H11); their cordon half, that a cordoned host is in no
# count, is the fleet's tests' above.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintainAction, MaintenanceKind, MaintenanceReport, MaintenanceStep
from hostkeeper_proto.hostgroups import RolloutPolicy

from hostkeeper_coordinator_store.maintenance_runs import Kind, Run, RunHost, Step

from hostkeeper_coordinator_fleet.testing import runs as beat_runs

from hostkeeper_coordinator_groups.testing_group_farm import assert_why, group_with as group_listing
from hostkeeper_coordinator_groups.testing_group_farm import host_in, one_stage, stages_of, want
from hostkeeper_coordinator_groups.testing_host_groups import SELF, empty_policy, packages_of

from hostkeeper_wire import Version

from hostkeeper_coordinator_maintenance.testing_calls import (
    GROUP,
    MaintRig,
    UNIX,
    batch_policy,
    host_at,
    of_kinds,
    run_of,
)
from hostkeeper_coordinator_maintenance.testing_engine import (
    ORDER,
    RUN,
    at_step,
    beat_with,
    group_with,
    linux_report,
    maintain_id,
    services_of,
    steps,
    tell,
    updates,
)

comptime REPAIR = "run-1900000000-2"
comptime REPAIR_ORDER = "maintain-run-1900000000-2"
comptime _S = MaintenanceStep


def _repair_of(host: String, step: Step) -> Run:
    """The repair run `REPAIR` of `host` of `GROUP`, its turn at `step`, as the coordinator's cordon stores it."""
    var rows = List[RunHost]()
    rows.append(host_at(host, String(GROUP), step, UNIX, of_kinds(Kind.REPAIR)))
    var run = run_of(String(REPAIR), rows^)
    run.kinds = of_kinds(Kind.REPAIR)
    run.host_ids = List[String]()
    run.host_ids.append(host)
    run.host_group = String()
    run.drain_deadline_secs = Optional[UInt64](0)
    run.take_last_host = True
    run.by = "coordinator"
    return run^


def _linux_run(hosts: List[String], turns: List[Step], batch: Optional[UInt32]) -> Run:
    """The run `RUN` of `GROUP` of the kind `linux`, with `hosts` at their steps and `batch`."""
    var rows = List[RunHost]()
    for i in range(len(hosts)):
        rows.append(host_at(hosts[i], String(GROUP), turns[i], 0, of_kinds(Kind.LINUX)))
    var run = run_of(String(RUN), rows^)
    run.batch = batch
    return run^


def _repairing(var report: MaintenanceReport) -> MaintenanceReport:
    """`report` of a daemon that lists `repair` on demand: one that knows the kind."""
    report.on_demand.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REPAIR))
    return report^


def _repair_step(rig: MaintRig) raises -> Step:
    """The step of the first host of `REPAIR`."""
    var held = rig.runs()
    for r in range(len(held)):
        if held[r].id == REPAIR:
            return held[r].hosts[0].step
    raise Error("the repair run is gone")


def _names(*items: String) -> List[String]:
    var out = List[String]()
    for n in items:
        out.append(String(n))
    return out^


def _one(step: Step) -> List[Step]:
    var out = List[Step]()
    out.append(step)
    return out^


def _cordoned_farm(packages: List[String], step: Step) raises -> MaintRig:
    """The group `GROUP` listing `packages` in a plan of one stage of every host that lets both hosts update at once, its hosts a1 and
    a2 heard running each at 1.0, and a1 cordoned in a repair run at `step`."""
    var rig = MaintRig()
    var policy = empty_policy()
    policy.stages = stages_of(100)
    policy.max_updating = Optional[UInt32](2)
    var listed = packages_of(String(SELF))
    for i in range(len(packages)):
        listed.append(packages[i])
    _ = rig.farm.world.put_with(String(GROUP), listed^, Optional[RolloutPolicy](policy^))
    for h in _names("a1", "a2"):
        host_in(rig.farm.world, h, String(GROUP))
        var web = services_of(beat_runs(packages[0], "1.0"))
        assert_equal(updates(beat_with(rig, h, web^, False, Optional[MaintenanceReport]())), "nothing")
    var held = rig.runs()
    held.append(_repair_of("a1", step))
    rig.store_runs(held^)
    return rig^


def _plain(mut rig: MaintRig, host: String, package: String, at: String) raises -> String:
    """What a heartbeat of `host` that lists `package` at `at` and announces no maintenance is told of packages."""
    var listed = services_of(beat_runs(package, at))
    return updates(beat_with(rig, host, listed^, False, Optional[MaintenanceReport]()))


def _set_first(mut rig: MaintRig, step: Step, reason: String) raises:
    var held = rig.runs()
    held[0].hosts[0].step = step
    held[0].hosts[0].reason = reason.copy()
    rig.store_runs(held^)


# Proves: a host waiting in a repair run is not started while its daemon's report does not list `repair` on demand; once it lists it, it
# is sent the repair's `maintain` (try 1, `RUN`, the one kind `repair`, no drain deadline) although the group's one batch place is taken
# by another host's turn and its serving count would not let a host go, and its turn is staging.
# Catches: a broken host kept in service by its group's batch or serving count, and an older daemon sent a kind it does not know, which
# it refuses `invalid_order` at every heartbeat.
def test_a_repair_turn_starts_past_the_batch_and_serving_count_once_its_daemon_lists_repair() raises:
    var rig = MaintRig()
    group_with(rig, String(GROUP), batch_policy(1, 2), _names("h1", "h2"))
    var more = List[Run]()
    more.append(_linux_run(_names("h2"), _one(Step.DRAINING), Optional[UInt32]()))
    more.append(_repair_of("h1", Step.WAITING))
    rig.seed_runs(more^)

    assert_false(Bool(maintain_id(tell(rig, "h1", linux_report()))))
    assert_true(_repair_step(rig) == Step.WAITING)

    var order = tell(rig, "h1", _repairing(linux_report()))
    assert_true(Bool(order))
    assert_equal(order.value().order_id, String(REPAIR_ORDER))
    assert_equal(order.value().order_try, 1)
    ref maintain = order.value().maintain.value()
    assert_equal(maintain.run_id, String(REPAIR))
    assert_equal(maintain.action.value, MaintainAction.MAINTAIN_ACTION_RUN)
    assert_equal(len(maintain.kinds), 1)
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_REPAIR)
    assert_false(Bool(maintain.drain_deadline_secs))
    assert_true(_repair_step(rig) == Step.STAGING)


# Proves: a repair turn waits while its host runs an update of a package its group lists, and starts at the heartbeat that reports the
# update over.
# Catches: a host drained in the middle of a package update (two things at once on a host).
def test_a_repair_turn_waits_for_a_package_update_running_on_its_host() raises:
    var rig = MaintRig()
    group_listing(rig.farm.world, String(GROUP), "web", one_stage())
    host_in(rig.farm.world, "a1", String(GROUP))
    var held = List[Run]()
    held.append(_repair_of("a1", Step.WAITING))
    rig.seed_runs(held^)

    var updating = beat_runs("web", "1.0")
    updating.updating = Optional[Version](Version.parse("2.0"))
    var busy = beat_with(rig, "a1", services_of(updating), True, Optional[MaintenanceReport](_repairing(linux_report())))
    assert_false(Bool(maintain_id(busy.order)))
    assert_true(_repair_step(rig) == Step.WAITING)

    var again = beat_with(rig, "a1", services_of(beat_runs("web", "2.0")), True, Optional[MaintenanceReport](_repairing(linux_report())))
    assert_equal(maintain_id(again.order).value(), String(REPAIR_ORDER))


# Proves: a host held halted for repair takes no batch place of its group, and its waiting turn of another run is not offered ahead of the
# group's other hosts: with a batch of one, the group's other host is started in that run, and the cordoned host stays waiting in it and
# is sent nothing.
# Catches: a host out for repair, for days, that holds its group's maintenance back.
def test_a_cordoned_host_holds_no_place_of_its_groups_other_runs() raises:
    var rig = MaintRig()
    group_with(rig, String(GROUP), batch_policy(1, 0), _names("h1", "h2"))
    var more = List[Run]()
    var turns = List[Step]()
    turns.append(Step.WAITING)
    turns.append(Step.WAITING)
    more.append(_linux_run(_names("h1", "h2"), turns^, Optional[UInt32](1)))
    more.append(_repair_of("h1", Step.HALTED))
    rig.seed_runs(more^)

    assert_false(Bool(maintain_id(tell(rig, "h1", _repairing(linux_report())))))
    assert_equal(maintain_id(tell(rig, "h2", linux_report())).value(), String(ORDER))
    var held = steps(rig)
    assert_equal(held[0], "h1:waiting")
    assert_equal(held[1], "h2:staging")
    assert_true(_repair_step_of(rig) == Step.HALTED)


def _repair_step_of(rig: MaintRig) raises -> Step:
    return _repair_step(rig)


# Proves: a host waiting in another run and in a repair run is offered the repair first, though the other run was stored first.
# Catches: a broken host updated and rebooted by an operator's run before it is drained for repair.
def test_a_host_waiting_in_two_runs_is_offered_its_repair_first() raises:
    var rig = MaintRig()
    group_with(rig, String(GROUP), batch_policy(1, 0), _names("h1"))
    var more = List[Run]()
    var turns = List[Step]()
    turns.append(Step.WAITING)
    more.append(_linux_run(_names("h1"), turns^, Optional[UInt32]()))
    more.append(_repair_of("h1", Step.WAITING))
    rig.seed_runs(more^)

    var order = tell(rig, "h1", _repairing(linux_report()))
    assert_equal(maintain_id(order).value(), String(REPAIR_ORDER))
    assert_equal(steps(rig)[0], "h1:waiting")


# Proves: a host in its turn of another run when the cordon came finishes that turn first: it is sent no repair while it drains, and is
# sent the repair at the heartbeat that reports that turn done.
# Catches: two turns of one host at once (a repair drain sent to a host rebooting for an update).
def test_a_host_in_another_runs_turn_finishes_it_before_its_repair() raises:
    var rig = MaintRig()
    group_with(rig, String(GROUP), batch_policy(1, 0), _names("h1"))
    var more = List[Run]()
    var turns = List[Step]()
    turns.append(Step.DRAINING)
    more.append(_linux_run(_names("h1"), turns^, Optional[UInt32]()))
    more.append(_repair_of("h1", Step.WAITING))
    rig.seed_runs(more^)

    var draining = tell(rig, "h1", _repairing(at_step(_S.MAINTENANCE_STEP_DRAINING)))
    assert_false(Bool(maintain_id(draining)))
    assert_true(_repair_step(rig) == Step.WAITING)
    var done = tell(rig, "h1", _repairing(at_step(_S.MAINTENANCE_STEP_DONE)))
    assert_equal(maintain_id(done).value(), String(REPAIR_ORDER))


# Proves: a host cordoned for repair, its turn ordered (staging, staging and refused by its daemon, or held halted), is told
# `cordoned_for_repair` of an update and is ordered nothing, while the other host of its group is ordered the update; once its turn is
# done (put back), it is ordered the update.
# Catches: a package rolled out to a host taken out of service for bad hardware, and a host never ordered again once it was put back.
def test_a_cordoned_host_is_ordered_no_update_until_put_back() raises:
    var rig = _cordoned_farm(_names("web"), Step.STAGING)
    want(rig.farm.world, String(GROUP), "web", "2.0")
    assert_equal(_plain(rig, "a1", "web", "1.0"), "nothing")
    assert_why(rig.farm.world, "web", "a1", "cordoned_for_repair")
    assert_equal(_plain(rig, "a2", "web", "1.0"), "update web")

    _set_first(rig, Step.STAGING, "invalid_order: the order's maintain.kinds")
    assert_why(rig.farm.world, "web", "a1", "cordoned_for_repair")
    assert_equal(_plain(rig, "a1", "web", "1.0"), "nothing")

    _set_first(rig, Step.HALTED, "held_for_repair")
    assert_why(rig.farm.world, "web", "a1", "cordoned_for_repair")
    assert_equal(_plain(rig, "a1", "web", "1.0"), "nothing")

    _set_first(rig, Step.DONE, "")
    assert_equal(_plain(rig, "a1", "web", "1.0"), "update web")


# Proves: a host whose repair turn still waits (its daemon does not list `repair`, or it has not beaten since the cordon) is not
# cordoned: it is ordered the update its group wants while the turn waits.
# Catches: a host whose daemon cannot take the repair, held from the update that would teach it the kind: a cordon no one can end.
def test_a_waiting_repair_turn_cordons_nothing() raises:
    var rig = _cordoned_farm(_names("web"), Step.WAITING)
    want(rig.farm.world, String(GROUP), "web", "2.0")
    assert_equal(_plain(rig, "a1", "web", "1.0"), "update web")
    assert_true(_repair_step(rig) == Step.WAITING)


# Proves: an uninstall of a package the group took out is not ordered to a host cordoned for repair (it is told `cordoned_for_repair`),
# and is ordered to the other host.
# Catches: a package taken off a host out for repair.
def test_a_cordoned_host_is_ordered_no_uninstall() raises:
    var rig = _cordoned_farm(_names("cfg"), Step.HALTED)
    var policy = empty_policy()
    policy.stages = stages_of(100)
    policy.max_updating = Optional[UInt32](2)
    _ = rig.farm.world.put_with(String(GROUP), packages_of(String(SELF)), Optional[RolloutPolicy](policy^), Optional[UInt64](1))
    assert_why(rig.farm.world, "cfg", "a1", "cordoned_for_repair")
    assert_equal(_plain(rig, "a1", "cfg", "1.0"), "nothing")
    assert_equal(_plain(rig, "a2", "cfg", "1.0"), "uninstall cfg")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
