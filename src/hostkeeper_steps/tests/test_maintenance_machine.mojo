# =============================================================================
# test_maintenance_machine.mojo -- the rows of the step table (design section 5.2, rows 1 to 3): stage, drain and apply, each as
# the transition function answers it.
# =============================================================================
#
# The port of the first fourteen tests of crates/hostkeeper-steps/tests/maintenance_run/machine.rs (the rest, rows 4 to 6 and the
# table of how a turn ends, are in `test_maintenance_ends`). Names, boot ids and the one-step helpers are `maintenance_rig`'s. The
# Rust compares tuples; here a `Turn` (record and action) is compared by its two fields.
#
# Tests (each: what it proves; Catches: the defect it finds):
#   * test_a_new_turn_stages_first_and_a_staged_turn_drains_the_first_service: a new turn's next action is the stage, a stage that
#     succeeds moves the record to the drain step with nothing drained, and the next action is the first service's drain. Catches a
#     turn that drains before it staged, or that does not go on to the first service's drain once the stage succeeded.
#   * test_a_failed_stage_defers_the_turn_and_drains_and_resumes_nothing: a failed stage ends the turn deferred with "stage: <why>",
#     the reason in `deferred`, no halt, nothing drained and the step done. Catches a failed stage that halts the turn or drains.
#   * test_a_stage_that_defers_defers_the_turn: a stage that defers (exit 75) ends the turn deferred with "stage: exit 75". Catches
#     a stage that defers read as a halt.
#   * test_each_service_is_drained_once_in_order_and_then_the_first_kind_applies: the drains launch in the group's package order,
#     each once, then the first kind's apply comes. Catches drains out of order, a service drained twice, or an apply started before
#     the last service drained.
#   * test_a_host_with_no_service_to_drain_goes_from_stage_to_apply: with no service the stage's success goes to the apply step.
#     Catches a host with no service to drain held at the drain step.
#   * test_a_service_counts_drained_from_the_launch_of_its_drain_and_once: `Started` of a drain counts the service drained and marks
#     the step running, the action again after a crash is the same drain, and a second `Started` changes nothing. Catches a drain
#     counted drained only when it ends (one cut short is never resumed) and a drain launched again counted twice.
#   * test_a_failed_drain_halts_and_resumes_nothing: a failed drain halts with "drain <service>: <why>", the step stays drain and
#     both services stay drained. Catches a failed drain that resumes the services drained so far or runs any later step.
#   * test_a_drain_past_its_deadline_resumes_every_drained_service_in_reverse_and_defers: a drain that defers records the deferral,
#     goes to the put back step, resumes the deferring service and then the first one in reverse, ends deferred with the same reason,
#     nothing drained and no kind applied. Catches a deadline read as a halt, a drained service left out of service, the deferring
#     service left out of the put back, or the put back run in the drain's order.
#   * test_each_kind_applies_once_macos_first_and_then_the_check: kinds named xcode then macos are held macos first, each applies once
#     and the check follows with every kind applied. Catches kinds applied in the order named, a kind twice, or the check before every
#     kind is applied.
#   * test_a_failed_apply_halts_and_resumes_nothing: a failed apply halts with "apply linux: <why>", keeps the service drained and
#     applies no kind. Catches a failed apply that rolls back, resumes or goes on to the next kind.
#   * test_an_apply_that_defers_halts: an apply that exits 75 halts with "apply linux: exit 75" and records no deferral. Catches an
#     apply read as a deferral (only the stage and a drain's deadline defer).
#   * test_a_reboot_record_waits_on_the_same_boot_and_goes_on_with_the_next_kind_on_a_new_one: a recorded reboot waits, the same boot
#     id changes nothing, a new boot id applies the kind, clears the reboot and goes on to the next kind's apply. Catches a reboot
#     whose host is still on the old boot treated as done and a new boot not going on.
#   * test_the_last_kind_back_from_its_reboot_goes_on_to_the_check: the last kind's new boot goes to the check. Catches the last
#     kind's reboot not going on to the check.
#   * test_a_cutover_that_ends_after_recording_its_reboot_still_waits_for_the_new_boot: a cutover that ends well after its reboot was
#     recorded still waits (the kind is not applied, the step not running) and the new boot goes to the check. Catches the kind read
#     as applied before the host rebooted.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName

from hostkeeper_steps.clock import BootId
from hostkeeper_steps.maintenance_machine import Action, Ending, Event, Launch, Outcome, next_action
from hostkeeper_steps.maintenance_record import Kind, MaintenanceRecord, RunStep
from hostkeeper_steps.maintenance_rig import (
    apply,
    boot,
    defer_,
    drain,
    fail,
    kinds_of,
    ok_until,
    on,
    record,
    resume,
    run_step,
    service,
)


def _none() -> List[String]:
    return List[String]()


def _names(list: List[ServiceName]) -> String:
    """The services joined by a comma."""
    var out = String()
    for i in range(len(list)):
        if i > 0:
            out += ","
        out += String(list[i])
    return out^


def _is(text: Optional[String], want: String) -> Bool:
    return Bool(text) and text.value() == want


def _boot_is(id: Optional[BootId], n: Int) raises -> Bool:
    return Bool(id) and id.value() == boot(n)


def _none_applied(rec: MaintenanceRecord) -> Bool:
    for i in range(len(rec.kinds)):
        if rec.kinds[i].applied:
            return False
    return True


def _all_applied(rec: MaintenanceRecord) -> Bool:
    for i in range(len(rec.kinds)):
        if not rec.kinds[i].applied:
            return False
    return True


def test_a_new_turn_stages_first_and_a_staged_turn_drains_the_first_service() raises:
    var rec = record(kinds_of(Kind.linux()), ["js-agent", "tierstore"])
    assert_equal(next_action(rec), Action.launching(Launch.stage()))
    var stepped = run_step(rec, Outcome.ok())
    assert_equal(stepped.launch, Launch.stage())
    assert_equal(stepped.record.step, RunStep.drain())
    assert_equal(len(stepped.record.drained), 0)
    assert_equal(stepped.action, drain("js-agent"))


def test_a_failed_stage_defers_the_turn_and_drains_and_resumes_nothing() raises:
    var rec = record(kinds_of(Kind.linux()), ["js-agent"])
    var stepped = run_step(rec, fail("exit 1: no space for the download"))
    var reason = String("stage: exit 1: no space for the download")
    assert_equal(stepped.action, Action.end(Ending.deferred(reason)))
    assert_true(_is(stepped.record.deferred, reason))
    assert_false(Bool(stepped.record.halted))
    assert_equal(len(stepped.record.drained), 0)
    assert_equal(stepped.record.step, RunStep.done())


def test_a_stage_that_defers_defers_the_turn() raises:
    var rec = record(kinds_of(Kind.linux()), ["js-agent"])
    var stepped = run_step(rec, defer_("exit 75"))
    assert_equal(stepped.action, Action.end(Ending.deferred("stage: exit 75")))


def test_each_service_is_drained_once_in_order_and_then_the_first_kind_applies() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent", "tierstore"]), drain("js-agent"))
    var first = run_step(rec, Outcome.ok())
    assert_equal(first.launch, Launch.drain(service("js-agent")))
    assert_equal(first.action, drain("tierstore"))
    var second = run_step(first.record, Outcome.ok())
    assert_equal(second.launch, Launch.drain(service("tierstore")))
    assert_equal(_names(second.record.drained), "js-agent,tierstore")
    assert_equal(second.action, apply(Kind.linux()))


def test_a_host_with_no_service_to_drain_goes_from_stage_to_apply() raises:
    var rec = record(kinds_of(Kind.reboot()), _none())
    var stepped = run_step(rec, Outcome.ok())
    assert_equal(stepped.action, apply(Kind.reboot()))
    assert_equal(stepped.record.step, RunStep.apply())


def test_a_service_counts_drained_from_the_launch_of_its_drain_and_once() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent"]), drain("js-agent"))
    var started = on(rec, Event.started())
    assert_equal(started.action, drain("js-agent"))
    assert_equal(_names(started.record.drained), "js-agent")
    assert_true(started.record.running)
    # The daemon died with the drain running: the record says to launch it again.
    assert_equal(next_action(started.record), drain("js-agent"))
    var again = on(started.record, Event.started())
    assert_equal(again.action, drain("js-agent"))
    assert_equal(again.record, started.record)


def test_a_failed_drain_halts_and_resumes_nothing() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent", "tierstore"]), drain("tierstore"))
    var stepped = run_step(rec, fail("exit 1"))
    var reason = String("drain tierstore: exit 1")
    assert_equal(stepped.action, Action.end(Ending.halted(reason)))
    assert_true(_is(stepped.record.halted, reason))
    assert_equal(stepped.record.step, RunStep.drain())
    assert_equal(_names(stepped.record.drained), "js-agent,tierstore")


def test_a_drain_past_its_deadline_resumes_every_drained_service_in_reverse_and_defers() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent", "tierstore"]), drain("tierstore"))
    var deferring = run_step(rec, defer_("the drain deadline passed"))
    var reason = String("drain tierstore: the drain deadline passed")
    assert_true(_is(deferring.record.deferred, reason))
    assert_equal(deferring.record.step, RunStep.put_back())
    assert_equal(deferring.action, resume("tierstore"))
    var second = run_step(deferring.record, Outcome.ok())
    assert_equal(second.action, resume("js-agent"))
    var third = run_step(second.record, Outcome.ok())
    assert_equal(third.action, Action.end(Ending.deferred(reason)))
    assert_equal(len(third.record.drained), 0)
    assert_true(_none_applied(third.record))


def test_each_kind_applies_once_macos_first_and_then_the_check() raises:
    var rec = record(kinds_of(Kind.xcode(), Kind.macos()), _none())
    assert_equal(len(rec.kinds), 2)
    assert_equal(rec.kinds[0].kind, Kind.macos())
    assert_equal(rec.kinds[1].kind, Kind.xcode())
    rec = ok_until(rec^, apply(Kind.macos()))
    var first = run_step(rec, Outcome.ok())
    assert_equal(first.launch, Launch.apply(Kind.macos()))
    assert_equal(first.action, apply(Kind.xcode()))
    var second = run_step(first.record, Outcome.ok())
    assert_equal(second.action, Action.launching(Launch.check()))
    assert_true(_all_applied(second.record))


def test_a_failed_apply_halts_and_resumes_nothing() raises:
    var rec = ok_until(record(kinds_of(Kind.linux(), Kind.reboot()), ["js-agent"]), apply(Kind.linux()))
    var stepped = run_step(rec, fail("exit 100: dpkg_error"))
    assert_equal(stepped.action, Action.end(Ending.halted("apply linux: exit 100: dpkg_error")))
    assert_equal(_names(stepped.record.drained), "js-agent")
    assert_true(_none_applied(stepped.record))


def test_an_apply_that_defers_halts() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent"]), apply(Kind.linux()))
    var stepped = run_step(rec, defer_("exit 75"))
    assert_equal(stepped.action, Action.end(Ending.halted("apply linux: exit 75")))
    assert_false(Bool(stepped.record.deferred))


def test_a_reboot_record_waits_on_the_same_boot_and_goes_on_with_the_next_kind_on_a_new_one() raises:
    var rec = ok_until(record(kinds_of(Kind.linux(), Kind.reboot()), _none()), apply(Kind.linux()))
    var started = on(rec, Event.started())
    var rebooting = on(started.record, Event.reboot_under_way(boot(1)))
    assert_equal(rebooting.action, Action.wait(Kind.linux()))
    assert_true(_boot_is(rebooting.record.kinds[0].reboot_under_way, 1))
    assert_equal(next_action(rebooting.record), Action.wait(Kind.linux()))

    var same = on(rebooting.record, Event.boot_id_read(boot(1)))
    assert_equal(same.action, Action.wait(Kind.linux()))
    assert_equal(same.record, rebooting.record)

    var back = on(rebooting.record, Event.boot_id_read(boot(2)))
    assert_equal(back.action, apply(Kind.reboot()))
    assert_true(back.record.kinds[0].applied)
    assert_false(Bool(back.record.kinds[0].reboot_under_way))
    assert_false(back.record.running)


def test_the_last_kind_back_from_its_reboot_goes_on_to_the_check() raises:
    var rec = ok_until(record(kinds_of(Kind.reboot()), ["js-agent"]), apply(Kind.reboot()))
    var started = on(rec, Event.started())
    var rebooting = on(started.record, Event.reboot_under_way(boot(7)))
    var back = on(rebooting.record, Event.boot_id_read(boot(8)))
    assert_equal(back.action, Action.launching(Launch.check()))


def test_a_cutover_that_ends_after_recording_its_reboot_still_waits_for_the_new_boot() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), _none()), apply(Kind.linux()))
    var started = on(rec, Event.started())
    var rebooting = on(started.record, Event.reboot_under_way(boot(1)))
    var ended = on(rebooting.record, Event.ended(Outcome.ok()))
    assert_equal(ended.action, Action.wait(Kind.linux()))
    assert_false(ended.record.kinds[0].applied)
    assert_false(ended.record.running)
    var back = on(ended.record, Event.boot_id_read(boot(2)))
    assert_equal(back.action, Action.launching(Launch.check()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
