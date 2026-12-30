# =============================================================================
# test_maintain_resume_b.mojo -- a maintenance turn that stops and is resumed from its run record, second half: a record that
# ended, a sequencer that holds the host, a record that cannot be read, a turn that stopped and alerted, the order sent again after
# a restart and the daemon's own start.
# =============================================================================
#
# The port of the last seven tests of crates/hostkeeper-daemon/tests/maintain_resume.rs (the first seven are
# test_maintain_resume_a.mojo):
#   * test_nothing_is_resumed_when_the_turn_in_the_record_has_ended: an ended turn is not resumed and nothing more is launched.
#     Catches a start that runs a finished turn again.
#   * test_nothing_is_resumed_while_a_sequencer_holds_the_host: with the host's sequencer held an unfinished record is not resumed
#     (none, nothing launched, the record as it was); once the hold is let go it resumes and finishes. Catches two sequencers on one
#     host.
#   * test_a_corrupt_record_is_not_resumed_and_the_reason_is_logged: none, nothing launched, the file as it was, one line says why.
#     Catches a start that resumes, or overwrites, a record it cannot read.
#   * test_a_record_of_a_newer_schema_is_not_resumed_and_the_reason_is_logged: not resumed, not touched, the line names the schema.
#     Catches a start that resumes a record of a newer hostkeeper.
#   * test_a_turn_stopped_mid_way_alerts_with_the_run_named: an interruption `store_failed` with the run named, one
#     `maintenance_stopped` alert with the same words, the record at the step that was launched. Catches a turn that stops silently.
#   * test_the_order_sent_again_after_a_restart_resumes_the_same_turn: a higher try of the same order resumes and finishes the turn
#     with exactly the steps of one turn; a further resend answers the end again (`resent`) and launches nothing. Catches an order
#     sent again after a restart that starts the turn over or relaunches finished steps.
#   * test_the_daemon_start_resumes_an_unfinished_turn: the start resumes the unfinished turn on a thread of its own, which ends the
#     turn (the stage cut short is launched again, then the rest); a start with no record resumes nothing. Catches a daemon start
#     that leaves a turn where a crash stopped it.
#
# Deviations from the Rust, none a weaker assertion: the hold is `daemon.ctx.maintenance.hold(order)`, ended by hand with
# `release()`; the start's `join_maintenance` is called before `end()`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceKind
from hostkeeper_steps._sys import mkdir_p, read_text, write_private
from hostkeeper_steps.maintenance_machine import Ending
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_record import MaintenanceRecord, RunStep
from hostkeeper_steps.record_store import CrashPoint

from hostkeeper_daemon_maintenance.drive import unfinished
from hostkeeper_daemon_maintenance.runs import Driven
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.start import startup
from hostkeeper_daemon.testing_assert import alerting, lines, succeeded, succeeded_resent
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_launcher_maintain import launched
from hostkeeper_daemon.testing_maintain import (
    ORDER,
    assert_driven,
    assert_nothing_driven,
    assert_record,
    done_record,
    fleet,
    full_turn,
    kinds_of,
    maintain,
    order_of,
    plain,
    record,
    record_file,
    stop_at,
    strings,
    terms,
)
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.testing_rig import PlainRig

comptime _LINUX = MaintenanceKind.MAINTENANCE_KIND_LINUX


def _alpha_beta_done() raises -> MaintenanceRecord:
    return done_record([RecordKind.linux()], strings("alpha", "beta"))


# Proves a record whose turn ended is not resumed (none) and launches nothing more. Catches a start that runs a finished turn
# again.
def test_nothing_is_resumed_when_the_turn_in_the_record_has_ended() raises:
    var rig = PlainRig.new("resume_ended_record", NoHook())
    fleet(rig)
    assert_equal(rig.daemon().order(maintain(kinds_of(_LINUX))), succeeded())
    var launches = launched(rig.launcher)
    var ended = record(rig).value().copy()
    assert_nothing_driven(rig.daemon().resume_maintenance())
    assert_equal(launched(rig.launcher), launches)
    assert_record(rig, ended)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that while the host's sequencer is held an unfinished record is not resumed (none, nothing launched, the record as it
# was), and once the hold is let go the same record resumes and the turn finishes. Catches two sequencers on one host.
def test_nothing_is_resumed_while_a_sequencer_holds_the_host() raises:
    var rig = PlainRig.new("resume_held", NoHook())
    fleet(rig)
    var reply = rig.daemon().with_maintenance_crash_gate(stop_at(CrashPoint.before_write(3))).order(
        maintain(kinds_of(_LINUX))
    )
    assert_true(reply.kind == Reply.INTERRUPTED, String(reply))
    var stopped = record(rig).value().copy()
    assert_true(unfinished(stopped))
    var launches = launched(rig.launcher)
    assert_equal(launches, strings("hostkeeper prepare"))

    var daemon = rig.daemon()
    var held = daemon.ctx.maintenance.hold(String(ORDER))
    var none = daemon.resume_maintenance()
    held^.release()
    assert_nothing_driven(none)
    assert_equal(launched(rig.launcher), launches)
    assert_record(rig, stopped)

    assert_driven(daemon.resume_maintenance(), Driven.ended(Ending.done()))
    assert_record(rig, _alpha_beta_done())
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a corrupt record is not resumed (none, nothing launched), the file is left as it was, and one line says why (starting
# `hostkeeper daemon: maintenance run record not resumed: the maintenance record is not readable: `). Catches a start that resumes,
# or overwrites, a record it cannot read.
def test_a_corrupt_record_is_not_resumed_and_the_reason_is_logged() raises:
    var rig = PlainRig.new("resume_corrupt", NoHook())
    plain(rig, "alpha", "1.0.0")
    var file = record_file(rig)
    mkdir_p(rig.maintenance_dir())
    write_private(file, String("this is not a record").as_bytes())
    var made = alerting(rig.daemon())
    var daemon = made[0].copy()
    var log = made[1].copy()
    assert_nothing_driven(daemon.resume_maintenance())
    assert_equal(len(launched(rig.launcher)), 0)
    var said = lines(log)
    assert_equal(len(said), 1)
    assert_true(
        said[0].startswith(
            "hostkeeper daemon: maintenance run record not resumed: the maintenance record is not readable: "
        ),
        said[0],
    )
    assert_equal(read_text(file), "this is not a record")
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a record of schema 99 is not resumed and not touched, and the one line names its schema, word for word. Catches a start
# that resumes a record of a newer hostkeeper.
def test_a_record_of_a_newer_schema_is_not_resumed_and_the_reason_is_logged() raises:
    var rig = PlainRig.new("resume_newer", NoHook())
    plain(rig, "alpha", "1.0.0")
    var file = record_file(rig)
    mkdir_p(rig.maintenance_dir())
    var text = String('{"schema": 99}')
    write_private(file, text.as_bytes())
    var made = alerting(rig.daemon())
    var daemon = made[0].copy()
    var log = made[1].copy()
    assert_nothing_driven(daemon.resume_maintenance())
    assert_equal(len(launched(rig.launcher)), 0)
    assert_equal(
        lines(log),
        strings(
            "hostkeeper daemon: maintenance run record not resumed: the maintenance record has schema 99, of a newer hostkeeper; it is left as it is"
        ),
    )
    assert_equal(read_text(file), text)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that when the record cannot be written mid-turn the reply is an interruption `store_failed` with the run named, one
# `maintenance_stopped` alert carries the same words, and the record stays at the step that was launched. Catches a turn that
# stops silently.
def test_a_turn_stopped_mid_way_alerts_with_the_run_named() raises:
    var rig = PlainRig.new("resume_alert", NoHook())
    fleet(rig)
    var made = alerting(rig.daemon().with_maintenance_crash_gate(stop_at(CrashPoint.before_write(3))))
    var daemon = made[0].copy()
    var log = made[1].copy()
    var reply = daemon.order(maintain(kinds_of(_LINUX)))
    var why = "maintenance run run-1: stopped at BeforeWrite(3)"
    assert_true(reply.kind == Reply.INTERRUPTED, String(reply))
    assert_true(reply.refusal() == Optional[Refusal](Refusal.STORE_FAILED), String(reply))
    assert_equal(reply.detail, why)
    var alerts = List[String]()
    var said = lines(log)
    for i in range(len(said)):
        if "alert=" in said[i]:
            alerts.append(said[i])
    assert_equal(alerts, strings("hostkeeper daemon: level=error alert=maintenance_stopped " + why))
    var held = record(rig).value().copy()
    assert_true(held.running)
    assert_true(held.step == RunStep.stage())
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that with the record durable after the cutover ended, a higher try of the same order resumes the turn and finishes it, so
# the steps launched in all are exactly those of one turn, and a further resend answers the end again (`resent`) and launches
# nothing. Catches an order sent again after a restart that starts the turn over or relaunches finished steps.
def test_the_order_sent_again_after_a_restart_resumes_the_same_turn() raises:
    var rig = PlainRig.new("resume_resent", NoHook())
    fleet(rig)
    var kinds = kinds_of(_LINUX)
    var reply = rig.daemon().with_maintenance_crash_gate(stop_at(CrashPoint.after_write(9))).order(maintain(kinds))
    assert_true(reply.kind == Reply.INTERRUPTED, String(reply))
    assert_equal(
        launched(rig.launcher),
        strings("hostkeeper prepare", "alpha drain", "beta drain", "hostkeeper cutover"),
    )

    var again = order_of(String(ORDER), 2, terms(kinds, Optional[UInt64]()))
    assert_equal(rig.daemon().order(again), succeeded())
    assert_equal(launched(rig.launcher), full_turn())
    assert_record(rig, _alpha_beta_done())

    assert_equal(rig.daemon().order(again), succeeded_resent())
    assert_equal(launched(rig.launcher), full_turn())
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the start resumes the unfinished turn of the run record on a thread of its own, which ends the turn (the stage cut short
# is launched again, then the rest of the turn), a second `join_maintenance` is none, and a start with no record resumes nothing.
# Catches a daemon start that leaves a turn where a crash stopped it.
def test_the_daemon_start_resumes_an_unfinished_turn() raises:
    var rig = PlainRig.new("resume_at_start", NoHook())
    fleet(rig)
    var reply = rig.daemon().with_maintenance_crash_gate(stop_at(CrashPoint.before_write(3))).order(
        maintain(kinds_of(_LINUX))
    )
    assert_true(reply.kind == Reply.INTERRUPTED, String(reply))
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare"))

    var started = startup(rig.settings(), rig.ports(), own_version())
    assert_driven(started.join_maintenance(), Driven.ended(Ending.done()), "the turn the start resumed")
    assert_nothing_driven(started.join_maintenance(), "a second join")
    assert_record(rig, _alpha_beta_done())
    var expected = strings("hostkeeper prepare")
    var rest = full_turn()
    for i in range(len(rest)):
        expected.append(rest[i])
    assert_equal(launched(rig.launcher), expected)
    started^.end()

    var empty = PlainRig.new("resume_at_start_none", NoHook())
    var idle = startup(empty.settings(), empty.ports(), own_version())
    assert_nothing_driven(idle.join_maintenance(), "a start with no record")
    idle^.end()
    _ = rig.state  # the scratch directory goes with the last use: keep it until here
    _ = empty.state  # the scratch directory goes with the last use: keep it until here
    _ = rig.state  # the scratch directory goes with the last use: keep it until here
    _ = empty.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
