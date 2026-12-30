# =============================================================================
# test_maintenance_operator.mojo -- an operator's Retry and Put back of a halted turn (design section 4.2), each as the transition
# function answers it: Retry launches the step that failed again under the new try and the turn goes on; Put back resumes the
# drained services in reverse and ends the turn with the halt kept as its note; neither fits a turn that is not halted.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/maintenance_run/operator.rs, every test of it. Where the Rust loops over a table of
# halting steps, a helper takes one row and the test calls it for each row, in the table's order.
#
# Tests (each: what it proves; Catches: the defect it finds):
#   * test_a_retry_launches_the_step_that_failed_again_under_the_new_try: from each of six halting steps the retried record carries
#     the new try and no halt, keeps the drained services and the step, holds no put back note, and stands at that same action.
#     Catches a Retry that launches anything but the step that failed, keeps the old try or leaves the halt.
#   * test_a_retried_drain_drains_the_same_service_once_and_goes_on_to_the_apply: the retried drain of `tierstore` launches again
#     with the drained list unchanged, and once it succeeds the apply comes next. Catches a retried drain that counts its service
#     drained twice or drains the next service in its place.
#   * test_a_retried_apply_goes_on_to_the_check_and_the_put_back_and_ends_done: a retried apply goes on through the check and both
#     resumes in reverse to done, the kind applied, nothing drained, the new try and no note. Catches a Retry that re-runs the steps
#     before the failed one or stops after it.
#   * test_a_retry_applies_only_the_kinds_not_yet_applied: with linux applied and the reboot kind's cutover failed, the Retry
#     launches the reboot cutover alone. Catches a Retry that applies the first kind again.
#   * test_a_retry_that_fails_again_halts_again_with_the_new_reason: the retried check failing with another exit halts again with
#     "check: exit 2", the new try kept, at the check step. Catches a retry that fails again carrying on or keeping the first reason.
#   * test_a_retry_on_the_boot_the_reboot_was_asked_in_launches_the_cutover_again: on the boot the reboot was asked in, the reboot is
#     forgotten and the cutover launched again. Catches a Retry that waits for a reboot that never came.
#   * test_a_retry_on_another_boot_or_none_waits_and_a_new_boot_applies_the_kind: on another boot, and with no boot id, the Retry
#     keeps the reboot under way and waits; a new boot then applies the kind and the check comes next. Catches a Retry after a reboot
#     that installs the kind a second time, and one whose boot id cannot be read that guesses.
#   * test_a_put_back_resumes_every_drained_service_in_reverse_and_ends_done: from each of six halting steps the Put back stands at
#     the last drained service's resume with the new try, no halt and the halt's reason as its note, the resumes run in reverse to
#     done, and each kind stays as it was. Catches a Put back that resumes in the drain's order, misses a service or forgets the halt.
#   * test_a_put_back_of_a_host_never_drained_ends_done_at_once: with no service and a failed check, the Put back ends done at once,
#     the kind applied and the note kept. Catches a Put back of an undrained host that launches anything.
#   * test_a_put_back_forgets_a_reboot_under_way_and_leaves_its_kind_not_applied: the Put back of a cutover that asked for its reboot
#     forgets the reboot, leaves the kind not applied and resumes the service. Catches a Put back that leaves a reboot to be waited for
#     or counts the kind applied.
#   * test_a_put_back_of_a_halt_in_a_deferrals_put_back_ends_deferred: the Put back of a halt inside a deferral's put back resumes the
#     service and ends deferred with the deferral's reason, the note "resume js-agent: exit 1", nothing applied. Catches such a Put back
#     ending as done.
#   * test_a_put_back_whose_resume_fails_halts_and_a_retry_resumes_from_there: a Put back whose resume fails halts again with that
#     reason and a Retry launches that same resume, then the next, to done with the first note kept and try 3. Catches a failed resume
#     carried past, and a Retry that skips it.
#   * test_a_retry_or_a_put_back_of_a_turn_that_is_not_halted_is_refused: before the stage, while draining, while waiting for a reboot,
#     once done, once deferred and once put back, `retried` and `put back` are each refused naming the event and where the turn
#     stands. Catches a Retry or Put back taken by a turn that is not halted.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName

from hostkeeper_steps.clock import BootId
from hostkeeper_steps.maintenance_machine import Action, Ending, Event, Launch, Outcome, TransitionError, next_action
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
    refused,
    resume,
    run_step,
)


def _none() -> List[String]:
    return List[String]()


def _check() -> Action:
    return Action.launching(Launch.check())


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


def _halted_at(at: Action, var outcome: Outcome) raises -> MaintenanceRecord:
    """A turn of `linux` over `js-agent` and `tierstore` whose step at `at` ended with `outcome`, which halts it."""
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent", "tierstore"]), at)
    var stepped = run_step(rec, outcome^)
    assert_equal(stepped.action.kind, Action.END)
    assert_equal(stepped.action.ending.kind, Ending.HALTED)
    return stepped.record.copy()


def _retried(order_try: UInt64) raises -> Event:
    return Event.retried(order_try, Optional[BootId](boot(9)))


def _halted_with_reboot_asked() raises -> MaintenanceRecord:
    """A turn of `linux` whose cutover asked for its reboot in the boot `boot-1` and then failed, which halts it with the reboot
    under way."""
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent"]), apply(Kind.linux()))
    var started = on(rec, Event.started())
    var rebooting = on(started.record, Event.reboot_under_way(boot(1)))
    var halted = on(rebooting.record, Event.ended(fail("exit 1")))
    assert_equal(halted.action, Action.end(Ending.halted("apply linux: exit 1")))
    assert_true(_boot_is(halted.record.kinds[0].reboot_under_way, 1))
    return halted.record.copy()


def _retry_from(at: Action) raises:
    var halted = _halted_at(at, fail("exit 1"))
    var turn = on(halted, _retried(2))
    assert_equal(turn.action, at)
    assert_equal(next_action(turn.record), at)
    assert_false(Bool(turn.record.halted))
    assert_equal(turn.record.order_try, UInt64(2))
    assert_equal(_names(turn.record.drained), _names(halted.drained))
    assert_equal(turn.record.step, halted.step)
    assert_false(Bool(turn.record.put_back))


def test_a_retry_launches_the_step_that_failed_again_under_the_new_try() raises:
    _retry_from(drain("js-agent"))
    _retry_from(drain("tierstore"))
    _retry_from(apply(Kind.linux()))
    _retry_from(_check())
    _retry_from(resume("tierstore"))
    _retry_from(resume("js-agent"))


def test_a_retried_drain_drains_the_same_service_once_and_goes_on_to_the_apply() raises:
    var halted = _halted_at(drain("tierstore"), fail("exit 1"))
    assert_equal(_names(halted.drained), "js-agent,tierstore")
    var retried = on(halted, _retried(2))
    var started = on(retried.record, Event.started())
    assert_equal(started.action, drain("tierstore"))
    assert_equal(_names(started.record.drained), "js-agent,tierstore")
    var after = on(started.record, Event.ended(Outcome.ok()))
    assert_equal(after.action, apply(Kind.linux()))
    assert_equal(_names(after.record.drained), "js-agent,tierstore")


def test_a_retried_apply_goes_on_to_the_check_and_the_put_back_and_ends_done() raises:
    var halted = _halted_at(apply(Kind.linux()), fail("exit 1"))
    var turn = on(halted, _retried(2))
    var rec = turn.record.copy()
    var next = turn.action.copy()
    var launched = String()
    while next.kind == Action.LAUNCH:
        launched += String(next) + "|"
        var stepped = run_step(rec, Outcome.ok())
        rec = stepped.record.copy()
        next = stepped.action.copy()
    assert_equal(launched, "apply linux|check|resume tierstore|resume js-agent|")
    assert_equal(next, Action.end(Ending.done()))
    assert_equal(rec.step, RunStep.done())
    assert_true(rec.kinds[0].applied)
    assert_equal(len(rec.drained), 0)
    assert_equal(rec.order_try, UInt64(2))
    assert_false(Bool(rec.put_back))


def test_a_retry_applies_only_the_kinds_not_yet_applied() raises:
    var rec = ok_until(record(kinds_of(Kind.linux(), Kind.reboot()), ["js-agent"]), apply(Kind.reboot()))
    assert_true(rec.kinds[0].applied)
    var halted = run_step(rec, fail("exit 1"))
    var turn = on(halted.record, _retried(2))
    assert_equal(turn.action, apply(Kind.reboot()))
    assert_true(turn.record.kinds[0].applied)
    assert_false(turn.record.kinds[1].applied)


def test_a_retry_that_fails_again_halts_again_with_the_new_reason() raises:
    var halted = _halted_at(_check(), fail("exit 1"))
    var turn = on(halted, _retried(2))
    var again = run_step(turn.record, fail("exit 2"))
    var reason = String("check: exit 2")
    assert_equal(again.action, Action.end(Ending.halted(reason)))
    assert_true(_is(again.record.halted, reason))
    assert_equal(again.record.order_try, UInt64(2))
    assert_equal(again.record.step, RunStep.check())


def test_a_retry_on_the_boot_the_reboot_was_asked_in_launches_the_cutover_again() raises:
    var halted = _halted_with_reboot_asked()
    var turn = on(halted, Event.retried(2, Optional[BootId](boot(1))))
    assert_equal(turn.action, apply(Kind.linux()))
    assert_false(Bool(turn.record.kinds[0].reboot_under_way))
    assert_false(turn.record.kinds[0].applied)


def _waits_after_retry(boot_now: Optional[BootId]) raises:
    var halted = _halted_with_reboot_asked()
    var turn = on(halted, Event.retried(2, boot_now.copy()))
    assert_equal(turn.action, Action.wait(Kind.linux()))
    assert_true(_boot_is(turn.record.kinds[0].reboot_under_way, 1))
    var applied = on(turn.record, Event.boot_id_read(boot(2)))
    assert_equal(applied.action, _check())
    assert_true(applied.record.kinds[0].applied)


def test_a_retry_on_another_boot_or_none_waits_and_a_new_boot_applies_the_kind() raises:
    _waits_after_retry(Optional[BootId](boot(2)))
    _waits_after_retry(None)


def _put_back_from(at: Action, resumes: String) raises:
    var halted = _halted_at(at, fail("exit 1"))
    var reason = halted.halted.copy()
    var turn = on(halted, Event.put_back(3))
    var rec = turn.record.copy()
    var next = turn.action.copy()
    assert_false(Bool(rec.halted))
    assert_true(Bool(rec.put_back) and Bool(reason) and rec.put_back.value() == reason.value())
    assert_equal(rec.order_try, UInt64(3))
    assert_equal(rec.step, RunStep.put_back())
    var launched = String()
    while next.kind == Action.LAUNCH:
        launched += String(next) + "|"
        var stepped = run_step(rec, Outcome.ok())
        rec = stepped.record.copy()
        next = stepped.action.copy()
    assert_equal(launched, resumes)
    assert_equal(next, Action.end(Ending.done()))
    assert_equal(len(rec.drained), 0)
    assert_equal(len(rec.kinds), len(halted.kinds))
    for i in range(len(rec.kinds)):
        assert_equal(rec.kinds[i], halted.kinds[i])
    assert_true(Bool(rec.put_back) and rec.put_back.value() == reason.value())


def test_a_put_back_resumes_every_drained_service_in_reverse_and_ends_done() raises:
    _put_back_from(drain("js-agent"), "resume js-agent|")
    _put_back_from(drain("tierstore"), "resume tierstore|resume js-agent|")
    _put_back_from(apply(Kind.linux()), "resume tierstore|resume js-agent|")
    _put_back_from(_check(), "resume tierstore|resume js-agent|")
    _put_back_from(resume("tierstore"), "resume tierstore|resume js-agent|")
    _put_back_from(resume("js-agent"), "resume js-agent|")


def test_a_put_back_of_a_host_never_drained_ends_done_at_once() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), _none()), _check())
    var halted = run_step(rec, fail("exit 1"))
    assert_equal(len(halted.record.drained), 0)
    var turn = on(halted.record, Event.put_back(2))
    assert_equal(turn.action, Action.end(Ending.done()))
    assert_equal(turn.record.step, RunStep.done())
    assert_true(turn.record.kinds[0].applied)
    assert_true(_is(turn.record.put_back, "check: exit 1"))


def test_a_put_back_forgets_a_reboot_under_way_and_leaves_its_kind_not_applied() raises:
    var halted = _halted_with_reboot_asked()
    var turn = on(halted, Event.put_back(2))
    assert_equal(turn.action, resume("js-agent"))
    assert_false(Bool(turn.record.kinds[0].reboot_under_way))
    assert_false(turn.record.kinds[0].applied)
    var done = run_step(turn.record, Outcome.ok())
    assert_equal(done.action, Action.end(Ending.done()))
    assert_false(done.record.kinds[0].applied)


def test_a_put_back_of_a_halt_in_a_deferrals_put_back_ends_deferred() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent", "tierstore"]), drain("tierstore"))
    var deferring = run_step(rec, defer_("exit 75"))
    assert_equal(deferring.action, resume("tierstore"))
    var resumed = run_step(deferring.record, Outcome.ok())
    assert_equal(resumed.action, resume("js-agent"))
    var halted = run_step(resumed.record, fail("exit 1"))
    var turn = on(halted.record, Event.put_back(2))
    assert_equal(turn.action, resume("js-agent"))
    var ended = run_step(turn.record, Outcome.ok())
    var deferral = String("drain tierstore: exit 75")
    assert_equal(ended.action, Action.end(Ending.deferred(deferral)))
    assert_true(_is(ended.record.deferred, deferral))
    assert_true(_is(ended.record.put_back, "resume js-agent: exit 1"))
    assert_false(ended.record.kinds[0].applied)


def test_a_put_back_whose_resume_fails_halts_and_a_retry_resumes_from_there() raises:
    var halted = _halted_at(_check(), fail("exit 1"))
    var turn = on(halted, Event.put_back(2))
    var again = run_step(turn.record, fail("exit 1"))
    assert_equal(again.action, Action.end(Ending.halted("resume tierstore: exit 1")))
    var retry = on(again.record, _retried(3))
    assert_equal(retry.action, resume("tierstore"))
    var first = run_step(retry.record, Outcome.ok())
    assert_equal(first.action, resume("js-agent"))
    var second = run_step(first.record, Outcome.ok())
    assert_equal(second.action, Action.end(Ending.done()))
    assert_true(_is(second.record.put_back, "check: exit 1"))
    assert_equal(second.record.order_try, UInt64(3))


def _not_halted(rec: MaintenanceRecord, at: String) raises:
    assert_equal(refused(rec, _retried(5)), TransitionError("retried", at))
    assert_equal(refused(rec, Event.put_back(5)), TransitionError("put back", at))


def test_a_retry_or_a_put_back_of_a_turn_that_is_not_halted_is_refused() raises:
    var new = record(kinds_of(Kind.linux()), ["js-agent"])
    var draining = ok_until(new.copy(), drain("js-agent"))
    var applying = ok_until(new.copy(), apply(Kind.linux()))
    var started = on(applying, Event.started())
    var rebooting = on(started.record, Event.reboot_under_way(boot(1)))
    var done = ok_until(new.copy(), Action.end(Ending.done()))
    var deferred = run_step(new, fail("exit 1"))
    var halted = _halted_at(_check(), fail("exit 1"))
    var put_back = on(halted, Event.put_back(2))
    var put_back_done = ok_until(put_back.record.copy(), Action.end(Ending.done()))
    _not_halted(new, "stage")
    _not_halted(draining, "drain js-agent")
    _not_halted(rebooting.record, "wait for the reboot of linux")
    _not_halted(done, "done")
    _not_halted(deferred.record, "deferred")
    _not_halted(put_back_done, "done")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
