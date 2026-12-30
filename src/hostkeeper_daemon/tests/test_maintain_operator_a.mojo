# =============================================================================
# test_maintain_operator_a.mojo -- an operator's `RETRY` and `PUT_BACK` of a halted turn through `Daemon.order`
# (docs/design/maintenance-updates.md, sections 4.2, 5.4 and 5.7), first half: what each launches and the record each leaves.
# =============================================================================
#
# The port of the first nine tests of crates/hostkeeper-daemon/tests/maintain_operator.rs (the other nine are
# test_maintain_operator_b.mojo), on the rig's scripted launcher, on a host whose `alpha` and `beta` both drain:
#   * test_a_retry_after_a_failed_apply_reruns_the_apply_and_goes_on_to_done: after a failed `cutover`, RETRY try 2 launches
#     `cutover`, `verify` and both `resume`s in reverse; the record holds try 2, the kind applied, no halt and no note, and no
#     `rollback` runs. Catches a retry that re-runs the steps before the failed apply, keeps the old try, or stops after the apply.
#   * test_a_retry_of_a_failed_check_reruns_the_check_alone: after a failed `verify`, RETRY launches `verify` alone of the hook's
#     steps, then both `resume`s. Catches a retry of a failed check that applies the kind again.
#   * test_a_retry_of_a_failed_drain_drains_the_same_service_again: after `beta`'s drain failed, RETRY launches `beta`'s drain again
#     and goes on. Catches a retried drain that drains the next service or puts the drained ones back.
#   * test_a_retry_that_fails_again_halts_again_with_the_new_reason: the retried `verify` exits 2, so the turn halts again with the
#     new reason under try 2, no `resume`, and the report says halted with it. Catches a retry that fails again carrying on or
#     keeping the first reason.
#   * test_a_retry_on_the_boot_its_reboot_was_asked_in_launches_the_cutover_again: on the same boot, RETRY launches the `cutover`
#     again, which asks for the reboot again, and the turn waits (`Running`). Catches a retry that waits for a reboot that never came.
#   * test_a_retry_on_a_new_boot_applies_the_kind_without_a_second_cutover: after the host rebooted, RETRY applies the kind by that
#     reboot with no `cutover`, then checks and puts back. Catches a retry after a reboot that installs the kind a second time.
#   * test_a_put_back_resumes_in_reverse_and_clears_the_halt_in_the_report: PUT_BACK launches `beta`'s then `alpha`'s `resume` only;
#     done; the record done under try 2 with the halt's reason as its note and the kind not applied; the report done with no reason
#     and nothing applied. Catches a put back that resumes in the drain's order, runs the check or another `cutover`, or leaves
#     the halt in the report.
#   * test_a_put_back_after_the_apply_keeps_the_kind_applied: PUT_BACK after a failed check leaves the kind applied, in the record
#     and the report. Catches a put back that drops what was applied.
#   * test_a_put_back_of_a_host_never_drained_launches_nothing_and_is_done: with no service naming a `drain`, PUT_BACK launches
#     nothing and answers done. Catches a put back of an undrained host that launches anything.
#
# Deviation from the Rust, none a weaker assertion: `rig.reboot()` is `testing_rig_boot.reboot(rig)`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import Order
from hostkeeper_proto.agent_maintenance import MaintainAction, MaintenanceKind, MaintenanceStep
from hostkeeper_steps.maintenance_record import RunStep

from hostkeeper_daemon_maintenance.hook_params import Kind as HookKind
from hostkeeper_daemon_maintenance.run_state import run_state
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import halted, succeeded
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_launcher_maintain import during_additive_reboot_on_cutover, launched
from hostkeeper_daemon.testing_maintain import (
    HOOK,
    acting,
    assert_no_rollback,
    boot,
    halt_turn,
    host,
    launched_after,
    linux_kinds,
    maintain,
    plain,
    record,
    strings,
)
from hostkeeper_daemon.testing_rig import PlainRig
from hostkeeper_daemon.testing_rig_boot import reboot


def _retry(order_try: UInt64) -> Order:
    return acting(MaintainAction(MaintainAction.MAINTAIN_ACTION_RETRY), order_try)


def _put_back(order_try: UInt64) -> Order:
    return acting(MaintainAction(MaintainAction.MAINTAIN_ACTION_PUT_BACK), order_try)


# Proves a retry after a failed apply re-runs the apply and goes on to done, under try 2, with no rollback. Catches a retry that
# re-runs the steps before the failed apply, keeps the old try, or stops after the apply.
def test_a_retry_after_a_failed_apply_reruns_the_apply_and_goes_on_to_done() raises:
    var rig = host("maintain-operator-retry-apply")
    _ = halt_turn(rig, [0, 1], "apply linux: exit 1")
    var before = len(launched(rig.launcher))
    assert_equal(rig.daemon().order(_retry(2)), succeeded())
    assert_equal(
        launched_after(rig, before),
        strings("hostkeeper cutover", "hostkeeper verify", "beta resume", "alpha resume"),
    )
    var held = record(rig).value().copy()
    assert_equal(held.order_try, UInt64(2))
    assert_true(held.step == RunStep.done())
    assert_true(held.kinds[0].applied)
    assert_equal(len(held.drained), 0)
    assert_false(Bool(held.halted))
    assert_false(Bool(held.put_back))
    assert_no_rollback(rig)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a retry of a failed check launches `verify` alone of the hook's steps, then both `resume`s. Catches a retry of a failed
# check that applies the kind again.
def test_a_retry_of_a_failed_check_reruns_the_check_alone() raises:
    var rig = host("maintain-operator-retry-check")
    _ = halt_turn(rig, [0, 0, 1], "check: exit 1")
    var before = len(launched(rig.launcher))
    assert_equal(rig.daemon().order(_retry(2)), succeeded())
    assert_equal(launched_after(rig, before), strings("hostkeeper verify", "beta resume", "alpha resume"))
    assert_no_rollback(rig)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that after `beta`'s drain failed, a retry launches `beta`'s drain again and goes on to done. Catches a retried drain that
# drains the next service instead, or puts the drained ones back.
def test_a_retry_of_a_failed_drain_drains_the_same_service_again() raises:
    var rig = host("maintain-operator-retry-drain")
    rig.launcher.additive_codes("beta", [1])
    assert_equal(rig.daemon().order(maintain(linux_kinds())), halted("drain beta: exit 1"))
    var before = len(launched(rig.launcher))
    assert_equal(rig.daemon().order(_retry(2)), succeeded())
    assert_equal(
        launched_after(rig, before),
        strings("beta drain", "hostkeeper cutover", "hostkeeper verify", "beta resume", "alpha resume"),
    )
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a retried `verify` that exits 2 halts the turn again with the new reason under try 2, launches no `resume`, and the run
# state says halted with that reason. Catches a retry that fails again carrying on, or keeping the first reason.
def test_a_retry_that_fails_again_halts_again_with_the_new_reason() raises:
    var rig = host("maintain-operator-retry-again")
    _ = halt_turn(rig, [0, 0, 1], "check: exit 1")
    var before = len(launched(rig.launcher))
    rig.launcher.additive_codes(HOOK, [2])
    assert_equal(rig.daemon().order(_retry(2)), halted("check: exit 2"))
    assert_equal(launched_after(rig, before), strings("hostkeeper verify"))
    var held = record(rig).value().copy()
    assert_equal(held.order_try, UInt64(2))
    assert_equal(held.halted, Optional[String]("check: exit 2"))
    var state = run_state(held)
    assert_equal(state.step.value, MaintenanceStep.MAINTENANCE_STEP_HALTED)
    assert_equal(state.halted_reason, "check: exit 2")
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that on the boot the reboot was asked in, a retry launches the `cutover` again, which asks for the reboot again, and the
# turn waits (`Running`) with the record at the rebooting step. Catches a retry that waits for a reboot that never came.
def test_a_retry_on_the_boot_its_reboot_was_asked_in_launches_the_cutover_again() raises:
    var rig = host("maintain-operator-retry-reboot-same")
    during_additive_reboot_on_cutover(rig.launcher, rig.clock, HookKind.linux())
    var held = halt_turn(rig, [0, 1], "apply linux: exit 1")
    assert_equal(held.kinds[0].reboot_under_way, Optional(boot("boot-1")))
    var before = len(launched(rig.launcher))
    assert_equal(rig.daemon().order(_retry(2)), Reply.running())
    assert_equal(launched_after(rig, before), strings("hostkeeper cutover"))
    var waiting = record(rig).value().copy()
    assert_equal(waiting.kinds[0].reboot_under_way, Optional(boot("boot-1")))
    assert_false(Bool(waiting.halted))
    assert_equal(run_state(waiting).step.value, MaintenanceStep.MAINTENANCE_STEP_REBOOTING)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that when the host came back on a new boot after the failed `cutover`, a retry applies the kind by that reboot with no
# second `cutover`, then checks and puts back, to done. Catches a retry after the host did reboot that installs the kind again.
def test_a_retry_on_a_new_boot_applies_the_kind_without_a_second_cutover() raises:
    var rig = host("maintain-operator-retry-reboot-new")
    during_additive_reboot_on_cutover(rig.launcher, rig.clock, HookKind.linux())
    _ = halt_turn(rig, [0, 1], "apply linux: exit 1")
    reboot(rig)
    var before = len(launched(rig.launcher))
    assert_equal(rig.daemon().order(_retry(2)), succeeded())
    assert_equal(launched_after(rig, before), strings("hostkeeper verify", "beta resume", "alpha resume"))
    assert_true(record(rig).value().kinds[0].applied)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a put back after a failed apply launches `beta`'s then `alpha`'s `resume` and nothing else; the answer is done, the
# record is done under try 2 with the halt's reason as its note and the kind not applied, and the run state is done with no reason
# and nothing applied. Catches a put back that resumes in the drain's order, runs the check or another `cutover`, or leaves the
# halt in the report.
def test_a_put_back_resumes_in_reverse_and_clears_the_halt_in_the_report() raises:
    var rig = host("maintain-operator-put-back")
    _ = halt_turn(rig, [0, 1], "apply linux: exit 1")
    var before = len(launched(rig.launcher))
    assert_equal(rig.daemon().order(_put_back(2)), succeeded())
    assert_equal(launched_after(rig, before), strings("beta resume", "alpha resume"))
    var held = record(rig).value().copy()
    assert_equal(held.order_try, UInt64(2))
    assert_true(held.step == RunStep.done())
    assert_false(Bool(held.halted))
    assert_equal(held.put_back, Optional[String]("apply linux: exit 1"))
    assert_false(held.kinds[0].applied)
    assert_equal(len(held.drained), 0)
    var state = run_state(held)
    assert_equal(state.step.value, MaintenanceStep.MAINTENANCE_STEP_DONE)
    assert_equal(state.halted_reason, "")
    assert_equal(len(state.applied), 0)
    assert_no_rollback(rig)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a put back after the check failed leaves the kind applied, in the record and in the report. Catches a put back that drops
# what was applied.
def test_a_put_back_after_the_apply_keeps_the_kind_applied() raises:
    var rig = host("maintain-operator-put-back-applied")
    _ = halt_turn(rig, [0, 0, 1], "check: exit 1")
    assert_equal(rig.daemon().order(_put_back(2)), succeeded())
    var held = record(rig).value().copy()
    assert_true(held.kinds[0].applied)
    var applied = run_state(held).applied.copy()
    assert_equal(len(applied), 1)
    assert_equal(applied[0].value, MaintenanceKind.MAINTENANCE_KIND_LINUX)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that with no service naming a `drain` and the check failed, a put back launches nothing and answers done, the record done
# with the halt's reason as its note. Catches a put back of a host that was never drained that launches anything.
def test_a_put_back_of_a_host_never_drained_launches_nothing_and_is_done() raises:
    var rig = PlainRig.new("maintain-operator-put-back-undrained", NoHook())
    plain(rig, "alpha", "1.0.0")
    var held = halt_turn(rig, [0, 0, 1], "check: exit 1")
    assert_equal(len(held.drained), 0)
    var before = len(launched(rig.launcher))
    assert_equal(rig.daemon().order(_put_back(2)), succeeded())
    assert_equal(len(launched_after(rig, before)), 0)
    var after = record(rig).value().copy()
    assert_true(after.step == RunStep.done())
    assert_equal(after.put_back, Optional[String]("check: exit 1"))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
