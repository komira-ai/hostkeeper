# =============================================================================
# test_maintenance_ends.mojo -- the rows of the step table that follow the apply (design section 5.2, rows 3 to 6: a cutover with a
# reboot, the check, the put back, done), the table of how a host's turn ends (section 5.7), and every event refused where it does
# not fit.
# =============================================================================
#
# The port of tests 15 to 26 of crates/hostkeeper-steps/tests/maintenance_run/machine.rs (tests 1 to 14 are in
# `test_maintenance_machine`). The Rust tuple of an action and a record is a `Turn` or a `Stepped`. A list of launches is compared as
# the text its elements write (`Launch`'s Display, which `test_maintenance_machine_text` pins).
#
# Tests (each: what it proves; Catches: the defect it finds):
#   * test_a_cutover_that_fails_after_recording_its_reboot_halts: a cutover that fails after its reboot was recorded halts with
#     "apply linux: exit 1: reboot refused". Catches a cutover that failed after recording its reboot still waited on.
#   * test_a_version_read_applies_the_kind_waited_for_only_once_reached: a version read that is not reached changes nothing and waits;
#     one that is reached applies the kind and goes on to the next kind. Catches a kind's new version not applying it, and a version
#     not yet reached applying it.
#   * test_a_passed_check_resumes_the_drained_services_in_reverse: a passed check goes to the put back step and resumes the last
#     drained service first. Catches a passed check that does not put the services back, or puts them back in the drain's order.
#   * test_a_failed_check_halts_and_resumes_nothing: a failed check halts with "check: <why>" and keeps the service drained. Catches a
#     failed check that puts the host back in service.
#   * test_a_failed_resume_halts_with_the_services_not_yet_resumed_still_drained: a failed resume halts with "resume js-agent: exit 1"
#     and the service not yet resumed stays drained. Catches a failed resume that goes on to the next service or ends the turn done.
#   * test_a_failed_resume_of_a_deferral_halts: a failed resume of a deferral's put back halts, and the deferral stays recorded.
#     Catches a failed resume of a deferral ending the turn deferred though the host is not back in service.
#   * test_ends_done_after_every_step_with_nothing_drained_and_every_kind_applied: a turn whose every step ran ends done, at the done
#     step, with nothing drained, every kind applied and neither a deferral nor a halt. Catches a turn that does not end done or ends
#     with a service still drained or a kind not applied.
#   * test_ends_deferred_with_nothing_drained: a deferred turn ends with the drain's reason, `next_action` of its record is the same
#     ending and nothing is drained. Catches a deferred turn that leaves a service drained or reads as done.
#   * test_ends_halted_and_a_halt_never_yields_a_resume: from each of six halting steps the turn ends halted, `next_action` of the
#     record repeats it, the drained services are kept, and started, ended, boot id read and version read are each refused naming the
#     event and "halted". Catches a halted turn that yields a resume or any launch by any road but an operator's Retry or Put back.
#   * test_a_host_not_back_keeps_waiting_and_its_return_resumes_the_turn: three starts on the old boot keep waiting, the drained
#     service is kept, and the new boot goes to the check. Catches a host silent in its reboot read as anything but still rebooting.
#   * test_an_event_that_does_not_fit_is_refused_naming_it_and_where_the_turn_stands: nine events taken where they do not fit are each
#     refused with "the event <name> does not fit a maintenance turn at <where>". Catches an event taken where it does not fit.
#   * test_a_probe_turn_drains_probes_checks_and_puts_back: a turn of `probe` alone launches stage, drain, apply probe, check and
#     resume, ends done with nothing drained, and its record is written with the kind `probe` and named `probe`. Catches a probe turn
#     that skips the drain or the put back, applies more than once or is written under another name.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName

from hostkeeper_steps.maintenance_json import record_to_json
from hostkeeper_steps.maintenance_machine import (
    Action,
    Ending,
    Event,
    Launch,
    Outcome,
    TransitionError,
    next_action,
)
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


def _all_applied(rec: MaintenanceRecord) -> Bool:
    for i in range(len(rec.kinds)):
        if not rec.kinds[i].applied:
            return False
    return True


def _check() -> Action:
    return Action.launching(Launch.check())


def test_a_cutover_that_fails_after_recording_its_reboot_halts() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), _none()), apply(Kind.linux()))
    var started = on(rec, Event.started())
    var rebooting = on(started.record, Event.reboot_under_way(boot(1)))
    var ended = on(rebooting.record, Event.ended(fail("exit 1: reboot refused")))
    assert_equal(ended.action, Action.end(Ending.halted("apply linux: exit 1: reboot refused")))


def test_a_version_read_applies_the_kind_waited_for_only_once_reached() raises:
    var rec = ok_until(record(kinds_of(Kind.macos(), Kind.xcode()), _none()), apply(Kind.macos()))
    var started = on(rec, Event.started())
    var rebooting = on(started.record, Event.reboot_under_way(boot(1)))
    var not_yet = on(rebooting.record, Event.version_read(False))
    assert_equal(not_yet.action, Action.wait(Kind.macos()))
    assert_equal(not_yet.record, rebooting.record)
    var reached = on(rebooting.record, Event.version_read(True))
    assert_equal(reached.action, apply(Kind.xcode()))
    assert_true(reached.record.kinds[0].applied)


def test_a_passed_check_resumes_the_drained_services_in_reverse() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent", "tierstore"]), _check())
    var stepped = run_step(rec, Outcome.ok())
    assert_equal(stepped.launch, Launch.check())
    assert_equal(stepped.record.step, RunStep.put_back())
    assert_equal(stepped.action, resume("tierstore"))


def test_a_failed_check_halts_and_resumes_nothing() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent"]), _check())
    var stepped = run_step(rec, fail("exit 1: kernel 6.8.0-50 is not running"))
    assert_equal(stepped.action, Action.end(Ending.halted("check: exit 1: kernel 6.8.0-50 is not running")))
    assert_equal(_names(stepped.record.drained), "js-agent")


def test_a_failed_resume_halts_with_the_services_not_yet_resumed_still_drained() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent", "tierstore"]), resume("tierstore"))
    var first = run_step(rec, Outcome.ok())
    var second = run_step(first.record, fail("exit 1"))
    assert_equal(second.action, Action.end(Ending.halted("resume js-agent: exit 1")))
    assert_equal(_names(second.record.drained), "js-agent")


def test_a_failed_resume_of_a_deferral_halts() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent"]), drain("js-agent"))
    var deferring = run_step(rec, defer_("the drain deadline passed"))
    var failed = run_step(deferring.record, fail("exit 1"))
    assert_equal(failed.action, Action.end(Ending.halted("resume js-agent: exit 1")))
    assert_true(_is(failed.record.deferred, "drain js-agent: the drain deadline passed"))


def test_ends_done_after_every_step_with_nothing_drained_and_every_kind_applied() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent", "tierstore"]), Action.end(Ending.done()))
    assert_equal(rec.step, RunStep.done())
    assert_equal(len(rec.drained), 0)
    assert_true(_all_applied(rec))
    assert_false(Bool(rec.deferred))
    assert_false(Bool(rec.halted))


def test_ends_deferred_with_nothing_drained() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent"]), drain("js-agent"))
    var deferring = run_step(rec, defer_("the drain deadline passed"))
    var ended = run_step(deferring.record, Outcome.ok())
    var why = String("drain js-agent: the drain deadline passed")
    assert_equal(ended.action, Action.end(Ending.deferred(why)))
    assert_equal(next_action(ended.record), ended.action)
    assert_equal(len(ended.record.drained), 0)


def _halts_at(at: Action, var outcome: Outcome) raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent", "tierstore"]), at)
    var stepped = run_step(rec, outcome^)
    assert_equal(stepped.action.kind, Action.END)
    assert_equal(stepped.action.ending.kind, Ending.HALTED)
    assert_equal(next_action(stepped.record), stepped.action)
    assert_true(len(stepped.record.drained) > 0)
    assert_equal(refused(stepped.record, Event.started()), TransitionError("started", "halted"))
    assert_equal(refused(stepped.record, Event.ended(Outcome.ok())), TransitionError("ended", "halted"))
    assert_equal(refused(stepped.record, Event.boot_id_read(boot(9))), TransitionError("boot id read", "halted"))
    assert_equal(refused(stepped.record, Event.version_read(True)), TransitionError("version read", "halted"))


def test_ends_halted_and_a_halt_never_yields_a_resume() raises:
    _halts_at(drain("tierstore"), fail("exit 1"))
    _halts_at(drain("js-agent"), fail("exit 1"))
    _halts_at(apply(Kind.linux()), fail("exit 1"))
    _halts_at(apply(Kind.linux()), defer_("exit 75"))
    _halts_at(_check(), fail("exit 1"))
    _halts_at(resume("tierstore"), fail("exit 1"))


def test_a_host_not_back_keeps_waiting_and_its_return_resumes_the_turn() raises:
    var rec = ok_until(record(kinds_of(Kind.linux()), ["js-agent"]), apply(Kind.linux()))
    var started = on(rec, Event.started())
    var waiting = on(started.record, Event.reboot_under_way(boot(1))).record.copy()
    for _ in range(3):
        var same = on(waiting, Event.boot_id_read(boot(1)))
        assert_equal(same.action, Action.wait(Kind.linux()))
        waiting = same.record.copy()
    assert_equal(_names(waiting.drained), "js-agent")
    var back = on(waiting, Event.boot_id_read(boot(2)))
    assert_equal(back.action, _check())


def _refuse(rec: MaintenanceRecord, var event: Event, name: String, at: String) raises:
    var error = refused(rec, event^)
    assert_equal(String(error), "the event " + name + " does not fit a maintenance turn at " + at)


def test_an_event_that_does_not_fit_is_refused_naming_it_and_where_the_turn_stands() raises:
    var new = record(kinds_of(Kind.linux()), ["js-agent"])
    var draining = ok_until(new.copy(), drain("js-agent"))
    var applying = ok_until(new.copy(), apply(Kind.linux()))
    var applying_started = on(applying, Event.started())
    var rebooting = on(applying_started.record, Event.reboot_under_way(boot(1))).record.copy()
    var rebooting_ended = on(rebooting, Event.ended(Outcome.ok())).record.copy()
    var checking = ok_until(new.copy(), _check())
    var done = ok_until(new.copy(), Action.end(Ending.done()))
    var deferred = run_step(new, fail("exit 1")).record.copy()
    _refuse(new, Event.ended(Outcome.ok()), "ended", "stage")
    _refuse(draining, Event.reboot_under_way(boot(1)), "reboot under way", "drain js-agent")
    _refuse(applying, Event.reboot_under_way(boot(1)), "reboot under way", "apply linux")
    _refuse(applying, Event.boot_id_read(boot(1)), "boot id read", "apply linux")
    _refuse(checking, Event.version_read(True), "version read", "check")
    _refuse(rebooting, Event.started(), "started", "wait for the reboot of linux")
    _refuse(rebooting_ended, Event.ended(Outcome.ok()), "ended", "wait for the reboot of linux")
    _refuse(done, Event.started(), "started", "done")
    _refuse(deferred, Event.started(), "started", "deferred")


def _launches_text(launches: List[Launch]) -> String:
    var out = String()
    for i in range(len(launches)):
        if i > 0:
            out += " | "
        out += String(launches[i])
    return out^


def test_a_probe_turn_drains_probes_checks_and_puts_back() raises:
    var rec = record(kinds_of(Kind.probe()), ["js-agent"])
    var launches = List[Launch]()
    while True:
        var stepped = run_step(rec, Outcome.ok())
        launches.append(stepped.launch.copy())
        rec = stepped.record.copy()
        if stepped.action == Action.end(Ending.done()):
            break
        if len(launches) > 32:
            raise Error("the probe turn never ended")
    assert_equal(_launches_text(launches), "stage | drain js-agent | apply probe | check | resume js-agent")
    assert_equal(len(rec.drained), 0)
    assert_true(_all_applied(rec))
    assert_true('"kinds":[{"kind":"probe","applied":true}]' in record_to_json(rec))
    assert_equal(String(Kind.probe()), "probe")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
