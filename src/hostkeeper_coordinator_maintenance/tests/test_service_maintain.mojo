# =============================================================================
# test_service_maintain.mojo -- a heartbeat's maintenance through the engine: the order a host is sent, one thing at a time, the step it
# reports (service_maintain.mojo, maintenance_seams.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/service_maintain_tests.rs, each through a real heartbeat of the fleet over `MaintainSeams`
# (`testing_engine.mojo`): the_maintain_order_carries_the_run_and_the_groups_settings, a_host_in_a_package_update_is_given_no_maintenance,
# a_host_in_its_turn_is_given_no_package_order, a_second_heartbeat_does_not_issue_a_new_order, a_restarted_coordinator_does_not_start_an_order_twice,
# the_step_a_host_reports_is_stored_and_audited, the_json_route_starts_no_turn, every_step_a_daemon_reports_maps_to_the_hosts_step,
# a_start_or_a_step_that_cannot_be_stored_changes_nothing, no_turn_starts_in_the_quiet_start,
# a_start_after_the_run_was_cancelled_stores_and_sends_nothing, a_host_in_its_turn_whose_daemon_lacks_the_feature_is_sent_nothing_and_re_offered_later
# and a_waiting_host_whose_daemon_lacks_the_feature_is_not_started (13 of 17; the two Mac restart tests and the two Xcode tests are
# test_service_maintain_xcode.mojo's, the helper tests `said`, `coordinator_said` and `maintenance_audit` are helpers here).
# Differences: the Rust `Next` of `start_turn` is the `MaintainNext` kind; the typed order's wire form is checked by the fields of the
# `Order` message; the JSON route is `SharedCore.heartbeat_over_json`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import (
    LinuxScope,
    MacosPath,
    MaintainAction,
    MaintenanceKind,
    MaintenanceReport,
    MaintenanceStep,
    Maintain,
    XcodeEntry,
)
from hostkeeper_proto.hostgroups import LinuxScope as ProtoLinuxScope
from hostkeeper_proto.hostgroups import MaintenancePolicy, RolloutPolicy

from hostkeeper_wire import HostId, Version

from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.maintenance_runs import Kind, Run, RunHost, Step

from hostkeeper_coordinator_fleet.heartbeat import Answered
from hostkeeper_coordinator_fleet.seams import MaintainNext
from hostkeeper_coordinator_fleet.testing import runs as beat_runs

from hostkeeper_coordinator_groups.testing_group_farm import group_with as group_listing
from hostkeeper_coordinator_groups.testing_group_farm import host_in, one_stage, want
from hostkeeper_coordinator_groups.testing_host_groups import empty_policy

from hostkeeper_coordinator_maintenance.decide_maintenance import Ordered
from hostkeeper_coordinator_maintenance.maintenance_runs import cancel
from hostkeeper_coordinator_maintenance.service_maintain import start_turn
from hostkeeper_coordinator_maintenance.testing_calls import (
    GROUP,
    MaintRig,
    UNIX,
    batch_policy,
    group_request,
    host_at,
    of_kinds,
    run_of,
    same_runs,
)
from hostkeeper_coordinator_maintenance.testing_engine import (
    ORDER,
    RUN,
    at_record,
    at_step,
    beat_with,
    coordinator_said,
    group_with,
    in_turn,
    linux_report,
    linux_reboot_report,
    maintain_id,
    maintenance_audit,
    ordered,
    plain_ordered,
    restart,
    scheduled,
    services_of,
    starts,
    steps,
    tell,
    tell_as,
    turn_of,
    updates,
)

comptime _ALL = 2


def _farm() raises -> MaintRig:
    """The group `GROUP` listing `web` in a plan of one stage, its hosts a1 and a2, and `web` 2.0 wanted."""
    var rig = MaintRig()
    group_listing(rig.farm.world, String(GROUP), "web", one_stage())
    host_in(rig.farm.world, "a1", String(GROUP))
    host_in(rig.farm.world, "a2", String(GROUP))
    want(rig.farm.world, String(GROUP), "web", "2.0")
    return rig^


def _at(mut rig: MaintRig, host: String, web_version: String, var report: MaintenanceReport, updating: Bool = False) raises -> Answered:
    """A heartbeat of `host` that lists `hostkeeper` and `web` at `web_version` (updating to 2.0 when `updating`) and carries `report`."""
    var web = beat_runs("web", web_version)
    if updating:
        web.updating = Optional[Version](Version.parse("2.0"))
    return beat_with(rig, host, services_of(web), True, Optional[MaintenanceReport](report^))


def _run_with(host: RunHost, take_last: Bool) -> Run:
    var run = run_of(String(RUN), List[RunHost]())
    run.hosts.append(host.copy())
    run.take_last_host = take_last
    return run^


def _table(batch: UInt32, min_serving: UInt32) -> RolloutPolicy:
    return batch_policy(batch, min_serving)


def _hosts(*names: String) -> List[String]:
    var out = List[String]()
    for n in names:
        out.append(String(n))
    return out^


# Proves: the order that starts a host's turn is a `maintain` with the action `RUN`, the order id `maintain-<run id>`, try 1, the
# kinds the run holds for the host in the order its report listed them, the group's Linux scope, the group's drain deadline when the
# run names none (none when the run names 0), the `install` path and the group's `return_secs` for a Linux host (1200 by default),
# and no Xcode; and it reaches the wire as exactly that.
# Catches: an order whose fields are taken from the wrong place (the run's deadline over the group's or the reverse, a scope left
# unspecified), which the daemon would refuse or run wrongly.
def test_the_maintain_order_carries_the_run_and_the_groups_settings() raises:
    var rig = MaintRig()
    var table = MaintenancePolicy(
        0, Optional[String](), True, ProtoLinuxScope(_ALL), Optional[UInt32](3), Optional[UInt32](0), 600, 0
    )
    var policy = empty_policy()
    policy.maintenance = Optional[MaintenancePolicy](table^)
    var hosts = _hosts("h1", "h2", "h3")
    group_with(rig, String(GROUP), policy^, hosts)
    for i in range(3):
        _ = tell(rig, hosts[i], linux_reboot_report())
    var asked = group_request(String(GROUP))
    asked.take_last_host = True
    _ = rig.schedule(asked^)
    var order = tell(rig, "h1", linux_reboot_report())
    assert_true(Bool(order))
    ref made = order.value()
    assert_equal(made.order_id, String(ORDER))
    assert_equal(made.order_try, 1)
    ref maintain = made.maintain.value()
    assert_equal(maintain.run_id, String(RUN))
    assert_equal(maintain.action.value, MaintainAction.MAINTAIN_ACTION_RUN)
    assert_equal(len(maintain.kinds), 2)
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(maintain.kinds[1].value, MaintenanceKind.MAINTENANCE_KIND_REBOOT)
    assert_equal(maintain.linux_scope.value, LinuxScope.LINUX_SCOPE_ALL)
    assert_equal(maintain.drain_deadline_secs.value(), 600)
    assert_equal(maintain.macos_path.value, MacosPath.MACOS_PATH_INSTALL)
    assert_true(maintain.macos_major)
    assert_equal(maintain.return_secs, 1200)
    assert_equal(len(maintain.xcodes), 0)
    assert_equal(len(maintain.xcode_remove), 0)
    assert_equal(maintain.xcode_default, "")
    var wire = made.to_proto()
    assert_equal(wire.order_id, String(ORDER))
    assert_equal(wire.try_, 1)
    assert_equal(wire.maintain.value().run_id, String(RUN))
    assert_equal(wire.maintain.value().drain_deadline_secs.value(), 600)
    assert_equal(wire.maintain.value().return_secs, 1200)

    var held = rig.runs()
    held[0].drain_deadline_secs = Optional[UInt64](0)
    rig.store_runs(held^)
    var second = tell(rig, "h2", linux_reboot_report())
    assert_true(Bool(second))
    assert_false(
        Bool(second.value().maintain.value().drain_deadline_secs), "the run's 0 is no deadline, over the group's 600"
    )
    held = rig.runs()
    held[0].drain_deadline_secs = Optional[UInt64](30)
    rig.store_runs(held^)
    var third = tell(rig, "h3", linux_reboot_report())
    assert_equal(third.value().maintain.value().drain_deadline_secs.value(), 30)


# Proves: a host with a package order outstanding, or a package update running, is not started, and is told its package update
# instead; once it runs the version the update wanted, its turn starts.
# Catches: a maintenance turn started on a host that is updating a package (two things at once on a host).
def test_a_host_in_a_package_update_is_given_no_maintenance() raises:
    var rig = _farm()
    var first = _at(rig, "a1", "1.0", linux_report())
    assert_equal(updates(first), "update web")
    assert_equal(updates(_at(rig, "a2", "2.0", linux_report())), "nothing")
    var held = rig.runs()
    held.append(_run_with(host_at("a1", String(GROUP), Step.WAITING, 0, of_kinds(Kind.LINUX)), True))
    rig.store_runs(held^)

    var again = _at(rig, "a1", "1.0", linux_report())
    assert_equal(updates(again), "update web", "its order is outstanding")
    assert_false(Bool(maintain_id(again.order)))
    var running = _at(rig, "a1", "1.0", linux_report(), updating=True)
    assert_false(Bool(maintain_id(running.order)))
    assert_equal(steps(rig)[0], "a1:waiting")

    var after = _at(rig, "a1", "2.0", linux_report())
    assert_equal(maintain_id(after.order).value(), String(ORDER))


# Proves: a host in its turn is given no package order, while a host of its group outside the run is ordered the same update; once
# its daemon reports its turn done, it is ordered the update.
# Catches: a package update ordered to a host that is draining or rebooting for maintenance.
def test_a_host_in_its_turn_is_given_no_package_order() raises:
    var rig = _farm()
    var held = rig.runs()
    held.append(_run_with(host_at("a1", String(GROUP), Step.STAGING, UNIX, of_kinds(Kind.LINUX)), False))
    rig.store_runs(held^)

    var draining = _at(rig, "a1", "1.0", at_step(MaintenanceStep.MAINTENANCE_STEP_DRAINING))
    assert_equal(updates(draining), "nothing")
    assert_false(Bool(draining.order))
    assert_equal(updates(_at(rig, "a2", "1.0", linux_report())), "update web", "a2 is in no turn")
    var done = _at(rig, "a1", "1.0", at_step(MaintenanceStep.MAINTENANCE_STEP_DONE))
    assert_equal(updates(done), "update web", "a1's turn is done")


# Proves: a host that asks again before its daemon reports the order is sent the same order (the same id and try 1), no second host
# takes a place and the start is audited once; once its daemon reports the order (waiting, then staging) nothing more is sent and its
# step stays staging; a run record of another order id is not its order, so the order is sent again.
# Catches: a new order, or a new try, at every heartbeat; or an order sent forever to a host that holds it.
def test_a_second_heartbeat_does_not_issue_a_new_order() raises:
    var rig = scheduled(_table(1, 0), _hosts("h1", "h2"))
    var first = tell(rig, "h1", linux_report())
    assert_equal(maintain_id(first).value(), String(ORDER))

    var again = tell(rig, "h1", linux_report())
    assert_equal(again.value().order_id, first.value().order_id)
    assert_equal(again.value().order_try, 1)
    var no_report = beat_with(rig, "h1", services_of(beat_runs("web", "1.0")), True, Optional[MaintenanceReport]())
    assert_equal(
        no_report.order.value().order_id,
        first.value().order_id,
        "a beat that carries no report names no run: the order is sent again",
    )
    assert_false(starts(rig, "h2"))
    var run = "run " + String(RUN)
    var audited = maintenance_audit(rig)
    assert_equal(len(audited), 1)
    assert_equal(audited[0], coordinator_said("maintenance_start", "h1", run))

    var reported: List[Int] = [MaintenanceStep.MAINTENANCE_STEP_WAITING, MaintenanceStep.MAINTENANCE_STEP_STAGING]
    for i in range(len(reported)):
        assert_false(Bool(tell(rig, "h1", at_step(reported[i]))))
        assert_equal(len(in_turn(rig)), 1)
        assert_equal(in_turn(rig)[0], "h1")
        assert_equal(steps(rig)[0], "h1:staging")
    var another_run = at_record(
        linux_report(), "run-1-1", "maintain-run-1-1", MaintenanceStep.MAINTENANCE_STEP_DRAINING
    )
    assert_equal(
        tell(rig, "h1", another_run^).value().order_id, first.value().order_id, "a record of another run is not this order"
    )
    var other = at_record(linux_report(), String(RUN), "maintain-another", MaintenanceStep.MAINTENANCE_STEP_DRAINING)
    assert_equal(tell(rig, "h1", other^).value().order_id, first.value().order_id)
    assert_equal(steps(rig)[0], "h1:staging")


# Proves: a coordinator that starts again over the same store and enrollment sends no order to a host whose daemon reports the run's
# order, keeps the host's place (no other host starts), and starts the next host once the first reports its turn done.
# Catches: a restarted coordinator that forgets which turns it started and orders a host, or the rest of its group, a second time.
def test_a_restarted_coordinator_does_not_start_an_order_twice() raises:
    var rig = scheduled(_table(1, 0), _hosts("h1", "h2"))
    assert_true(starts(rig, "h1"))
    restart(rig)
    rig.farm.world.rig.time.advance_secs(100)

    assert_false(Bool(tell(rig, "h1", at_step(MaintenanceStep.MAINTENANCE_STEP_STAGING))))
    assert_false(Bool(maintain_id(tell(rig, "h2", linux_report()))))
    assert_true(rig.runs()[0].hosts[0].step == Step.STAGING)

    assert_false(Bool(tell(rig, "h1", at_step(MaintenanceStep.MAINTENANCE_STEP_DONE))))
    assert_true(rig.runs()[0].hosts[0].step == Step.DONE)
    assert_equal(maintain_id(tell(rig, "h2", linux_report())).value(), String(ORDER))


# Proves: each step a host's daemon reports of its turn is stored with the time it was read, the kinds applied and the reason, and
# audited `maintenance_step` with `run <id> <step>`; a report that says what is held already writes nothing.
# Catches: a run whose hosts never leave staging (so its batch never frees and it never ends), or a write and an audit entry at every
# heartbeat.
def test_the_step_a_host_reports_is_stored_and_audited() raises:
    var rig = scheduled(_table(1, 0), _hosts("h1", "h2"))
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", at_step(MaintenanceStep.MAINTENANCE_STEP_DRAINING))
    var applied: List[MaintenanceKind] = [MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX)]
    var halted = at_record(
        linux_report(), String(RUN), String(ORDER), MaintenanceStep.MAINTENANCE_STEP_HALTED, applied, "check: exit 1"
    )
    _ = tell(rig, "h1", halted.copy())
    _ = tell(rig, "h1", halted.copy())

    var host = rig.runs()[0].hosts[0].copy()
    assert_true(host.step == Step.HALTED)
    assert_equal(host.since_unix, UNIX)
    assert_equal(len(host.applied), 1)
    assert_true(host.applied[0] == Kind.LINUX)
    assert_equal(host.reason, "check: exit 1")
    var run = "run " + String(RUN)
    var audited = maintenance_audit(rig)
    assert_equal(len(audited), 3)
    assert_equal(audited[0], coordinator_said("maintenance_start", "h1", run))
    assert_equal(audited[1], coordinator_said("maintenance_step", "h1", run + " draining"))
    assert_equal(audited[2], coordinator_said("maintenance_step", "h1", run + " halted"))


# Proves: a heartbeat over the JSON route, which carries no typed order, starts no turn and writes nothing; the same host's next
# heartbeat over gRPC starts it.
# Catches: a turn stored as started for a host that was never sent its order.
def test_the_json_route_starts_no_turn() raises:
    var rig = scheduled(_table(1, 0), _hosts("h1"))
    var json = tell_as(rig, "h1", linux_report(), orders=False)
    assert_equal(updates(json), "nothing")
    assert_equal(steps(rig)[0], "h1:waiting")
    assert_equal(len(maintenance_audit(rig)), 0)
    assert_true(starts(rig, "h1"))
    var in_turn_json = tell_as(rig, "h1", linux_report(), orders=False)
    assert_equal(updates(in_turn_json), "nothing", "in its turn, unreported: nothing over a route that cannot carry the order")
    assert_false(Bool(in_turn_json.order))


# Proves: each step a daemon reports maps to the host's step (its waiting to staging, deferred and halted as themselves), a step it
# does not name (unspecified, or a number no release has) changes nothing, a done turn stays done whatever is reported after, a host
# that waits and reports the run's order (one another coordinator started) takes the step reported, and a report of a run the
# coordinator does not hold, or from a host the run does not hold, changes nothing.
# Catches: a step mapped to the wrong one (a rebooting host read as done frees its batch place while it is down), or a stale report
# that reopens a done turn.
def test_every_step_a_daemon_reports_maps_to_the_hosts_step() raises:
    var rig = scheduled(_table(2, 0), _hosts("h1", "h2"))
    assert_true(starts(rig, "h1"))
    var said_steps: List[Int] = [
        MaintenanceStep.MAINTENANCE_STEP_WAITING,
        MaintenanceStep.MAINTENANCE_STEP_DRAINING,
        MaintenanceStep.MAINTENANCE_STEP_UNSPECIFIED,
        99,
        MaintenanceStep.MAINTENANCE_STEP_APPLYING,
        MaintenanceStep.MAINTENANCE_STEP_REBOOTING,
        MaintenanceStep.MAINTENANCE_STEP_CHECKING,
        MaintenanceStep.MAINTENANCE_STEP_PUTTING_BACK,
        MaintenanceStep.MAINTENANCE_STEP_DEFERRED,
        MaintenanceStep.MAINTENANCE_STEP_STAGING,
        MaintenanceStep.MAINTENANCE_STEP_HALTED,
        MaintenanceStep.MAINTENANCE_STEP_DONE,
        MaintenanceStep.MAINTENANCE_STEP_DRAINING,
    ]
    var held: List[String] = [
        "staging",
        "draining",
        "draining",
        "draining",
        "applying",
        "rebooting",
        "checking",
        "putting_back",
        "deferred",
        "staging",
        "halted",
        "done",
        "done",
    ]
    for i in range(len(said_steps)):
        _ = tell(rig, "h1", at_step(said_steps[i]))
        assert_equal(rig.runs()[0].hosts[0].step.as_str(), held[i], String(said_steps[i]))

    _ = tell(rig, "h2", at_step(MaintenanceStep.MAINTENANCE_STEP_DRAINING))
    assert_equal(steps(rig)[1], "h2:draining")
    var before = rig.runs()
    _ = tell(
        rig, "h2", at_record(linux_report(), "run-1-1", "maintain-run-1-1", MaintenanceStep.MAINTENANCE_STEP_DONE)
    )
    _ = tell(rig, "h9", at_step(MaintenanceStep.MAINTENANCE_STEP_DONE))
    assert_true(same_runs(rig.runs(), before))


# Proves: a start that cannot be stored sends no order and leaves the host waiting, and a step that cannot be stored leaves the step
# held; once the store takes writes again, the same heartbeat starts the host, and the same report stores the step.
# Catches: an order sent for a turn the store does not hold (a restart would start it again), or a lost step that is never read
# again.
def test_a_start_or_a_step_that_cannot_be_stored_changes_nothing() raises:
    var rig = scheduled(_table(1, 0), _hosts("h1"))
    rig.farm.world.rig.fake.refuse(store_failure())
    assert_false(Bool(maintain_id(tell(rig, "h1", linux_report()))))
    assert_equal(steps(rig)[0], "h1:waiting")
    rig.farm.world.rig.fake.heal()
    assert_true(starts(rig, "h1"))

    rig.farm.world.rig.fake.refuse(store_failure())
    assert_false(Bool(tell(rig, "h1", at_step(MaintenanceStep.MAINTENANCE_STEP_DRAINING))))
    assert_equal(steps(rig)[0], "h1:staging")
    rig.farm.world.rig.fake.heal()
    _ = tell(rig, "h1", at_step(MaintenanceStep.MAINTENANCE_STEP_DRAINING))
    assert_equal(steps(rig)[0], "h1:draining")


# Proves: a coordinator in its quiet start starts no turn, and starts it once the quiet start is over.
# Catches: a turn started from a fleet still being rebuilt from heartbeats, whose serving count is not yet known.
def test_no_turn_starts_in_the_quiet_start() raises:
    var rig = scheduled(_table(1, 0), _hosts("h1"))
    restart(rig)
    assert_false(Bool(maintain_id(tell(rig, "h1", linux_report()))), "in the quiet start")
    rig.farm.world.rig.time.advance_secs(100)
    assert_equal(maintain_id(tell(rig, "h1", linux_report())).value(), String(ORDER))


# Proves: a start decided before an operator's `Cancel` and stored after it stores nothing, sends no order and writes no audit entry:
# the host stays not reached.
# Catches: an order sent for a turn of a cancelled run, which the coordinator would not hold.
def test_a_start_after_the_run_was_cancelled_stores_and_sends_nothing() raises:
    var rig = scheduled(_table(1, 0), _hosts("h1"))
    var chosen = plain_ordered(String(ORDER))
    var held = rig.runs()
    cancel(held[0], UNIX)
    held.append(run_of("run-1-1", List[RunHost]()))
    rig.store_runs(held^)

    var next = start_turn(rig.farm.world.rig.c.core, HostId.parse("h1"), chosen, UNIX)
    assert_equal(next.kind, MaintainNext.BUSY)
    assert_equal(steps(rig)[0], "h1:not_reached")
    assert_equal(len(maintenance_audit(rig)), 0)


# Proves: a host already in its turn (staging, its order sent) whose daemon does not announce `maintenance-v1` at a heartbeat, and
# has not reported the order, is sent no `maintain` and no package order either (a host in its turn is given nothing, while a host
# of its group outside the run is ordered the update), and its turn is untouched; at its next heartbeat that announces the feature,
# the same order (same id, try 1) is offered again, as it was before.
# Catches: a resend that ignores the feature gate, sending a `maintain` to a daemon that does not take one, and a host without the
# feature that falls out of its turn and is ordered a package update in the middle of its drain.
def test_a_host_in_its_turn_whose_daemon_lacks_the_feature_is_sent_nothing_and_re_offered_later() raises:
    var rig = _farm()
    var held = rig.runs()
    held.append(_run_with(host_at("a1", String(GROUP), Step.STAGING, UNIX, of_kinds(Kind.LINUX)), False))
    rig.store_runs(held^)

    var offered = _at(rig, "a1", "1.0", linux_report())
    assert_equal(updates(offered), "nothing")
    assert_true(Bool(offered.order), "the order is offered to a daemon that announces the feature")
    assert_equal(offered.order.value().order_id, String(ORDER))
    assert_equal(offered.order.value().order_try, 1)

    var web = beat_runs("web", "1.0")
    var quiet = beat_with(rig, "a1", services_of(web), False, Optional[MaintenanceReport](linux_report()))
    assert_equal(updates(quiet), "nothing", "no maintain and no package order: the host is in its turn")
    assert_false(Bool(quiet.order))
    assert_equal(updates(_at(rig, "a2", "1.0", linux_report())), "update web", "a2 is in no turn")
    assert_equal(steps(rig)[0], "a1:staging")
    assert_equal(len(maintenance_audit(rig)), 0)

    var back = _at(rig, "a1", "1.0", linux_report())
    assert_equal(back.order.value().order_id, offered.order.value().order_id)
    assert_equal(back.order.value().order_try, 1)


# Proves: a host whose turn the run would start now, whose daemon does not announce `maintenance-v1`, is not started: no `maintain`
# is sent, its turn stays waiting, and no audit entry is written, however often it asks; at its first heartbeat that announces the
# feature, its turn starts with the order `maintain-<run id>` at try 1.
# Catches: a start stored for a daemon that cannot take the order, which would leave the host in a turn nobody told it of and hold a
# place of the batch for ever.
def test_a_waiting_host_whose_daemon_lacks_the_feature_is_not_started() raises:
    var rig = scheduled(_table(1, 0), _hosts("h1", "h2"))
    for _ in range(2):
        assert_false(Bool(tell_as(rig, "h1", linux_report(), announces=False).order))
        assert_equal(steps(rig)[0], "h1:waiting")
        assert_equal(steps(rig)[1], "h2:waiting")
        assert_equal(len(maintenance_audit(rig)), 0)

    var order = tell(rig, "h1", linux_report())
    assert_equal(order.value().order_id, String(ORDER))
    assert_equal(order.value().order_try, 1)
    assert_equal(len(in_turn(rig)), 1)
    assert_equal(in_turn(rig)[0], "h1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
