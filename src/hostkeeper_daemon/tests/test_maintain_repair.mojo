# =============================================================================
# test_maintain_repair.mojo -- a repair turn through `Daemon.order` (docs/design/host-health-alerts.md section 6): the
# coordinator's `maintain` of the kind `repair` drains every service that names a `drain` and launches no step of the maintenance
# hook; the turn then stands halted `held_for_repair`, which the heartbeat reports, across a restart of the daemon, until a
# `PUT_BACK` resumes the drained services in reverse and ends it done; a `RETRY` of it is refused and changes nothing.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/maintain_operator/repair.rs, all 7 of its tests, on the rig's scripted launcher:
#   * test_a_repair_order_drains_each_service_and_holds_the_host_for_repair: `alpha` then `beta` drained and nothing else, a halt
#     `held_for_repair`, the record at the apply with both drained, nothing applied, no halt written. Catches a repair turn that
#     stages, applies or checks, or is not held once drained.
#   * test_the_heartbeat_reports_a_held_repair_turn_halted_held_for_repair: the run state is HALTED, `held_for_repair`, nothing
#     applied, and the wire's word of the kind is REPAIR. Catches a held repair turn reported as anything but halted.
#   * test_a_repair_order_with_nothing_to_drain_holds_the_host_at_once: nothing launched, held. Catches a host with nothing to drain
#     whose repair turn launches anything, or ends.
#   * test_a_held_repair_turn_stays_held_across_a_restart_of_the_daemon: a new daemon resumes nothing, a resend answers the same halt
#     as a resend and launches nothing, another `maintain` is `busy`, the run state is still held. Catches a cordon lifted by a
#     restart.
#   * test_a_put_back_of_a_held_repair_turn_resumes_in_reverse_and_ends_done: PUT_BACK try 2 launches `beta`'s then `alpha`'s
#     `resume`, answers done; nothing drained, try 2, note `held_for_repair`. Catches a put back that does not resume in reverse,
#     keeps the old try, drops the note, or does not end done.
#   * test_a_retry_of_a_repair_turn_is_refused_and_changes_nothing: RETRY try 2 is `invalid_order` word for word, nothing launched,
#     the record as it was. Catches a retry that lifts a repair cordon.
#   * test_a_repair_turn_whose_drain_defers_halts_and_resumes_nothing: `beta`'s drain exits 75; the turn halts with the drain's
#     reason, no `resume`, no hook step, both drained. Catches a repair drain that defers and is put back as a deferral is.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintainAction, MaintenanceKind, MaintenanceStep
from hostkeeper_steps.maintenance_record import HELD_FOR_REPAIR, Kind as RecordKind, MaintenanceRecord, RunStep

from hostkeeper_daemon_maintenance.run_state import run_state, wire_kind
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import halted, halted_resent, succeeded
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_launcher_maintain import launched
from hostkeeper_daemon.testing_maintain import (
    ORDER,
    RUN,
    acting_over,
    assert_nothing_driven,
    assert_record,
    host,
    kinds_of,
    launched_after,
    maintain,
    order_of,
    plain,
    record,
    strings,
    terms,
)
from hostkeeper_daemon.testing_rig import PlainRig

comptime _REPAIR = MaintenanceKind.MAINTENANCE_KIND_REPAIR


def _repair() -> List[MaintenanceKind]:
    return kinds_of(_REPAIR)


# Runs the repair turn of `ORDER` try 1 on `rig`, which must end held for repair; its record.
def _held(rig: PlainRig) raises -> MaintenanceRecord:
    assert_equal(rig.daemon().order(maintain(_repair())), halted(String(HELD_FOR_REPAIR)))
    return record(rig).value().copy()


# Proves a repair order drains `alpha` then `beta` and launches nothing else, answers a halt `held_for_repair`, and its record
# stands at the apply with both services drained, nothing applied and no halt written. Catches a repair turn that stages, applies
# or checks, or is not held once drained.
def test_a_repair_order_drains_each_service_and_holds_the_host_for_repair() raises:
    var rig = host("maintain-repair-drains")
    var rec = _held(rig)
    assert_equal(launched(rig.launcher), strings("alpha drain", "beta drain"))
    assert_equal(len(rec.kinds), 1)
    assert_true(rec.kinds[0].kind == RecordKind.repair())
    assert_false(rec.kinds[0].applied)
    assert_true(rec.step == RunStep.apply())
    assert_false(Bool(rec.halted))
    assert_equal(len(rec.drained), 2)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the heartbeat's run state of a held repair turn is HALTED with the reason `held_for_repair` and no kind applied, and the
# wire's word of the kind is REPAIR. Catches a held repair turn reported as anything but halted, or with another reason.
def test_the_heartbeat_reports_a_held_repair_turn_halted_held_for_repair() raises:
    var rig = host("maintain-repair-report")
    var state = run_state(_held(rig))
    assert_equal(state.run_id, String(RUN))
    assert_equal(state.order_id, String(ORDER))
    assert_equal(state.step.value, MaintenanceStep.MAINTENANCE_STEP_HALTED)
    assert_equal(state.halted_reason, String(HELD_FOR_REPAIR))
    assert_equal(len(state.applied), 0)
    assert_equal(wire_kind(RecordKind.repair()).value, _REPAIR)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a host with nothing to drain is held at once and launches nothing. Catches a host with nothing to drain whose repair turn
# launches anything, or ends.
def test_a_repair_order_with_nothing_to_drain_holds_the_host_at_once() raises:
    var rig = PlainRig.new("maintain-repair-lone", NoHook())
    plain(rig, "alpha", "1.0.0")
    _ = _held(rig)
    assert_equal(len(launched(rig.launcher)), 0)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a daemon started again resumes nothing of the held turn, a resend of the order answers the same halt as a resend and
# launches nothing, another `maintain` is refused `busy`, and the run state still says halted `held_for_repair`. Catches a cordon
# lifted by a restart.
def test_a_held_repair_turn_stays_held_across_a_restart_of_the_daemon() raises:
    var rig = host("maintain-repair-restart")
    _ = _held(rig)
    var before = len(launched(rig.launcher))
    var restarted = rig.daemon()
    assert_nothing_driven(restarted.resume_maintenance())
    assert_equal(restarted.order(maintain(_repair())), halted_resent(String(HELD_FOR_REPAIR)))
    var other = order_of("order-2", 1, terms(kinds_of(MaintenanceKind.MAINTENANCE_KIND_LINUX), Optional[UInt64]()))
    var reply = restarted.order(other)
    assert_true(reply.kind == Reply.REFUSED, String(reply))
    assert_true(reply.refusal() == Optional[Refusal](Refusal.BUSY), String(reply))
    assert_equal(len(launched(rig.launcher)), before)
    var state = run_state(record(rig).value())
    assert_equal(state.step.value, MaintenanceStep.MAINTENANCE_STEP_HALTED)
    assert_equal(state.halted_reason, String(HELD_FOR_REPAIR))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves PUT_BACK try 2 of a held repair turn launches `beta`'s then `alpha`'s `resume` and nothing else, answers done, and the
# record ends with nothing drained, try 2 and the note `held_for_repair`. Catches a put back that does not resume every drained
# service in reverse, keeps the old try, drops the note, or does not end done.
def test_a_put_back_of_a_held_repair_turn_resumes_in_reverse_and_ends_done() raises:
    var rig = host("maintain-repair-put-back")
    _ = _held(rig)
    var before = len(launched(rig.launcher))
    var put_back = acting_over(_repair(), MaintainAction.MAINTAIN_ACTION_PUT_BACK, 2)
    assert_equal(rig.daemon().order(put_back), succeeded())
    assert_equal(launched_after(rig, before), strings("beta resume", "alpha resume"))
    var done = record(rig).value().copy()
    assert_true(done.step == RunStep.done())
    assert_equal(done.order_try, UInt64(2))
    assert_equal(len(done.drained), 0)
    assert_equal(done.put_back, Optional[String](String(HELD_FOR_REPAIR)))
    var state = run_state(done)
    assert_equal(state.step.value, MaintenanceStep.MAINTENANCE_STEP_DONE)
    assert_equal(state.halted_reason, "")
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves RETRY try 2 of a held repair turn is refused `invalid_order` word for word, launches nothing and leaves the record as it
# was. Catches a retry that lifts a repair cordon.
def test_a_retry_of_a_repair_turn_is_refused_and_changes_nothing() raises:
    var rig = host("maintain-repair-retry")
    var before = _held(rig)
    var steps = len(launched(rig.launcher))
    var retry = acting_over(_repair(), MaintainAction.MAINTAIN_ACTION_RETRY, 2)
    assert_equal(
        rig.daemon().order(retry),
        Reply.refused(
            Refusal.INVALID_ORDER,
            "the maintenance turn of order order-1 (run run-1) is a repair turn, which is not retried: it is put back",
        ),
    )
    assert_equal(len(launched(rig.launcher)), steps)
    assert_record(rig, before)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a repair turn whose drain defers (exit 75) halts with the drain's reason, launches no `resume` and no hook step, keeps both
# services drained and sets no deferral. Catches a repair turn put back as a deferral of an update is, which would end the cordon
# with no operator.
def test_a_repair_turn_whose_drain_defers_halts_and_resumes_nothing() raises:
    var rig = host("maintain-repair-drain-75")
    rig.launcher.additive_codes("beta", [75])
    assert_equal(rig.daemon().order(maintain(_repair())), halted("drain beta: exit 75"))
    assert_equal(launched(rig.launcher), strings("alpha drain", "beta drain"))
    var rec = record(rig).value().copy()
    assert_equal(rec.halted, Optional[String]("drain beta: exit 75"))
    assert_false(Bool(rec.deferred))
    assert_equal(len(rec.drained), 2)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
