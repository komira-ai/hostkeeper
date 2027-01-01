# =============================================================================
# test_maintenance_repair_end.mojo -- a repair turn that never drained: its daemon's refusal of the order, and its end by an operator's
# put back (service_maintain.mojo, decide_maintenance_fold.mojo, maintenance_operator.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/maintenance_repair_end_tests.rs (docs/design/host-health-alerts.md, section 6), the repair run
# seeded as the coordinator's cordon stores it and started by real heartbeats over `MaintainSeams`:
# a_refused_repair_order_is_shown_refused_until_the_daemon_takes_it,
# a_refusal_marks_only_the_staging_turn_of_its_order_within_the_reasons_bound,
# a_repair_turn_that_never_drained_is_put_back_at_once, a_repair_put_back_before_it_drained_is_sent_once_its_daemon_halts and
# a_turn_of_another_run_that_has_not_halted_is_not_put_back (5 of 6). The sixth,
# a_staging_turn_with_a_reason_is_refused_and_an_early_put_back_ends_it, is ported by M1 as a_turn_shows_refused_only_while_it_stages_with_a_reason
# and a_put_back_before_a_drain_ends_the_turn_and_is_sent_once_halted in test_maintenance_runs_ids.mojo.
# Differences: the Rust compares the run as `Get` shows it by whole messages; here by the step and the reason of the host's row.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import (
    MaintainAction,
    MaintainRefusal,
    MaintenanceKind,
    MaintenanceReport,
    MaintenanceStep,
)
from hostkeeper_proto.operator_maintenance import MaintenanceHostStep, MaintenanceRefusal

from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Run, RunHost, Step

from hostkeeper_coordinator_fleet.bridge import marks_of
from hostkeeper_coordinator_fleet.orders import Order

from hostkeeper_coordinator_groups.testing_host_groups import operator_entry

from hostkeeper_coordinator_maintenance.maintenance_runs import NOT_DRAINED
from hostkeeper_coordinator_maintenance.maintenance_service import host_proto
from hostkeeper_coordinator_maintenance.testing_calls import (
    GROUP,
    MaintRig,
    UNIX,
    batch_policy,
    host_at,
    linux,
    of_kinds,
    run_of,
    same_proto,
)
from hostkeeper_coordinator_maintenance.testing_engine import at_record, linux_report, maintain_id, tell

comptime REPAIR = "run-1900000000-2"
comptime REPAIR_ORDER = "maintain-run-1900000000-2"
comptime DETAIL = "hello: the manifest cannot be read: target.json is not an entry: hello/0.1.92 holds no target.json"
comptime NOTES = "the host never drained; nothing was repaired"
comptime _S = MaintenanceStep


def _repair_of(host: String, step: Step) -> Run:
    """The repair run `REPAIR` of `host` of `GROUP`, its turn at `step`, as the coordinator's cordon stores it."""
    var rows = List[RunHost]()
    rows.append(host_at(host, String(GROUP), step, 0, of_kinds(Kind.REPAIR)))
    var run = run_of(String(REPAIR), rows^)
    run.kinds = of_kinds(Kind.REPAIR)
    run.host_ids = List[String]()
    run.host_ids.append(host)
    run.host_group = String()
    run.drain_deadline_secs = Optional[UInt64](0)
    run.take_last_host = True
    run.by = "coordinator"
    return run^


def _waiting_repair() raises -> MaintRig:
    """The group `GROUP` with h1 and h2 (each heard), h1 waiting in `REPAIR`."""
    var rig = MaintRig()
    rig.put_group(String(GROUP), batch_policy(1, 0))
    rig.member(String(GROUP), "h1")
    rig.member(String(GROUP), "h2")
    var more = List[Run]()
    more.append(_repair_of("h1", Step.WAITING))
    rig.seed_runs(more^)
    return rig^


def _said(
    record: Optional[Tuple[Int, String]] = Optional[Tuple[Int, String]](),
    refused: Optional[MaintainRefusal] = Optional[MaintainRefusal](),
) -> MaintenanceReport:
    """The report of a daemon that lists `repair` on demand, reports `record` (the step of its run record of `REPAIR` taken by
    `REPAIR_ORDER`, with the reason) and `refused`."""
    var report = linux_report()
    report.on_demand.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REPAIR))
    if record:
        report = at_record(report^, String(REPAIR), String(REPAIR_ORDER), record.value()[0], List[MaintenanceKind](), record.value()[1])
    report.refused = refused.copy()
    return report^


def _refusal(run: String, order_id: String, detail: String) -> MaintainRefusal:
    return MaintainRefusal(run, order_id, 1, "release_unreadable", detail)


def _ordered_repair() raises -> MaintRig:
    """`_waiting_repair` with h1 sent the repair's order, its turn staging."""
    var rig = _waiting_repair()
    var order = tell(rig, "h1", _said())
    assert_equal(maintain_id(order).value(), String(REPAIR_ORDER))
    assert_true(_turn(rig).step == Step.STAGING)
    return rig^


def _turn(rig: MaintRig) raises -> RunHost:
    """h1's turn of `REPAIR`."""
    var held = rig.runs()
    for r in range(len(held)):
        if held[r].id == REPAIR:
            return held[r].hosts[0].copy()
    raise Error("the repair run is gone")


def _now(rig: MaintRig) raises -> UInt64:
    return rig.farm.world.rig.c.core.ops.unix_now()


def _later(mut rig: MaintRig, secs: UInt64) raises:
    rig.farm.world.rig.unix.set(_now(rig) + secs)


def _cordoned(rig: MaintRig) raises -> Bool:
    return marks_of(rig.farm.world.rig.c.core.ops.state()).cordoned_for_repair.contains("h1")


# Proves: a daemon that refuses the repair's order (`release_unreadable`, in `MaintenanceReport.refused`) has its turn kept staging with
# the reason `release_unreadable: <detail>`, since the heartbeat that reported it, shown `refused` by `Get`, audited once
# `maintenance_step` as `run <id> refused`; the host stays cordoned and is sent the same order again; the same refusal again stores
# nothing, a refusal with other words keeps the time the refusal began; the heartbeat whose daemon reports the order's record clears the
# refusal, and a refusal still carried next to that record changes nothing.
# Catches: a refusal left in the daemon's log, so a turn shows staging for ever, one that stops the order being sent, and one kept once
# the daemon took the order.
def test_a_refused_repair_order_is_shown_refused_until_the_daemon_takes_it() raises:
    var rig = _ordered_repair()
    var audited = len(rig.audit())
    _later(rig, 60)
    var refused_at = _now(rig)
    var again = tell(rig, "h1", _said(refused=Optional[MaintainRefusal](_refusal(REPAIR, REPAIR_ORDER, DETAIL))))
    assert_equal(maintain_id(again).value(), String(REPAIR_ORDER), "the order is sent again")
    var words = "release_unreadable: " + String(DETAIL)
    var held = _turn(rig)
    assert_true(held.step == Step.STAGING)
    assert_equal(held.reason, words)
    assert_equal(held.since_unix, refused_at)
    assert_true(_cordoned(rig))
    var shown = rig.get(String(REPAIR)).hosts.copy()
    assert_true(same_proto(shown[0], host_proto(held)))
    assert_equal(shown[0].step.value, MaintenanceHostStep.MAINTENANCE_HOST_STEP_REFUSED)
    assert_equal(shown[0].reason, words)
    var entries = rig.farm.world.audit_after(audited)
    assert_equal(len(entries), 1)
    assert_equal(entries[0].action, "maintenance_step")
    assert_equal(entries[0].node_id.value(), "h1")
    assert_equal(entries[0].reason.value(), "run " + String(REPAIR) + " refused")

    var before = rig.runs()
    again = tell(rig, "h1", _said(refused=Optional[MaintainRefusal](_refusal(REPAIR, REPAIR_ORDER, DETAIL))))
    assert_equal(maintain_id(again).value(), String(REPAIR_ORDER))
    assert_equal(_turn(rig).reason, words, "the same refusal stores nothing")

    _later(rig, 60)
    _ = tell(rig, "h1", _said(refused=Optional[MaintainRefusal](_refusal(REPAIR, REPAIR_ORDER, "busy now"))))
    held = _turn(rig)
    assert_equal(held.reason, "release_unreadable: busy now")
    assert_equal(held.since_unix, refused_at)

    _later(rig, 60)
    var taken = tell(rig, "h1", _said(Optional[Tuple[Int, String]]((_S.MAINTENANCE_STEP_WAITING, String()))))
    assert_false(Bool(maintain_id(taken)), "the order's record is reported")
    held = _turn(rig)
    assert_true(held.step == Step.STAGING)
    assert_equal(held.reason, "")
    assert_equal(held.since_unix, _now(rig))
    assert_equal(rig.get(String(REPAIR)).hosts[0].step.value, MaintenanceHostStep.MAINTENANCE_HOST_STEP_STAGING)

    _ = tell(
        rig,
        "h1",
        _said(
            Optional[Tuple[Int, String]]((_S.MAINTENANCE_STEP_WAITING, String())),
            Optional[MaintainRefusal](_refusal(REPAIR, REPAIR_ORDER, DETAIL)),
        ),
    )
    held = _turn(rig)
    assert_equal(held.reason, "", "the record is the daemon's word on the turn")
    assert_true(held.step == Step.STAGING)


# Proves: a refusal is folded only into the staging turn of the order it names: one of another run, of an earlier order of the run, of a
# host the run does not hold, or of a turn that has moved on (draining, by its record) changes nothing; and a refusal's words are cut to
# the 256 bytes of a turn's reason at a character's boundary.
# Catches: a stale refusal that marks the turn refused, a turn taken back from draining by one, and a reason over the operator API's bound.
def test_a_refusal_marks_only_the_staging_turn_of_its_order_within_the_reasons_bound() raises:
    var rig = _ordered_repair()
    var stale = List[MaintainRefusal]()
    stale.append(_refusal("run-1900000000-9", REPAIR_ORDER, DETAIL))
    stale.append(_refusal(REPAIR, "maintain-run-1900000000-2-2", DETAIL))
    for i in range(len(stale)):
        _ = tell(rig, "h1", _said(refused=Optional[MaintainRefusal](stale[i].copy())))
        assert_equal(_turn(rig).reason, "")
    _ = tell(rig, "h2", _said(refused=Optional[MaintainRefusal](_refusal(REPAIR, REPAIR_ORDER, DETAIL))))
    assert_equal(_turn(rig).reason, "", "h2 is not in the repair run")

    var long = String("x") * 235 + "é"
    _ = tell(rig, "h1", _said(refused=Optional[MaintainRefusal](_refusal(REPAIR, REPAIR_ORDER, long))))
    var held = _turn(rig)
    assert_equal(held.reason, "release_unreadable: " + String("x") * 235)
    assert_equal(held.reason.byte_length(), 255)

    _ = tell(rig, "h1", _said(Optional[Tuple[Int, String]]((_S.MAINTENANCE_STEP_DRAINING, String()))))
    assert_true(_turn(rig).step == Step.DRAINING)
    _ = tell(
        rig,
        "h1",
        _said(
            Optional[Tuple[Int, String]]((_S.MAINTENANCE_STEP_DRAINING, String())),
            Optional[MaintainRefusal](_refusal(REPAIR, REPAIR_ORDER, DETAIL)),
        ),
    )
    assert_true(_turn(rig).step == Step.DRAINING)
    assert_equal(_turn(rig).reason, "")


# Proves: `PutBack` with notes of a repair turn that has not drained (waiting, staging, or staging and refused) ends it at once: done,
# since now, with the reason `put back before it drained` and a put back queued under try 2; it is audited `maintenance_put_back` with
# the notes followed by `run <id>`, and the notes are written to the host's log; the host is no longer cordoned, and its next heartbeat
# is sent no `maintain`.
# Catches: a repair turn whose daemon cannot take the order left cordoned for good, and one ended without the operator's notes in the
# audit and the host's log.
def test_a_repair_turn_that_never_drained_is_put_back_at_once() raises:
    var labels: List[String] = ["waiting", "staging", "refused"]
    var held_steps: List[Step] = [Step.WAITING, Step.STAGING, Step.STAGING]
    var reasons: List[String] = ["", "", "release_unreadable: hello"]
    var tries: List[UInt64] = [0, 1, 1]
    for i in range(3):
        var rig = MaintRig()
        rig.put_group(String(GROUP), batch_policy(1, 0))
        rig.member(String(GROUP), "h1")
        var run = _repair_of("h1", held_steps[i])
        run.hosts[0].reason = reasons[i]
        run.hosts[0].order_try = tries[i]
        var more = List[Run]()
        more.append(run^)
        rig.seed_runs(more^)
        assert_equal(_cordoned(rig), held_steps[i] == Step.STAGING, labels[i])
        _later(rig, 60)
        var audited = len(rig.audit())

        var answered = rig.put_back(String(REPAIR), "h1", String(NOTES))
        var held = _turn(rig)
        assert_true(held.step == Step.DONE, labels[i])
        assert_equal(held.reason, String(NOT_DRAINED), labels[i])
        assert_equal(held.since_unix, _now(rig), labels[i])
        assert_true(held.queued.value() == Act.PUT_BACK, labels[i])
        assert_equal(held.order_try, 2, labels[i])
        assert_true(same_proto(answered.host.value(), host_proto(held)), labels[i])
        var entries = rig.farm.world.audit_after(audited)
        assert_equal(len(entries), 1, labels[i])
        assert_equal(entries[0].action, "maintenance_put_back", labels[i])
        assert_equal(entries[0].node_id.value(), "h1", labels[i])
        assert_equal(entries[0].reason.value(), String(NOTES) + " run " + String(REPAIR), labels[i])
        var notes = rig.notes.of("h1")
        assert_equal(len(notes), 1, labels[i])
        assert_equal(notes[0].message, String(NOTES), labels[i])
        assert_equal(notes[0].raw, "put_back " + String(REPAIR), labels[i])
        assert_false(_cordoned(rig), labels[i])
        assert_false(Bool(maintain_id(tell(rig, "h1", _said()))), labels[i])
        var after = _turn(rig)
        assert_true(after.step == Step.DONE, labels[i])
        assert_equal(after.reason, held.reason, labels[i])
        assert_equal(after.order_try, held.order_try, labels[i])


# Proves: a repair turn put back before it drained whose daemon took the order after all goes on from the daemon's report: draining,
# cordoned again, the put back still queued; at the heartbeat that reports it halted the host is sent the `PUT_BACK` of the one kind
# `repair` under the put back's try; the heartbeat that reports it done ends it, the put back no longer queued and the host not cordoned.
# Catches: a host drained by a repair the coordinator shows done (and orders packages to), and a put back the operator gave that is never
# sent, which would leave the host halted for good.
def test_a_repair_put_back_before_it_drained_is_sent_once_its_daemon_halts() raises:
    var rig = _ordered_repair()
    _ = rig.put_back(String(REPAIR), "h1", String(NOTES))
    assert_true(_turn(rig).step == Step.DONE)

    _ = tell(rig, "h1", _said(Optional[Tuple[Int, String]]((_S.MAINTENANCE_STEP_DRAINING, String()))))
    var held = _turn(rig)
    assert_true(held.step == Step.DRAINING)
    assert_true(held.queued.value() == Act.PUT_BACK)
    assert_equal(held.order_try, 2)
    assert_true(_cordoned(rig))

    var order = tell(rig, "h1", _said(Optional[Tuple[Int, String]]((_S.MAINTENANCE_STEP_HALTED, String("held_for_repair")))))
    assert_true(Bool(order))
    assert_equal(order.value().order_id, String(REPAIR_ORDER))
    assert_equal(order.value().order_try, 2)
    ref maintain = order.value().maintain.value()
    assert_equal(maintain.action.value, MaintainAction.MAINTAIN_ACTION_PUT_BACK)
    assert_equal(len(maintain.kinds), 1)
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_REPAIR)
    assert_true(_turn(rig).step == Step.HALTED)

    _ = tell(rig, "h1", _said(Optional[Tuple[Int, String]]((_S.MAINTENANCE_STEP_DONE, String()))))
    held = _turn(rig)
    assert_true(held.step == Step.DONE)
    assert_false(Bool(held.queued))
    assert_false(_cordoned(rig))


# Proves: `PutBack` of a turn of a run that is not a repair, waiting or staging (refused or not), is `not_halted` and changes nothing.
# Catches: an operator's run whose turn an early put back marks done without its update.
def test_a_turn_of_another_run_that_has_not_halted_is_not_put_back() raises:
    var rig = MaintRig()
    rig.put_group(String(GROUP), batch_policy(1, 0))
    rig.member(String(GROUP), "h1")
    var held_steps: List[Step] = [Step.WAITING, Step.STAGING, Step.STAGING]
    var reasons: List[String] = ["", "", "busy: another turn"]
    for i in range(3):
        var run = _repair_of("h1", held_steps[i])
        run.kinds = of_kinds(Kind.LINUX)
        run.hosts[0].reason = reasons[i]
        var held = List[Run]()
        held.append(run^)
        rig.store_runs(held^)
        var before = rig.snapshot()
        var refused = False
        try:
            _ = rig.put_back(String(REPAIR), "h1", String(NOTES))
        except why:
            refused = why.number == MaintenanceRefusal.MAINTENANCE_REFUSAL_NOT_HALTED
        assert_true(refused, reasons[i])
        assert_true(rig.snapshot().same(before))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
