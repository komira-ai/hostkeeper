# =============================================================================
# test_maintenance_machine_text.mojo -- what the turn's machine and the maintenance step write and how their values compare: the
# texts of `Launch`, `Ending`, `Action`, `Outcome`, `Event`, `TransitionError`, `MaintenanceStep` and `MaintenanceOutcome`, and the
# equality of every value that has a field a test could leave out (`Launch`, `Ending`, `Action`, `Outcome`, `Event`, `Turn`,
# `TransitionError`, `MaintenanceExit`, `Seen`).
# =============================================================================
#
# New in the port (the Rust derives `Debug`, `Display` and `PartialEq`; Mojo has them written by hand, so each is pinned). It is the
# machine half of the text tests of the maintenance record (the record and store half is `test_maintenance_text`). The texts are
# the ones the daemon logs and the tests of the machine, the operator and the replay compare with (`Launch`'s Display names a step
# in an assertion message and in the replay's launch lists).
#
# Tests (each: what it proves; Catches: the defect it finds):
#   * test_a_launch_writes_the_step_it_names: stage, drain <service>, apply <kind>, check and resume <service>. Catches a launch text
#     that drops the service or the kind, on which the machine's reasons ("drain tierstore: exit 1") and the replay's lists stand.
#   * test_a_launch_is_equal_by_its_step_its_service_and_its_kind: two launches are equal only when the step, the service of a drain
#     or a resume and the kind of an apply are. Catches an equality that ignores a part.
#   * test_an_ending_writes_as_rusts_debug_does: Done, Deferred("why"), Halted("why"), and the endings compare by kind and reason.
#     Catches a reason left out of an ending's text or equality.
#   * test_an_action_writes_one_word_each_and_compares_by_its_parts: a launch's text, `wait for the reboot of <kind>`, done, deferred
#     and halted; two actions are equal only when the kind, the launch, the waited kind and the ending are. Catches the action text
#     the machine's refusals quote ("at wait for the reboot of linux") changed, or an equality that ignores a part.
#   * test_an_outcome_writes_as_rusts_debug_does: Ok, Failed("d") and Deferred("d"), compared by kind and detail. Catches a detail
#     left out of an outcome's text or equality.
#   * test_an_event_is_named_and_compared_by_all_its_fields: the seven names (started, ended, reboot under way, boot id read, version
#     read, retried, put back), the event writes its name, and two events are equal only when the outcome, the boot id, the version
#     flag and the try are. Catches a name that differs from the one a refusal quotes or an equality that ignores a field.
#   * test_a_transition_error_writes_the_event_and_where_the_turn_stands: "the event <event> does not fit a maintenance turn at
#     <at>" and equality by both parts. Catches a refusal that does not name the event and the action.
#   * test_a_turn_is_equal_by_its_record_and_its_action: two turns are equal only when the record and the action are. Catches a turn
#     compared by its action alone.
#   * test_a_maintenance_step_writes_drain_or_resume: `Drain` and `Resume`, and the two compare by their step. Catches a step text
#     that is not Rust's Debug.
#   * test_a_maintenance_outcome_writes_succeeded_deferred_or_failed: the three words and their equality. Catches an outcome text
#     that is not Rust's Debug.
#   * test_a_maintenance_exit_is_equal_by_its_outcome_its_exit_and_its_deadline: two ends are equal only when the outcome, the exit
#     and the deadline flag are. Catches an equality that ignores the deadline flag a drain's deferral rests on.
#   * test_a_seen_run_is_equal_by_every_part_of_the_call: two runs are equal only when the service, step, arguments, params,
#     executable, unit and bound are. Catches a recorded call compared on fewer parts than the test names.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps.clock import BootId
from hostkeeper_steps.launcher import Bound
from hostkeeper_steps.maintenance_fakes import Seen, exit_of
from hostkeeper_steps.maintenance_machine import Action, Ending, Event, Launch, Outcome, Turn, TransitionError
from hostkeeper_steps.maintenance_record import Kind
from hostkeeper_steps.maintenance_rig import boot, kinds_of, record, service
from hostkeeper_steps.maintenance_step import MaintenanceExit, MaintenanceOutcome, MaintenanceStep


def test_a_launch_writes_the_step_it_names() raises:
    assert_equal(String(Launch.stage()), "stage")
    assert_equal(String(Launch.drain(service("tierstore"))), "drain tierstore")
    assert_equal(String(Launch.apply(Kind.linux())), "apply linux")
    assert_equal(String(Launch.apply(Kind.probe())), "apply probe")
    assert_equal(String(Launch.check()), "check")
    assert_equal(String(Launch.resume(service("js-agent"))), "resume js-agent")
    assert_equal(Launch.drain(service("tierstore")).service_name(), service("tierstore"))
    assert_equal(Launch.resume(service("js-agent")).service_name(), service("js-agent"))


def test_a_launch_is_equal_by_its_step_its_service_and_its_kind() raises:
    assert_true(Launch.stage() == Launch.stage())
    assert_true(Launch.check() != Launch.stage())
    assert_true(Launch.drain(service("a")) == Launch.drain(service("a")))
    assert_true(Launch.drain(service("a")) != Launch.drain(service("b")))
    assert_true(Launch.drain(service("a")) != Launch.resume(service("a")))
    assert_true(Launch.apply(Kind.linux()) == Launch.apply(Kind.linux()))
    assert_true(Launch.apply(Kind.linux()) != Launch.apply(Kind.reboot()))
    assert_true(Launch.apply(Kind.linux()) != Launch.check())
    assert_false(Launch.resume(service("a")) != Launch.resume(service("a")))


def test_an_ending_writes_as_rusts_debug_does() raises:
    assert_equal(String(Ending.done()), "Done")
    assert_equal(String(Ending.deferred("why")), 'Deferred("why")')
    assert_equal(String(Ending.halted("why")), 'Halted("why")')
    assert_true(Ending.done() == Ending.done())
    assert_true(Ending.deferred("a") == Ending.deferred("a"))
    assert_true(Ending.deferred("a") != Ending.deferred("b"))
    assert_true(Ending.deferred("a") != Ending.halted("a"))
    assert_true(Ending.halted("a") != Ending.halted("b"))
    assert_true(Ending.done() != Ending.halted(""))


def test_an_action_writes_one_word_each_and_compares_by_its_parts() raises:
    assert_equal(String(Action.launching(Launch.stage())), "stage")
    assert_equal(String(Action.launching(Launch.drain(service("tierstore")))), "drain tierstore")
    assert_equal(String(Action.wait(Kind.linux())), "wait for the reboot of linux")
    assert_equal(String(Action.end(Ending.done())), "done")
    assert_equal(String(Action.end(Ending.deferred("why"))), "deferred")
    assert_equal(String(Action.end(Ending.halted("why"))), "halted")
    assert_true(Action.launching(Launch.check()) == Action.launching(Launch.check()))
    assert_true(Action.launching(Launch.check()) != Action.launching(Launch.stage()))
    assert_true(Action.wait(Kind.linux()) == Action.wait(Kind.linux()))
    assert_true(Action.wait(Kind.linux()) != Action.wait(Kind.reboot()))
    assert_true(Action.end(Ending.done()) == Action.end(Ending.done()))
    assert_true(Action.end(Ending.halted("a")) != Action.end(Ending.halted("b")))
    assert_true(Action.end(Ending.done()) != Action.launching(Launch.check()))
    assert_true(Action.wait(Kind.linux()) != Action.end(Ending.done()))


def test_an_outcome_writes_as_rusts_debug_does() raises:
    assert_equal(String(Outcome.ok()), "Ok")
    assert_equal(String(Outcome.failed("d")), 'Failed("d")')
    assert_equal(String(Outcome.deferred("d")), 'Deferred("d")')
    assert_true(Outcome.ok() == Outcome.ok())
    assert_true(Outcome.failed("a") == Outcome.failed("a"))
    assert_true(Outcome.failed("a") != Outcome.failed("b"))
    assert_true(Outcome.failed("a") != Outcome.deferred("a"))
    assert_true(Outcome.ok() != Outcome.failed(""))


def test_an_event_is_named_and_compared_by_all_its_fields() raises:
    assert_equal(Event.started().name(), "started")
    assert_equal(Event.ended(Outcome.ok()).name(), "ended")
    assert_equal(Event.reboot_under_way(boot(1)).name(), "reboot under way")
    assert_equal(Event.boot_id_read(boot(1)).name(), "boot id read")
    assert_equal(Event.version_read(True).name(), "version read")
    assert_equal(Event.retried(2, None).name(), "retried")
    assert_equal(Event.put_back(2).name(), "put back")
    assert_equal(String(Event.put_back(2)), "put back")
    assert_true(Event.started() == Event.started())
    assert_true(Event.started() != Event.ended(Outcome.ok()))
    assert_true(Event.ended(Outcome.ok()) == Event.ended(Outcome.ok()))
    assert_true(Event.ended(Outcome.ok()) != Event.ended(Outcome.failed("x")))
    assert_true(Event.reboot_under_way(boot(1)) == Event.reboot_under_way(boot(1)))
    assert_true(Event.reboot_under_way(boot(1)) != Event.reboot_under_way(boot(2)))
    assert_true(Event.boot_id_read(boot(1)) == Event.boot_id_read(boot(1)))
    assert_true(Event.boot_id_read(boot(1)) != Event.boot_id_read(boot(2)))
    assert_true(Event.boot_id_read(boot(1)) != Event.reboot_under_way(boot(1)))
    assert_true(Event.version_read(True) == Event.version_read(True))
    assert_true(Event.version_read(True) != Event.version_read(False))
    assert_true(Event.retried(2, Optional[BootId](boot(1))) == Event.retried(2, Optional[BootId](boot(1))))
    assert_true(Event.retried(2, Optional[BootId](boot(1))) != Event.retried(3, Optional[BootId](boot(1))))
    assert_true(Event.retried(2, Optional[BootId](boot(1))) != Event.retried(2, Optional[BootId](boot(2))))
    assert_true(Event.retried(2, Optional[BootId](boot(1))) != Event.retried(2, None))
    assert_true(Event.retried(2, None) == Event.retried(2, None))
    assert_true(Event.put_back(2) == Event.put_back(2))
    assert_true(Event.put_back(2) != Event.put_back(3))
    assert_true(Event.put_back(2) != Event.retried(2, None))


def test_a_transition_error_writes_the_event_and_where_the_turn_stands() raises:
    var error = TransitionError("started", "halted")
    assert_equal(String(error), "the event started does not fit a maintenance turn at halted")
    assert_true(error == TransitionError("started", "halted"))
    assert_true(error != TransitionError("ended", "halted"))
    assert_true(error != TransitionError("started", "done"))


def test_a_turn_is_equal_by_its_record_and_its_action() raises:
    var one = record(kinds_of(Kind.linux()), ["a"])
    var other = record(kinds_of(Kind.reboot()), ["a"])
    var action = Action.launching(Launch.stage())
    assert_true(Turn(one.copy(), action.copy()) == Turn(one.copy(), action.copy()))
    assert_true(Turn(one.copy(), action.copy()) != Turn(other.copy(), action.copy()))
    assert_true(Turn(one.copy(), action.copy()) != Turn(one.copy(), Action.launching(Launch.check())))


def test_a_maintenance_step_writes_drain_or_resume() raises:
    assert_equal(String(MaintenanceStep.drain()), "Drain")
    assert_equal(String(MaintenanceStep.resume()), "Resume")
    assert_true(MaintenanceStep.drain() == MaintenanceStep.drain())
    assert_true(MaintenanceStep.drain() != MaintenanceStep.resume())


def test_a_maintenance_outcome_writes_succeeded_deferred_or_failed() raises:
    assert_equal(String(MaintenanceOutcome.succeeded()), "Succeeded")
    assert_equal(String(MaintenanceOutcome.deferred()), "Deferred")
    assert_equal(String(MaintenanceOutcome.failed()), "Failed")
    assert_true(MaintenanceOutcome.failed() == MaintenanceOutcome.failed())
    assert_true(MaintenanceOutcome.failed() != MaintenanceOutcome.deferred())
    assert_true(MaintenanceOutcome.succeeded() != MaintenanceOutcome.failed())


def test_a_maintenance_exit_is_equal_by_its_outcome_its_exit_and_its_deadline() raises:
    var base = MaintenanceExit(MaintenanceOutcome.deferred(), exit_of(Optional[Int](75)), True)
    assert_true(base == MaintenanceExit(MaintenanceOutcome.deferred(), exit_of(Optional[Int](75)), True))
    assert_true(base != MaintenanceExit(MaintenanceOutcome.failed(), exit_of(Optional[Int](75)), True))
    assert_true(base != MaintenanceExit(MaintenanceOutcome.deferred(), exit_of(Optional[Int](1)), True))
    assert_true(base != MaintenanceExit(MaintenanceOutcome.deferred(), exit_of(Optional[Int](75)), False))


def _seen(service: String, step: String, args: String, params: String, executable: String, unit: String, bound: Bound) -> Seen:
    var list: List[String] = [args]
    return Seen(service, step, list^, params, executable, unit, bound)


def test_a_seen_run_is_equal_by_every_part_of_the_call() raises:
    var five = Bound.seconds(5)
    var base = _seen("svc", "drain", "update-hook", "/state/p", "/pkg/hook", "unit-1", five)
    assert_true(base == _seen("svc", "drain", "update-hook", "/state/p", "/pkg/hook", "unit-1", five))
    assert_true(base != _seen("other", "drain", "update-hook", "/state/p", "/pkg/hook", "unit-1", five))
    assert_true(base != _seen("svc", "resume", "update-hook", "/state/p", "/pkg/hook", "unit-1", five))
    assert_true(base != _seen("svc", "drain", "other-hook", "/state/p", "/pkg/hook", "unit-1", five))
    assert_true(base != _seen("svc", "drain", "update-hook", "/state/q", "/pkg/hook", "unit-1", five))
    assert_true(base != _seen("svc", "drain", "update-hook", "/state/p", "/pkg/other", "unit-1", five))
    assert_true(base != _seen("svc", "drain", "update-hook", "/state/p", "/pkg/hook", "unit-2", five))
    assert_true(base != _seen("svc", "drain", "update-hook", "/state/p", "/pkg/hook", "unit-1", Bound.unbounded()))
    var none = Seen("svc", "drain", List[String](), "/state/p", "/pkg/hook", "unit-1", five)
    assert_true(base != none)
    assert_true(String(base).startswith("Seen { service: svc, step: drain"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
