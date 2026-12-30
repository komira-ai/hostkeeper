# =============================================================================
# test_maintenance_repair.mojo -- a repair turn (host health alerts design, section 6), as the transition function answers it: no
# stage, each service drained, then held for repair in place of an apply, with no cutover and no verify; a deferred drain holds it
# too; Put back resumes the drained services in reverse and ends it done; Retry is refused.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/maintenance_run/repair.rs, every test of it. The Rust record is read and written with
# serde_json; here the record's JSON is `maintenance_json`'s (`record_to_json`, `record_from_value`). The held action is
# `maintenance_rig.held()`.
#
# Tests (each: what it proves; Catches: the defect it finds):
#   * test_a_repair_turn_drains_each_service_and_is_then_held_for_repair: a repair turn over two services launches their two drains
#     and nothing else, then stands halted `held_for_repair` at the apply step, a halt read from the record and not written to its
#     `halted`, with both services drained and no kind applied. Catches a repair turn that stages, applies or checks, or is not held
#     once drained.
#   * test_a_repair_turn_with_no_service_to_drain_is_held_at_once: with no service the turn is held at once and launches nothing.
#     Catches a repair turn with no service that launches anything or ends.
#   * test_the_repair_kind_is_written_and_named_repair: the record's JSON holds the kind `repair`, reads back as a repair turn, the
#     kind's name is `repair` and a turn of another kind is no repair. Catches a repair turn written under another name or a record
#     that does not read back as one.
#   * test_a_repair_turn_whose_drain_defers_halts_and_resumes_nothing: a drain that defers (exit 75) halts with the drain's reason,
#     keeps the service drained, resumes nothing and is not deferred. Catches a repair turn put back as a deferral would be, which
#     would end the cordon with no operator.
#   * test_a_put_back_of_a_held_repair_turn_resumes_in_reverse_and_ends_done: Put back of a held turn resumes tierstore and then
#     js-agent under try 2 with the note `held_for_repair`, and ends done with nothing drained and nothing applied. Catches a Put back
#     that does not resume in reverse, drops the note, keeps the old try or does not end done.
#   * test_a_put_back_of_a_repair_turn_halted_by_its_drain_resumes_it: Put back of a turn halted by a failed drain resumes that
#     service with the drain's reason as the note and ends done. Catches a Put back that does not resume what was drained.
#   * test_a_retry_of_a_repair_turn_is_refused: held for repair or halted by a failed drain, a repair turn refuses Retry ("retried" at
#     "halted") and nothing of it changes. Catches a Retry that lifts a repair cordon.
#   * test_a_held_repair_turn_launches_nothing_when_started: `Started` of a held turn is refused ("started" at "halted"). Catches a
#     held repair turn that launches a step when it is started again after a daemon restart.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName

from hostkeeper_steps._json import parse
from hostkeeper_steps.maintenance_json import record_from_value, record_to_json
from hostkeeper_steps.maintenance_machine import Action, Ending, Event, Launch, Outcome, TransitionError, next_action
from hostkeeper_steps.maintenance_record import HELD_FOR_REPAIR, Kind, MaintenanceRecord, RunStep
from hostkeeper_steps.maintenance_rig import (
    defer_,
    drain,
    fail,
    held,
    kinds_of,
    on,
    record,
    refused,
    resume,
    run_step,
    service,
)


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


def _none_applied(rec: MaintenanceRecord) -> Bool:
    for i in range(len(rec.kinds)):
        if rec.kinds[i].applied:
            return False
    return True


struct _Drained(Copyable, Movable):
    """Every step a repair turn launches, each ended well, and the record and action it stands at once nothing more is launched."""

    var launches: String
    var record: MaintenanceRecord
    var next: Action

    def __init__(out self, var launches: String, var record: MaintenanceRecord, var next: Action):
        self.launches = launches^
        self.record = record^
        self.next = next^


def _drained(services: List[String]) raises -> _Drained:
    var rec = record(kinds_of(Kind.repair()), services)
    var launches = String()
    var next = next_action(rec)
    while next.kind == Action.LAUNCH:
        var stepped = run_step(rec, Outcome.ok())
        if launches.byte_length() > 0:
            launches += "|"
        launches += String(stepped.launch)
        rec = stepped.record.copy()
        next = stepped.action.copy()
    return _Drained(launches^, rec^, next^)


def test_a_repair_turn_drains_each_service_and_is_then_held_for_repair() raises:
    var fresh = record(kinds_of(Kind.repair()), ["js-agent", "tierstore"])
    assert_true(fresh.repairs())
    assert_equal(next_action(fresh), drain("js-agent"))
    var got = _drained(["js-agent", "tierstore"])
    assert_equal(got.launches, "drain js-agent|drain tierstore")
    assert_equal(got.next, held())
    assert_equal(next_action(got.record), held())
    assert_false(Bool(got.record.halted))
    assert_equal(got.record.step, RunStep.apply())
    assert_equal(_names(got.record.drained), "js-agent,tierstore")
    assert_true(_none_applied(got.record))


def test_a_repair_turn_with_no_service_to_drain_is_held_at_once() raises:
    var rec = record(kinds_of(Kind.repair()), List[String]())
    assert_equal(next_action(rec), held())
    var got = _drained(List[String]())
    assert_equal(got.launches, "")
    assert_equal(got.next, held())


def test_the_repair_kind_is_written_and_named_repair() raises:
    var rec = record(kinds_of(Kind.repair()), ["js-agent"])
    var written = record_to_json(rec)
    assert_true('"kinds":[{"kind":"repair","applied":false}]' in written)
    var read = record_from_value(parse(written))
    assert_true(read.repairs())
    assert_equal(String(Kind.repair()), "repair")
    assert_false(record(kinds_of(Kind.linux()), ["js-agent"]).repairs())


def test_a_repair_turn_whose_drain_defers_halts_and_resumes_nothing() raises:
    var rec = record(kinds_of(Kind.repair()), ["js-agent", "tierstore"])
    var stepped = run_step(rec, defer_("exit 75"))
    assert_equal(stepped.launch, Launch.drain(service("js-agent")))
    var reason = String("drain js-agent: exit 75")
    assert_equal(stepped.action, Action.end(Ending.halted(reason)))
    assert_true(_is(stepped.record.halted, reason))
    assert_false(Bool(stepped.record.deferred))
    assert_equal(_names(stepped.record.drained), "js-agent")


def test_a_put_back_of_a_held_repair_turn_resumes_in_reverse_and_ends_done() raises:
    var held_rec = _drained(["js-agent", "tierstore"]).record.copy()
    var turn = on(held_rec, Event.put_back(2))
    assert_equal(turn.action, resume("tierstore"))
    assert_true(_is(turn.record.put_back, String(HELD_FOR_REPAIR)))
    assert_equal(turn.record.order_try, UInt64(2))
    assert_equal(turn.record.step, RunStep.put_back())
    var first = run_step(turn.record, Outcome.ok())
    assert_equal(first.action, resume("js-agent"))
    var second = run_step(first.record, Outcome.ok())
    assert_equal(second.action, Action.end(Ending.done()))
    assert_equal(next_action(second.record), Action.end(Ending.done()))
    assert_equal(len(second.record.drained), 0)
    assert_true(_none_applied(second.record))


def test_a_put_back_of_a_repair_turn_halted_by_its_drain_resumes_it() raises:
    var rec = record(kinds_of(Kind.repair()), ["js-agent"])
    var halted = run_step(rec, fail("exit 1"))
    var turn = on(halted.record, Event.put_back(2))
    assert_equal(turn.action, resume("js-agent"))
    assert_true(_is(turn.record.put_back, "drain js-agent: exit 1"))
    var ended = run_step(turn.record, Outcome.ok())
    assert_equal(ended.action, Action.end(Ending.done()))


def _refuses_retry(rec: MaintenanceRecord) raises:
    var error = refused(rec, Event.retried(2, None))
    assert_equal(error, TransitionError("retried", "halted"))
    assert_equal(rec.order_try, UInt64(1))


def test_a_retry_of_a_repair_turn_is_refused() raises:
    var held_rec = _drained(["js-agent"]).record.copy()
    var failed = run_step(record(kinds_of(Kind.repair()), ["js-agent"]), fail("exit 1"))
    _refuses_retry(held_rec)
    _refuses_retry(failed.record)


def test_a_held_repair_turn_launches_nothing_when_started() raises:
    var held_rec = _drained(["js-agent"]).record.copy()
    assert_equal(refused(held_rec, Event.started()), TransitionError("started", "halted"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
