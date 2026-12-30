# =============================================================================
# test_maintenance_driven.mojo -- the daemon's answer to the order of a turn that stopped where the sequencer left it
# (`hostkeeper_daemon.maintenance_driven.driven_reply`).
# =============================================================================
#
# New in the Mojo port (the Rust `Driven::reply` is reached only through orders); one test per answer, each over every `resent`:
#   * test_a_turn_that_ended_done_answers_succeeded: `Finished` succeeded with no reason, `resent` as given. Catches a done turn
#     answered with a reason or another verdict.
#   * test_a_turn_that_ended_deferred_answers_deferred_with_the_reason: `Finished` deferred with the reason. Catches a deferral
#     answered as a failure.
#   * test_a_turn_that_ended_halted_answers_halt_with_the_reason: `Finished` halt with the reason. Catches a halt answered as done.
#   * test_a_turn_waiting_for_a_reboot_answers_running: `Running`, whatever `resent` says (a running answer is never resent). Catches
#     a wait answered as an end.
#   * test_a_turn_stopped_answers_interrupted_store_failed_with_why: `Interrupted` `store_failed` with the words of why. Catches a
#     stopped turn answered as finished.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_hook import Verdict
from hostkeeper_steps.maintenance_machine import Ending
from hostkeeper_steps.maintenance_record import Kind as RecordKind

from hostkeeper_daemon_maintenance.runs import Driven
from hostkeeper_daemon.maintenance_driven import driven_reply
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import deferred, halted, halted_resent, succeeded, succeeded_resent


def test_a_turn_that_ended_done_answers_succeeded() raises:
    assert_equal(driven_reply(Driven.ended(Ending.done()), False), succeeded())
    assert_equal(driven_reply(Driven.ended(Ending.done()), True), succeeded_resent())


def test_a_turn_that_ended_deferred_answers_deferred_with_the_reason() raises:
    assert_equal(driven_reply(Driven.ended(Ending.deferred(String("stage: exit 75"))), False), deferred("stage: exit 75"))
    var again = Reply.finished(Verdict.deferred(Optional[UInt64]()), Optional[String]("stage: exit 75"), True)
    assert_equal(driven_reply(Driven.ended(Ending.deferred(String("stage: exit 75"))), True), again)


def test_a_turn_that_ended_halted_answers_halt_with_the_reason() raises:
    assert_equal(driven_reply(Driven.ended(Ending.halted(String("apply linux: exit 1"))), False), halted("apply linux: exit 1"))
    assert_equal(
        driven_reply(Driven.ended(Ending.halted(String("apply linux: exit 1"))), True), halted_resent("apply linux: exit 1")
    )


def test_a_turn_waiting_for_a_reboot_answers_running() raises:
    assert_equal(driven_reply(Driven.waiting(RecordKind.linux()), False), Reply.running())
    assert_equal(driven_reply(Driven.waiting(RecordKind.linux()), True), Reply.running())


def test_a_turn_stopped_answers_interrupted_store_failed_with_why() raises:
    var why = "maintenance run run-1: stopped at BeforeWrite(3)"
    assert_equal(driven_reply(Driven.stopped(why), False), Reply.interrupted(Refusal.STORE_FAILED, why))
    assert_equal(driven_reply(Driven.stopped(why), True), Reply.interrupted(Refusal.STORE_FAILED, why))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
