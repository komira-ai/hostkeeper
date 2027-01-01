# =============================================================================
# test_decide_maintenance_fold.mojo -- the readings of a daemon's report: folded, refused and baked (decide_maintenance_fold.mojo).
# =============================================================================
#
# New (no Rust counterpart at the decision: the Rust tests them through the heartbeat, in maintenance_turns_tests.rs,
# maintenance_repair_end_tests.rs and maintenance_packages_tests.rs, which are ported in test_maintenance_turns.mojo,
# test_maintenance_repair_end.mojo and test_maintenance_packages.mojo): what a report of a run record moves a
# turn to, what it leaves alone, the refusal of an order and its reason cut at a character, and the bake of a done host.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintainRefusal, MaintenanceKind, MaintenanceStep

from hostkeeper_wire import HostId

from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Run, Step

from hostkeeper_coordinator_maintenance.maintenance import Kept
from hostkeeper_coordinator_maintenance.decide_maintenance import Verdict
from hostkeeper_coordinator_maintenance.decide_maintenance_fold import baked, folded, refused, step_of
from hostkeeper_coordinator_maintenance.testing_decide import (
    Basis,
    ORDER,
    RUN,
    UNIX,
    at_step,
    ids,
    linux_only,
    linux_report,
    scheduled,
    table,
    waiting,
    with_run,
)

comptime WAITING = MaintenanceStep.MAINTENANCE_STEP_WAITING
comptime STAGING = MaintenanceStep.MAINTENANCE_STEP_STAGING
comptime DRAINING = MaintenanceStep.MAINTENANCE_STEP_DRAINING
comptime DONE = MaintenanceStep.MAINTENANCE_STEP_DONE
comptime HALTED = MaintenanceStep.MAINTENANCE_STEP_HALTED


def _basis(step: Step) raises -> Basis:
    """A run with the host `h1` at `step` since 10, its daemon's report not heard yet."""
    var b = Basis()
    b.policy = table(1, 0)
    scheduled(b, ids("h1"), "web", linux_only())
    b.state.maintenance_runs[0].hosts[0].step = step
    b.state.maintenance_runs[0].hosts[0].since_unix = 10
    return b^


def _said(mut b: Basis, step: Int) raises -> Optional[Step]:
    """The step `folded` moves `h1`'s turn to when its daemon's report names `step`, or none when nothing moves."""
    b.hear("h1", at_step(step))
    var who = HostId.parse("h1")
    var found = folded(b.state.maintenance_runs, b.kept.get(who), who, UNIX)
    if not found:
        return Optional[Step]()
    return Optional[Step](found.value().turn.step)


# Proves: each step a daemon names moves the turn to the step it stands for, the daemon's `waiting` is staging, and the turn is
# stored with the time of the report when the step changed and with its old time when it did not. Catches: a turn left at staging
# after its daemon reported it draining, or a step time moved by a report that changed nothing.
def test_a_reported_step_moves_the_turn_and_its_time() raises:
    var b = _basis(Step.STAGING)
    assert_false(Bool(_said(b, WAITING)), "waiting is staging: nothing moves")
    assert_false(Bool(_said(b, STAGING)))
    var who = HostId.parse("h1")
    b.hear("h1", at_step(DRAINING))
    var found_opt = folded(b.state.maintenance_runs, b.kept.get(who), who, UNIX + 5)
    var found = found_opt.take()
    assert_equal(found.run, 0)
    assert_equal(found.host, 0)
    assert_equal(found.turn.step, Step.DRAINING)
    assert_equal(found.turn.since_unix, UNIX + 5)
    var b2 = _basis(Step.DRAINING)
    b2.hear("h1", with_run(linux_report(), RUN, ORDER, DRAINING))
    var steps: List[Int] = [
        MaintenanceStep.MAINTENANCE_STEP_APPLYING,
        MaintenanceStep.MAINTENANCE_STEP_REBOOTING,
        MaintenanceStep.MAINTENANCE_STEP_CHECKING,
        MaintenanceStep.MAINTENANCE_STEP_PUTTING_BACK,
        DONE,
        MaintenanceStep.MAINTENANCE_STEP_DEFERRED,
        HALTED,
    ]
    var expected: List[Step] = [
        Step.APPLYING, Step.REBOOTING, Step.CHECKING, Step.PUTTING_BACK, Step.DONE, Step.DEFERRED, Step.HALTED
    ]
    for i in range(len(steps)):
        var moved = _said(b2, steps[i])
        assert_equal(moved.value(), expected[i], String(steps[i]))
    assert_false(Bool(_said(b2, MaintenanceStep.MAINTENANCE_STEP_UNSPECIFIED)))
    assert_false(Bool(_said(b2, 99)))
    assert_false(Bool(step_of(MaintenanceStep(MaintenanceStep.MAINTENANCE_STEP_UNSPECIFIED))))


# Proves: a report says nothing of a turn when it names no run, a run the coordinator does not hold, another order than the one of
# the host's turn (a deferred host offered again is not read back to deferred by its earlier offer), or the host is not in the run;
# nor of a turn that ended without the host (skipped, not reached) or is done. Catches: a turn moved by a daemon's word on another
# run or another offer, or a finished turn brought back.
def test_a_report_of_another_run_or_order_or_an_ended_turn_moves_nothing() raises:
    var b = _basis(Step.STAGING)
    var who = HostId.parse("h1")
    b.hear("h1", linux_report())
    assert_false(Bool(folded(b.state.maintenance_runs, b.kept.get(who), who, UNIX)), "no run record")
    assert_false(Bool(folded(b.state.maintenance_runs, Optional[Kept](), who, UNIX)))
    b.hear("h1", with_run(linux_report(), "run-2", "maintain-run-2", DRAINING))
    assert_false(Bool(folded(b.state.maintenance_runs, b.kept.get(who), who, UNIX)), "another run")
    b.hear("h1", with_run(linux_report(), RUN, String(ORDER) + "-2", DRAINING))
    assert_false(Bool(folded(b.state.maintenance_runs, b.kept.get(who), who, UNIX)), "another order")
    b.hear("h1", at_step(DRAINING))
    b.state.maintenance_runs[0].hosts.clear()
    assert_false(Bool(folded(b.state.maintenance_runs, b.kept.get(who), who, UNIX)), "not in the run")

    var ended: List[Step] = [Step.SKIPPED, Step.NOT_REACHED, Step.DONE]
    for i in range(len(ended)):
        var c = _basis(ended[i])
        assert_false(Bool(_said(c, DRAINING)), ended[i].as_str())


# Proves: a turn a daemon's report moves keeps its reason as the daemon gives it, its kinds applied as it names them (a kind the
# proto does not know is left out), and loses the time of a refusal it no longer reports. Catches: a halted reason that is not
# shown, or an applied list that keeps what the daemon has not done.
def test_a_reported_turn_takes_the_reason_and_the_kinds_applied_of_the_report() raises:
    var b = _basis(Step.STAGING)
    var who = HostId.parse("h1")
    var report = at_step(HALTED)
    report.run.value().halted_reason = "the check failed"
    report.run.value().applied.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX))
    report.run.value().applied.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_UNSPECIFIED))
    b.hear("h1", report^)
    var found_opt = folded(b.state.maintenance_runs, b.kept.get(who), who, UNIX)
    var found = found_opt.take()
    assert_equal(found.turn.reason, "the check failed")
    assert_equal(len(found.turn.applied), 1)
    assert_true(found.turn.applied[0] == Kind.LINUX)

    var refusing = _basis(Step.STAGING)
    refusing.state.maintenance_runs[0].hosts[0].reason = "busy: wait"
    refusing.hear("h1", at_step(STAGING))
    var back_opt = folded(refusing.state.maintenance_runs, refusing.kept.get(who), who, UNIX + 9)
    var back = back_opt.take()
    assert_equal(back.turn.reason, "")
    assert_equal(back.turn.since_unix, UNIX + 9)


# Proves: a halted turn that its daemon reports at another step, or done, has the operator's act cleared and keeps its try, and a
# turn put back before it drained whose daemon took the order goes on from the step it reports with the put back still queued.
# Catches: an act sent again to a daemon that took it, a try that starts again at 1, or a put back lost when the daemon halts.
def test_a_halted_turn_reported_on_clears_the_act_and_keeps_the_try() raises:
    var b = _basis(Step.HALTED)
    var who = HostId.parse("h1")
    b.state.maintenance_runs[0].hosts[0].queued = Optional[Act](Act.RETRY)
    b.state.maintenance_runs[0].hosts[0].order_try = 2
    b.hear("h1", at_step(DRAINING))
    var found_opt = folded(b.state.maintenance_runs, b.kept.get(who), who, UNIX)
    var found = found_opt.take()
    assert_false(Bool(found.turn.queued))
    assert_equal(found.turn.order_try, 2)

    var still = _basis(Step.HALTED)
    still.state.maintenance_runs[0].hosts[0].queued = Optional[Act](Act.RETRY)
    still.hear("h1", at_step(HALTED))
    assert_false(Bool(folded(still.state.maintenance_runs, still.kept.get(who), who, UNIX)), "nothing changed")

    var put_back = _basis(Step.DONE)
    put_back.state.maintenance_runs[0].hosts[0].queued = Optional[Act](Act.PUT_BACK)
    put_back.hear("h1", at_step(DRAINING))
    var resumed_opt = folded(put_back.state.maintenance_runs, put_back.kept.get(who), who, UNIX)
    var resumed = resumed_opt.take()
    assert_equal(resumed.turn.step, Step.DRAINING)
    assert_true(Bool(resumed.turn.queued))
    put_back.hear("h1", at_step(DONE))
    var done = folded(put_back.state.maintenance_runs, put_back.kept.get(who), who, UNIX)
    assert_equal(done.value().turn.step, Step.DONE)
    assert_false(Bool(done.value().turn.queued), "the put back the daemon took is cleared")

    var ending = _basis(Step.DRAINING)
    ending.state.maintenance_runs[0].hosts[0].queued = Optional[Act](Act.RETRY)
    ending.hear("h1", at_step(DONE))
    var ended = folded(ending.state.maintenance_runs, ending.kept.get(who), who, UNIX)
    assert_false(Bool(ended.value().turn.queued))


def _refusal(run_id: String, order_id: String, token: String, detail: String) -> MaintainRefusal:
    return MaintainRefusal(run_id, order_id, 1, token, detail)


# Proves: a staging turn whose daemon refused its order (and recorded none) is stored with the refusal's `<token>: <detail>` as its
# reason, since the time of the report when it was not refused before; a refusal of another run or order, of a turn that is not
# staging, or one the report's own run record answers, changes nothing; a reason over 256 bytes is cut at a character. Catches: a
# refusal shown nowhere, one read for a turn of another offer, or a cut in the middle of a character.
def test_a_refusal_is_the_reason_of_the_staging_turn_it_refuses() raises:
    var b = _basis(Step.STAGING)
    var who = HostId.parse("h1")
    var report = linux_report()
    report.refused = Optional[MaintainRefusal](_refusal(RUN, ORDER, "busy", "a package update runs"))
    b.hear("h1", report.copy())
    var found_opt = refused(b.state.maintenance_runs, b.kept.get(who), who, UNIX + 3)
    var found = found_opt.take()
    assert_equal(found.turn.reason, "busy: a package update runs")
    assert_equal(found.turn.since_unix, UNIX + 3)
    b.unix_now = UNIX + 3
    assert_equal(b.heard("h1").kind, Verdict.IN_TURN)
    assert_equal(b.state.maintenance_runs[0].hosts[0].reason, "busy: a package update runs")
    assert_equal(b.state.maintenance_runs[0].hosts[0].since_unix, UNIX + 3)
    b.state.maintenance_runs[0].hosts[0].reason = ""
    b.state.maintenance_runs[0].hosts[0].since_unix = 10

    b.state.maintenance_runs[0].hosts[0].reason = "busy: a package update runs"
    assert_false(Bool(refused(b.state.maintenance_runs, b.kept.get(who), who, UNIX)), "already held")
    b.state.maintenance_runs[0].hosts[0].reason = "busy: earlier"
    var again_opt = refused(b.state.maintenance_runs, b.kept.get(who), who, UNIX + 4)
    var again = again_opt.take()
    assert_equal(again.turn.since_unix, 10, "it was refused before: the time stays")

    report.refused = Optional[MaintainRefusal](_refusal("run-2", ORDER, "busy", "x"))
    b.hear("h1", report.copy())
    assert_false(Bool(refused(b.state.maintenance_runs, b.kept.get(who), who, UNIX)), "another run")
    report.refused = Optional[MaintainRefusal](_refusal(RUN, "maintain-other", "busy", "x"))
    b.hear("h1", report.copy())
    assert_false(Bool(refused(b.state.maintenance_runs, b.kept.get(who), who, UNIX)), "another order")
    report.refused = Optional[MaintainRefusal](_refusal(RUN, ORDER, "busy", "x"))
    b.hear("h1", with_run(report.copy(), RUN, ORDER, DRAINING))
    assert_false(Bool(refused(b.state.maintenance_runs, b.kept.get(who), who, UNIX)), "the run record answers it")
    b.hear("h1", linux_report())
    assert_false(Bool(refused(b.state.maintenance_runs, b.kept.get(who), who, UNIX)), "no refusal")
    b.hear("h1", report.copy())
    b.state.maintenance_runs[0].hosts[0].step = Step.DRAINING
    assert_false(Bool(refused(b.state.maintenance_runs, b.kept.get(who), who, UNIX)), "not staging")
    b.state.maintenance_runs[0].hosts.clear()
    assert_false(Bool(refused(b.state.maintenance_runs, b.kept.get(who), who, UNIX)), "not in the run")

    var long = _basis(Step.STAGING)
    var text = String()
    for _ in range(249):
        text += "a"
    var words = linux_report()
    words.refused = Optional[MaintainRefusal](_refusal(RUN, ORDER, "busy", text + "é" + "b"))
    long.hear("h1", words^)
    var cut_turn = refused(long.state.maintenance_runs, long.kept.get(who), who, UNIX)
    var cut = cut_turn.value().turn.reason.copy()
    assert_equal(cut.byte_length(), 255, "the cut moves back to the start of the character")


# Proves: a done host that still bakes has one more healthy heartbeat counted when every service it lists is healthy, none after an
# unhealthy one or when it is not heard, and only the turns whose count changes are answered; a group's `bake_beats` of the turn
# (the table, else the default) says which turns still bake; nothing is counted while the host is in a turn of any run. Catches: a
# bake that counts a heartbeat of an unhealthy host, or one that counts a host in another turn.
def test_a_done_host_bakes_one_healthy_heartbeat_at_a_time() raises:
    var b = _basis(Step.DONE)
    var who = HostId.parse("h1")
    b.hear("h1", linux_report())
    var beats = SMap[UInt32]()
    beats.put("web", 2)
    var first = baked(b.state.maintenance_runs, b.fleet.node(who), who, beats, 0)
    assert_equal(len(first), 1)
    assert_equal(first[0].beats, 1)
    assert_equal(first[0].run, 0)
    assert_equal(first[0].host, 0)

    b.bake_beats = 3
    assert_equal(b.heard("h1").kind, Verdict.FREE)
    assert_equal(b.state.maintenance_runs[0].hosts[0].baked_beats, 1)
    b.bake_beats = 0
    assert_equal(baked(b.state.maintenance_runs, b.fleet.node(who), who, beats, 0)[0].beats, 2)
    b.state.maintenance_runs[0].hosts[0].baked_beats = 2
    assert_equal(len(baked(b.state.maintenance_runs, b.fleet.node(who), who, beats, 0)), 0, "baked")
    assert_equal(len(baked(b.state.maintenance_runs, b.fleet.node(who), who, SMap[UInt32](), 0)), 0, "the default is none")
    assert_equal(len(baked(b.state.maintenance_runs, b.fleet.node(who), who, SMap[UInt32](), 5)), 1, "the default is five")

    b.state.maintenance_runs[0].hosts[0].baked_beats = 1
    b.hear("h1", linux_report(), healthy=False)
    var reset = baked(b.state.maintenance_runs, b.fleet.node(who), who, beats, 0)
    assert_equal(reset[0].beats, 0, "an unhealthy heartbeat starts the count again")
    b.state.maintenance_runs[0].hosts[0].baked_beats = 0
    assert_equal(len(baked(b.state.maintenance_runs, b.fleet.node(who), who, beats, 0)), 0, "already at 0")
    b.state.maintenance_runs[0].hosts[0].baked_beats = 1
    assert_equal(baked(b.state.maintenance_runs, Optional[Node](), who, beats, 0)[0].beats, 0, "not heard")

    b.hear("h1", linux_report())
    b.state.maintenance_runs[0].hosts[0].baked_beats = 1
    var other = Run("run-2", "why", "who", UNIX)
    other.hosts.append(waiting("h1", "web", Kind.LINUX))
    other.hosts[0].step = Step.STAGING
    b.state.maintenance_runs.append(other^)
    assert_equal(len(baked(b.state.maintenance_runs, b.fleet.node(who), who, beats, 0)), 0, "in another turn")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
