# =============================================================================
# test_alerts_maintenance.mojo -- the alerts of the maintenance runs, derived from the ops state alone (`halted`, `not_back`), the
# silent hosts a turn spares (`silent_hosts`) and the coordinator's note that a rebooting host did not come back (`note_not_back`).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_maintenance_tests.rs (5 of 5: a_halted_turn_raises_a_critical_alert_naming_the_host_
# the_run_the_group_and_the_reason, a_halted_turn_with_no_reason_and_no_group_says_so, a_halted_turn_with_an_act_queued_says_the_act_
# is_sent_to_its_daemon, a_turn_stored_not_back_raises_a_critical_alert_and_a_rebooting_one_none, a_turn_that_moved_on_raises_neither_
# alert, a_host_held_for_repair_is_told_cordoned_until_put_back_with_notes) and alerts_not_back_tests.rs (at the level of the
# functions: a_linux_host_rebooting_is_not_back_at_exactly_its_return_secs_of_silence, a_mac_rebooting_is_not_back_at_the_macs_default_
# not_the_linux_one, a_groups_own_return_secs_decides_when_its_host_is_not_back, a_rebooting_host_never_heard_is_not_back_after_the_
# larger_return_secs_since_the_start, a_host_rebooting_in_its_turn_is_not_silent_until_the_turn_ends (the `silent_hosts` half),
# a_not_back_mark_the_store_refuses_is_made_again_at_the_next_attempt, a_turn_that_moved_on_meanwhile_is_not_marked_not_back).
#
# Not ported here (they need `observe_alerts` / `list_alerts`, and are in test_alerts_not_back.mojo): listing_the_alerts_does_not_store_a_host_not_back,
# a_host_not_back_that_reports_again_has_its_step_stored_and_the_alert_clears (its alert half), a_halted_turn_is_listed_with_its_host_
# and_group_until_its_step_moves_on. The derivation of the halted and not back alerts is asserted here over `halted` and `not_back`
# (the Rust's `derive` adds only the sort by subject, which `sorted_alerts` does).
#
# New: `test_a_silence_is_never_negative_and_a_turn_of_any_run_spares_its_host`, `test_nothing_is_stored_when_no_turn_is_rebooting`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceStep
from hostkeeper_proto.operator import AlertSeverity
from hostkeeper_wire import HostId, Platform

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node

from hostkeeper_coordinator_store.maintenance_runs import Act, Kind as RunKind, Run, RunHost, Step
from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_coordinator_maintenance.testing_calls import GROUP, MaintRig, UNIX, batch_policy, host_at, ids, of_kinds, run_of
from hostkeeper_coordinator_maintenance.testing_engine import RUN, at_step, scheduled, starts, tell, tell_as, turn_of

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject, sorted_alerts
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.maintenance_alerts import halted, mark_not_back, not_back, not_back_gone, note_not_back, silent_hosts

comptime _HALTED_TAIL = (
    "; the host stays cordoned and no further host of its group starts in the run until an operator acts with"
    " Maintenance.RetryHost or Maintenance.PutBack (Maintenance.Cancel ends the run but leaves the host halted)"
)
"""What the message of every halted host says after the reason its daemon gave."""


def _turn(id: String, group: String, step: Step) -> RunHost:
    return host_at(id, group, step, UNIX, of_kinds(RunKind.LINUX))


def _halted(id: String, group: String, reason: String) -> RunHost:
    var out = _turn(id, group, Step.HALTED)
    out.reason = reason.copy()
    return out^


def _ops(var runs: List[Run]) -> OpsState:
    var ops = OpsState()
    ops.maintenance_runs = runs^
    return ops^


def _derived(var runs: List[Run]) -> List[Alert]:
    var ops = _ops(runs^)
    var found = halted(ops)
    found.extend(not_back(ops))
    return sorted_alerts(found^)


def _runs(var run: Run) -> List[Run]:
    var out = List[Run]()
    out.append(run^)
    return out^


def _one(alerts: List[Alert]) raises -> Alert:
    assert_equal(len(alerts), 1)
    return alerts[0].copy()


def _subject(kind: Kind, host: String, group: String) -> Subject:
    return Subject.of(kind, host=host, group=group)


# Proves: a host whose turn is stored halted raises one `maintenance_halted`, critical, about that host in the group its turn took it
# in, whose message names the host, the run, the group and the reason its daemon gave, says that the host stays cordoned and its group
# starts no further host, and names what an operator does; a host at any other step of the same run raises none, and two halted hosts
# raise one each.
# Catches: an alert for a host that is merely in its turn, one that leaves out the daemon's reason or the run, and two hosts of a run
# folded into one alert.
def test_a_halted_turn_raises_a_critical_alert_naming_the_host_the_run_the_group_and_the_reason() raises:
    var hosts = List[RunHost]()
    hosts.append(_halted("h1", "alpha", "apply linux: exit 1"))
    hosts.append(_turn("h2", "alpha", Step.APPLYING))
    hosts.append(_turn("h3", "alpha", Step.DONE))
    hosts.append(_turn("h4", "alpha", Step.WAITING))
    hosts.append(_turn("h5", "alpha", Step.DEFERRED))
    var run = run_of("run-1", hosts^)
    var one = _derived(_runs(run.copy()))
    assert_equal(len(one), 1)
    assert_true(
        one[0]
        == Alert(
            _subject(Kind.MAINTENANCE_HALTED, "h1", "alpha"),
            "h1 halted in its turn of maintenance run run-1, in host group alpha: its daemon said \"apply linux: exit 1\""
            + String(_HALTED_TAIL),
            Said(),
        )
    )
    assert_true(Kind.MAINTENANCE_HALTED.severity() == AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL))

    run.hosts.append(_halted("h6", "beta", "reboot: exit 2"))
    var alerts = _derived(_runs(run^))
    assert_equal(len(alerts), 2)
    assert_equal(alerts[0].subject.host, "h1")
    assert_equal(alerts[0].subject.group, "alpha")
    assert_equal(alerts[1].subject.host, "h6")
    assert_equal(alerts[1].subject.group, "beta")


# Proves: a halted host whose daemon gave no reason, and one in no host group, are told so in their messages, and the alert's group is
# empty.
# Catches: a message that prints an empty quotation for a missing reason, or `in host group ` for a host the run took in no group.
def test_a_halted_turn_with_no_reason_and_no_group_says_so() raises:
    var hosts = List[RunHost]()
    hosts.append(_halted("h1", "", ""))
    var alert = _one(_derived(_runs(run_of("run-2", hosts^))))
    assert_true(
        alert
        == Alert(
            _subject(Kind.MAINTENANCE_HALTED, "h1", ""),
            "h1 halted in its turn of maintenance run run-2, in no host group: its daemon gave no reason" + String(_HALTED_TAIL),
            Said(),
        )
    )


def _said(queued: Optional[Act]) raises -> String:
    var held = _halted("h1", "alpha", "x")
    held.queued = queued.copy()
    var hosts = List[RunHost]()
    hosts.append(held^)
    return _one(_derived(_runs(run_of("run-3", hosts^)))).message


# Proves: a halted turn with an act queued for its daemon says that the retry, or the put back, is sent to it, and one with none says
# nothing of it.
# Catches: an alert that goes on telling the operator to act after the act is queued, or one that names the other act.
def test_a_halted_turn_with_an_act_queued_says_the_act_is_sent_to_its_daemon() raises:
    var plain = (
        "h1 halted in its turn of maintenance run run-3, in host group alpha: its daemon said \"x\"" + String(_HALTED_TAIL)
    )
    assert_equal(_said(Optional[Act]()), plain)
    assert_equal(_said(Optional[Act](Act.RETRY)), plain + "; a retry is sent to its daemon")
    assert_equal(_said(Optional[Act](Act.PUT_BACK)), plain + "; a put back is sent to its daemon")


# Proves: a host whose turn is stored not back raises one `maintenance_not_back`, critical, whose message names the host, the run, the
# group and when the step was stored, says that it stays cordoned and its group starts no further host and that its turn goes on when it
# reports again; a host rebooting raises none.
# Catches: a not-back alert for a host that is only rebooting, one raised as a halt, and a message that does not say the turn resumes
# when the host returns.
def test_a_turn_stored_not_back_raises_a_critical_alert_and_a_rebooting_one_none() raises:
    var hosts = List[RunHost]()
    hosts.append(_turn("h1", "alpha", Step.NOT_BACK))
    hosts.append(_turn("h2", "alpha", Step.REBOOTING))
    var alert = _one(_derived(_runs(run_of("run-4", hosts^))))
    assert_true(
        alert
        == Alert(
            _subject(Kind.MAINTENANCE_NOT_BACK, "h1", "alpha"),
            (
                "h1 did not come back in its turn of maintenance run run-4, in host group alpha: it was rebooting and stayed silent"
                " past its group's return_secs, as noted at unix "
                + String(UNIX)
                + "; it stays cordoned (its hold file keeps it so), no further host of its group starts in the run, and its turn"
                " goes on when it reports again"
            ),
            Said(),
        )
    )
    assert_true(Kind.MAINTENANCE_NOT_BACK.severity() == AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL))


# Proves: a turn that has moved on from halted and from not back (checking, done, deferred, not reached) raises neither alert: each
# stands only while the stored step is its own.
# Catches: an alert that outlives the step that raised it.
def test_a_turn_that_moved_on_raises_neither_alert() raises:
    var steps = List[Step]()
    steps.append(Step.WAITING)
    steps.append(Step.STAGING)
    steps.append(Step.DRAINING)
    steps.append(Step.APPLYING)
    steps.append(Step.REBOOTING)
    steps.append(Step.CHECKING)
    steps.append(Step.PUTTING_BACK)
    steps.append(Step.DONE)
    steps.append(Step.DEFERRED)
    steps.append(Step.NOT_REACHED)
    steps.append(Step.SKIPPED)
    var hosts = List[RunHost]()
    for n in range(len(steps)):
        hosts.append(_turn("h" + String(n), "alpha", steps[n]))
    assert_equal(len(_derived(_runs(run_of("run-5", hosts^)))), 0)


# Proves: a host held halted by a repair run raises `maintenance_halted` in words of the cordon: cordoned for repair by the run, in
# its group, with what its daemon said, held until an operator repairs it and puts it back with notes; a put back queued says so.
# Catches: an alert that tells the operator to retry or cancel a repair run (both refused).
def test_a_host_held_for_repair_is_told_cordoned_until_put_back_with_notes() raises:
    var hosts = List[RunHost]()
    hosts.append(_halted("h1", "alpha", "held_for_repair"))
    var run = run_of("run-7", hosts^)
    run.kinds = of_kinds(RunKind.REPAIR)
    run.host_group = String()
    var tail = String(
        "; it stays drained and cordoned, and is ordered nothing, until an operator repairs it and puts it back with"
        " Maintenance.PutBack, with notes on what was done"
    )
    var alert = _one(_derived(_runs(run.copy())))
    assert_true(
        alert
        == Alert(
            _subject(Kind.MAINTENANCE_HALTED, "h1", "alpha"),
            "h1 is cordoned for repair by maintenance run run-7, in host group alpha: its daemon said \"held_for_repair\"" + tail,
            Said(),
        )
    )
    run.hosts[0].queued = Optional[Act](Act.PUT_BACK)
    assert_equal(_one(_derived(_runs(run^))).message, "h1 is cordoned for repair by maintenance run run-7, in host group alpha: its daemon said \"held_for_repair\"" + tail + "; a put back is sent to its daemon")


# ---- the silent hosts a turn spares ---------------------------------------------------------------------------------------------


def _heard(id: String, seen: Int) raises -> Fleet:
    var fleet = Fleet(0, QUIET_START)
    fleet.note_node(HostId.parse(id), Node("daemon", Platform.LINUX_X86_64, seen))
    return fleet^


def _ops_of(id: String, step: Step) -> OpsState:
    var hosts = List[RunHost]()
    hosts.append(_turn(id, "alpha", step))
    return _ops(_runs(run_of("run-6", hosts^)))


# Proves: a host heard whose last heartbeat is the threshold old raises `silent_host` with the silence and the threshold in its
# message, and not a second before; a host whose turn is stored rebooting or not back raises none, and once its turn ends (stored done)
# while it stays silent it is raised again.
# Catches: a silent-host alert for the quiet of a reboot, which the not-back alert answers, and a host whose turn ended that is never
# reported silent again.
def test_a_host_rebooting_in_its_turn_is_not_silent_until_the_turn_ends() raises:
    var fleet = _heard("h1", 100)
    var none = OpsState()
    assert_equal(len(silent_hosts(fleet, none, 399, 300)), 0)
    var found = silent_hosts(fleet, none, 400, 300)
    assert_equal(len(found), 1)
    assert_true(
        found[0]
        == Alert(Subject.of(Kind.SILENT_HOST, host="h1"), "h1 has not heartbeated for 300 s (the threshold is 300 s)", Said())
    )
    assert_equal(len(silent_hosts(fleet, _ops_of("h1", Step.REBOOTING), 1300, 300)), 0)
    assert_equal(len(silent_hosts(fleet, _ops_of("h1", Step.NOT_BACK), 1300, 300)), 0)
    var again = silent_hosts(fleet, _ops_of("h1", Step.DONE), 1300, 300)
    assert_equal(len(again), 1)
    assert_equal(again[0].message, "h1 has not heartbeated for 1200 s (the threshold is 300 s)")
    assert_equal(len(silent_hosts(fleet, _ops_of("h2", Step.REBOOTING), 1300, 300)), 1)


# Proves: a host heard after `now` (the clock read before the beat) is silent for no time, and a host with a turn stored not back in
# any run of several is spared.
# Catches: a silence that wraps below zero, and a spare that reads only the first run.
def test_a_silence_is_never_negative_and_a_turn_of_any_run_spares_its_host() raises:
    var fleet = _heard("h1", 500)
    assert_equal(len(silent_hosts(fleet, OpsState(), 400, 0)), 1)
    assert_equal(silent_hosts(fleet, OpsState(), 400, 0)[0].message, "h1 has not heartbeated for 0 s (the threshold is 0 s)")
    var two = List[Run]()
    var first = List[RunHost]()
    first.append(_turn("h1", "alpha", Step.DONE))
    two.append(run_of("run-a", first^))
    var second = List[RunHost]()
    second.append(_turn("h1", "alpha", Step.NOT_BACK))
    two.append(run_of("run-b", second^))
    assert_equal(len(silent_hosts(fleet, _ops(two^), 400, 0)), 0)


# ---- the note that a rebooting host did not come back ----------------------------------------------------------------------------


def _rebooting(return_secs: UInt64 = 0) raises -> MaintRig:
    """A rig whose host `h1`, with `h2` waiting behind it in the group, is stored rebooting in its turn."""
    var policy = batch_policy(1, 0)
    if return_secs != 0:
        policy.maintenance.value().return_secs = return_secs
    var rig = scheduled(policy^, ids("h1", "h2"))
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", at_step(MaintenanceStep.MAINTENANCE_STEP_REBOOTING))
    assert_true(turn_of(rig, "h1").step == Step.REBOOTING)
    return rig^


def _heard_at(rig: MaintRig) raises -> Int:
    return rig.farm.world.rig.c.core.fleet_state().fleet.node(HostId.parse("h1")).value().seen


def _stored(rig: MaintRig, host: String) raises -> Step:
    return turn_of(rig, host).step


# Proves: a Linux host stored rebooting that has been silent for 1199 seconds (the default `return_secs`, 1200, less one) is left
# rebooting and written nothing; at 1200 seconds the note stores its turn not back, as of the unix time now, with one `maintenance_step`
# entry by the coordinator naming the host, its group and the run, and the alert follows from what is stored; a second note writes
# nothing more.
# Catches: a host marked a second early or late, an alert raised without the step stored (so no other coordinator would see it), and an
# entry written at every observation.
def test_a_linux_host_rebooting_is_not_back_at_exactly_its_return_secs_of_silence() raises:
    var rig = _rebooting()
    var heard = _heard_at(rig)
    rig.farm.world.rig.at(heard + 1_199)
    var audited = len(rig.audit())
    note_not_back(rig.farm.world.rig.c.core)
    assert_true(_stored(rig, "h1") == Step.REBOOTING)
    assert_equal(len(not_back(rig.ops())), 0)
    assert_equal(len(rig.audit()), audited)

    rig.farm.world.rig.at(heard + 1_200)
    var unix = rig.farm.world.rig.c.core.ops.unix_now()
    note_not_back(rig.farm.world.rig.c.core)
    assert_true(_stored(rig, "h1") == Step.NOT_BACK)
    var alert = _one(not_back(rig.ops()))
    assert_equal(alert.subject.host, "h1")
    assert_equal(alert.subject.group, String(GROUP))
    assert_true(String("maintenance run " + String(RUN) + ", ") in alert.message)
    assert_equal(turn_of(rig, "h1").since_unix, unix)
    var entries = rig.audit()
    assert_equal(len(entries), audited + 1)
    ref entry = entries[audited]
    assert_equal(entry.by, "coordinator")
    assert_equal(entry.action, "maintenance_step")
    assert_equal(entry.node_id.value(), "h1")
    assert_equal(entry.host_group.value(), String(GROUP))
    assert_equal(entry.reason.value(), "run " + String(RUN) + " not_back")

    note_not_back(rig.farm.world.rig.c.core)
    assert_equal(len(rig.audit()), audited + 1)


# Proves: a host the fleet knows as a Mac is held to the Mac's default `return_secs`, 3600: not back at 3600 seconds of silence and not
# at the Linux default of 1200 or at 3599.
# Catches: one default for every platform, which marks a Mac that is still installing its update not back after twenty minutes.
def test_a_mac_rebooting_is_not_back_at_the_macs_default_not_the_linux_one() raises:
    var rig = _rebooting()
    _ = tell_as(rig, "h1", at_step(MaintenanceStep.MAINTENANCE_STEP_REBOOTING), platform=Platform.DARWIN_ARM64)
    var heard = _heard_at(rig)
    for silent in [1_200, 3_599]:
        rig.farm.world.rig.at(heard + silent)
        note_not_back(rig.farm.world.rig.c.core)
        assert_true(_stored(rig, "h1") == Step.REBOOTING, "at " + String(silent))
    rig.farm.world.rig.at(heard + 3_600)
    note_not_back(rig.farm.world.rig.c.core)
    assert_true(_stored(rig, "h1") == Step.NOT_BACK)


# Proves: a group that names its own `return_secs` (600) has its hosts marked not back at that many seconds of silence, not at the
# platform's default.
# Catches: a group's `return_secs` that is read for the order and ignored by the alert.
def test_a_groups_own_return_secs_decides_when_its_host_is_not_back() raises:
    var rig = _rebooting(600)
    var heard = _heard_at(rig)
    rig.farm.world.rig.at(heard + 599)
    note_not_back(rig.farm.world.rig.c.core)
    assert_true(_stored(rig, "h1") == Step.REBOOTING)
    rig.farm.world.rig.at(heard + 600)
    note_not_back(rig.farm.world.rig.c.core)
    assert_true(_stored(rig, "h1") == Step.NOT_BACK)


# Proves: a host stored rebooting that the coordinator has not heard since it started is judged by its silence since the fleet's
# start, at the larger of the platforms' defaults because its platform is unknown: not back at 3600 seconds after the start and not at
# 3599; its turn is audited with no group when the run took it in none.
# Catches: a host never heard that is marked at the first observation (the coordinator has had no time to hear it), one that is never
# marked, and one marked at the Linux default while it may be a Mac.
def test_a_rebooting_host_never_heard_is_not_back_after_the_larger_return_secs_since_the_start() raises:
    var rig = MaintRig()
    var hosts = List[RunHost]()
    hosts.append(host_at("ghost", "", Step.REBOOTING, UNIX, of_kinds(RunKind.LINUX)))
    rig.seed_runs(_runs(run_of("run-x", hosts^)))
    var started = rig.farm.world.rig.c.core.fleet_state().fleet.started()
    var audited = len(rig.audit())
    for silent in [1_200, 3_599]:
        rig.farm.world.rig.at(started + silent)
        note_not_back(rig.farm.world.rig.c.core)
        assert_true(_stored(rig, "ghost") == Step.REBOOTING, "at " + String(silent))
    rig.farm.world.rig.at(started + 3_600)
    note_not_back(rig.farm.world.rig.c.core)
    var alert = _one(not_back(rig.ops()))
    assert_equal(alert.subject.host, "ghost")
    assert_equal(alert.subject.group, "")
    assert_true(String("in no host group") in alert.message)
    var entries = rig.audit()
    assert_equal(len(entries), audited + 1)
    assert_equal(entries[audited].node_id.value(), "ghost")
    assert_false(Bool(entries[audited].host_group))
    assert_equal(entries[audited].reason.value(), "run run-x not_back")


# Proves: nothing is read or written while no turn is stored rebooting, however long the hosts have been silent.
# Catches: a note that writes an entry at every observation of a fleet with no reboot in its turn.
def test_nothing_is_stored_when_no_turn_is_rebooting() raises:
    var rig = MaintRig()
    var audited = len(rig.audit())
    rig.farm.world.rig.at(100_000)
    note_not_back(rig.farm.world.rig.c.core)
    assert_equal(len(rig.audit()), audited)


# Proves: a not-back mark the store refuses leaves the turn rebooting and raises nothing; once the store takes writes again the next
# note stores it and the alert follows.
# Catches: an alert raised for a step that was not stored, and a refusal that is remembered and never tried again.
def test_a_not_back_mark_the_store_refuses_is_made_again_at_the_next_attempt() raises:
    var rig = _rebooting()
    var heard = _heard_at(rig)
    rig.farm.world.rig.at(heard + 1_200)
    rig.farm.world.rig.fake.fail()
    note_not_back(rig.farm.world.rig.c.core)
    assert_true(_stored(rig, "h1") == Step.REBOOTING)
    assert_equal(len(not_back(rig.ops())), 0)
    rig.farm.world.rig.fake.heal()
    note_not_back(rig.farm.world.rig.c.core)
    assert_true(_stored(rig, "h1") == Step.NOT_BACK)
    assert_equal(len(not_back(rig.ops())), 1)


# Proves: a turn that another coordinator moved on (its host reported checking) between the read of the silent hosts and the change is
# left as it is: no step is overwritten and no entry written.
# Catches: a stale not-back mark written over a host that came back in the meantime.
def test_a_turn_that_moved_on_meanwhile_is_not_marked_not_back() raises:
    var rig = _rebooting()
    var heard = _heard_at(rig)
    rig.farm.world.rig.at(heard + 1_200)
    var audited = len(rig.audit())
    var gone = not_back_gone(rig.farm.world.rig.c.core)
    assert_equal(len(gone), 1)
    var rival = rig.ops()
    rival.maintenance_runs[0].hosts[0].step = Step.CHECKING
    rig.farm.world.rig.c.core.ops.interleave(rival^)
    mark_not_back(rig.farm.world.rig.c.core, gone)
    assert_true(_stored(rig, "h1") == Step.CHECKING)
    assert_equal(len(rig.audit()), audited)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
