# =============================================================================
# test_maintain_resume_a.mojo -- a maintenance turn that stops and is resumed from its run record, first half: a stop at every
# write of the record, a reboot in the middle of the apply, the `reboot` kind, the boot id that cannot be read and a start with no
# turn to resume.
# =============================================================================
#
# The port of the first seven tests of crates/hostkeeper-daemon/tests/maintain_resume.rs (the other seven are
# test_maintain_resume_b.mojo):
#   * test_a_turn_stopped_at_any_write_of_its_record_resumes_to_the_same_end: stopped before and after each of the 15 writes of the
#     record, then resumed (or the order sent again when there is no record), every time the same steps in the same order as the
#     turn never stopped, done, every kind applied, the same record. Catches a resume that skips a step, launches a step finished
#     earlier, or ends the turn in a different state.
#   * test_a_reboot_in_the_apply_continues_with_the_next_kind_and_not_the_finished_one: the `macos` cutover asks for a reboot; a
#     restart on the same boot launches it once more and keeps waiting with the record unchanged; on the new boot `xcode` is applied
#     alone, then the check. Catches a resume after a reboot that applies the kind again, or skips the next one.
#   * test_a_reboot_kind_after_a_kind_that_rebooted_is_applied_without_a_second_reboot: only the Linux cutover is launched; no
#     params file names the `reboot` kind. Catches a `reboot` kind that reboots the host a second time.
#   * test_the_reboot_kind_is_applied_in_the_same_write_as_the_reboot_it_rode_on: after the first write of the resume both kinds
#     are applied, so a restart there resumes at the check. Catches a second reboot asked for after a restart.
#   * test_a_reboot_kind_with_no_earlier_reboot_launches_its_cutover: a run of `reboot` alone launches the hook's cutover for it.
#     Catches a `reboot` kind applied without anything asking for the reboot.
#   * test_a_boot_id_that_cannot_be_read_keeps_the_turn_waiting_and_is_logged: the turn keeps waiting, launches nothing, leaves the
#     record and logs two lines; once the boot id reads again and is new, the turn finishes. Catches a turn that goes on when the
#     boot id cannot be read.
#   * test_nothing_is_resumed_when_there_is_no_record: no record gives none, launches nothing and says nothing. Catches a start that
#     makes up a turn.
#
# Deviations from the Rust, none a weaker assertion: the gate that counts writes is `CrashGate.never()` whose `before_writes()` is
# the most `BeforeWrite(n)` crossed; `rig.reboot()` is `testing_rig_boot.reboot`; `rig.clock.set_boot_id` and `lose_boot_id` are the
# clock's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceKind, MaintenanceStep
from hostkeeper_steps.maintenance_machine import Ending
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_record import RunStep
from hostkeeper_steps.record_store import CrashGate, CrashPoint

from hostkeeper_daemon_maintenance.drive import unfinished
from hostkeeper_daemon_maintenance.hook_params import Kind as HookKind
from hostkeeper_daemon_maintenance.run_state import run_state
from hostkeeper_daemon_maintenance.runs import Driven
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import alerting, lines, succeeded
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_launcher_maintain import (
    during_additive_reboot_on_cutover,
    launched,
    params_of,
)
from hostkeeper_daemon.testing_maintain import (
    FULL_TURN_WRITES,
    assert_driven,
    assert_no_record,
    assert_nothing_driven,
    assert_record,
    boot,
    done_record,
    fleet,
    kinds_of,
    maintain,
    once_each,
    full_turn,
    plain,
    record,
    stop_at,
    strings,
)
from hostkeeper_daemon.testing_rig import PlainRig
from hostkeeper_daemon.testing_rig_boot import reboot

comptime _LINUX = MaintenanceKind.MAINTENANCE_KIND_LINUX
comptime _MACOS = MaintenanceKind.MAINTENANCE_KIND_MACOS
comptime _REBOOT = MaintenanceKind.MAINTENANCE_KIND_REBOOT


def _names(text: String, kind: String) -> Bool:
    """Whether the params text `text` names `kind` (quoted)."""
    return '"' + kind + '"' in text


# Proves a turn stopped before and after every write of its record (15 writes: the new turn, then the start and the end of each of
# its seven steps), then resumed (or, with no record yet, the order sent again), launches every time the same steps in the same
# order as the turn that was never stopped (a step cut short is launched again), ends done with every kind applied and nothing
# drained, and leaves the same record. Catches a resume that skips a step, launches a step finished earlier, or ends the turn in a
# different state.
def test_a_turn_stopped_at_any_write_of_its_record_resumes_to_the_same_end() raises:
    var kinds = kinds_of(_LINUX)
    var rig = PlainRig.new("resume_clean", NoHook())
    fleet(rig)
    var counting = CrashGate.never()
    assert_equal(rig.daemon().with_maintenance_crash_gate(counting.copy()).order(maintain(kinds)), succeeded())
    var clean = once_each(launched(rig.launcher))
    assert_equal(clean, full_turn())
    assert_equal(counting.before_writes(), 1 + 2 * len(clean))
    assert_equal(counting.before_writes(), FULL_TURN_WRITES)
    var clean_record = record(rig).value().copy()
    var expected = done_record([RecordKind.linux()], strings("alpha", "beta"))
    assert_equal(clean_record, expected)

    for n in range(1, FULL_TURN_WRITES + 1):
        for when in range(2):
            var label = ("before " if when == 0 else "after ") + String(n)
            var at = CrashPoint.before_write(UInt64(n)) if when == 0 else CrashPoint.after_write(UInt64(n))
            var turn = PlainRig.new("resume_" + ("before_" if when == 0 else "after_") + String(n), NoHook())
            fleet(turn)
            var reply = turn.daemon().with_maintenance_crash_gate(stop_at(at)).order(maintain(kinds))
            # The first write is the new turn's: nothing has run, the order is refused.
            if n == 1:
                assert_true(reply.kind == Reply.REFUSED, label + ": " + String(reply))
            else:
                assert_true(reply.kind == Reply.INTERRUPTED, label + ": " + String(reply))
            assert_true(reply.refusal() == Optional[Refusal](Refusal.STORE_FAILED), label + ": " + String(reply))

            var restarted = turn.daemon()
            var held = record(turn)
            if not held:
                assert_equal(restarted.order(maintain(kinds)), succeeded(), label + ": the order sent again")
            elif unfinished(held.value()):
                assert_driven(restarted.resume_maintenance(), Driven.ended(Ending.done()), label + ": the resumed turn")
            else:
                assert_nothing_driven(restarted.resume_maintenance(), label + ": a durable last write has nothing to resume")
            assert_equal(once_each(launched(turn.launcher)), clean, label + ": the steps launched")
            assert_record(turn, clean_record, label + ": the record")
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that when the `macos` cutover asks for a reboot the turn waits (`Running`, the record says `rebooting` and holds the boot
# id), a restart on the same boot launches the `macos` cutover once more (which asks again) and keeps waiting with the record
# unchanged, and on the new boot the next kind (`xcode`) is applied alone, then the check, with `macos` applied once. Catches a
# resume after a reboot that applies the kind again, or skips the next one.
def test_a_reboot_in_the_apply_continues_with_the_next_kind_and_not_the_finished_one() raises:
    var rig = PlainRig.new("resume_reboot_next", NoHook())
    plain(rig, "alpha", "1.0.0")
    during_additive_reboot_on_cutover(rig.launcher, rig.clock, HookKind.macos())
    var order = maintain(kinds_of(_MACOS, MaintenanceKind.MAINTENANCE_KIND_XCODE))

    assert_equal(rig.daemon().order(order), Reply.running())
    var waiting = record(rig).value().copy()
    assert_true(waiting.step == RunStep.apply())
    assert_false(waiting.running)
    assert_false(waiting.kinds[0].applied)
    assert_equal(waiting.kinds[0].reboot_under_way, Optional(boot("boot-1")))
    assert_false(waiting.kinds[1].applied)
    assert_false(Bool(waiting.kinds[1].reboot_under_way))
    assert_equal(run_state(waiting).step.value, MaintenanceStep.MAINTENANCE_STEP_REBOOTING)
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare", "hostkeeper cutover"))

    # The same boot: the reboot has not happened; the macOS cutover is asked again, and waits.
    assert_driven(rig.daemon().resume_maintenance(), Driven.waiting(RecordKind.macos()))
    assert_equal(
        launched(rig.launcher), strings("hostkeeper prepare", "hostkeeper cutover", "hostkeeper cutover")
    )
    assert_true(_names(params_of(rig.launcher, 2), "MAINTENANCE_KIND_MACOS"))
    assert_false(_names(params_of(rig.launcher, 2), "MAINTENANCE_KIND_XCODE"))
    assert_record(rig, waiting)

    rig.clock.set_boot_id("boot-2")
    assert_driven(rig.daemon().resume_maintenance(), Driven.ended(Ending.done()))
    assert_equal(
        launched(rig.launcher),
        strings(
            "hostkeeper prepare",
            "hostkeeper cutover",
            "hostkeeper cutover",
            "hostkeeper cutover",
            "hostkeeper verify",
        ),
    )
    assert_true(_names(params_of(rig.launcher, 1), "MAINTENANCE_KIND_MACOS"))
    assert_false(_names(params_of(rig.launcher, 1), "MAINTENANCE_KIND_XCODE"))
    assert_true(_names(params_of(rig.launcher, 3), "MAINTENANCE_KIND_XCODE"))
    assert_false(_names(params_of(rig.launcher, 3), "MAINTENANCE_KIND_MACOS"))
    assert_record(rig, done_record([RecordKind.macos(), RecordKind.xcode()], List[String]()))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that when the Linux cutover reboots, on the new boot the `reboot` kind that follows it is applied with no cutover of its
# own: only the Linux cutover is ever launched, and no params file names the `reboot` kind. Catches a `reboot` kind that reboots
# the host a second time.
def test_a_reboot_kind_after_a_kind_that_rebooted_is_applied_without_a_second_reboot() raises:
    var rig = PlainRig.new("resume_reboot_kind_after", NoHook())
    plain(rig, "alpha", "1.0.0")
    during_additive_reboot_on_cutover(rig.launcher, rig.clock, HookKind.linux())
    var order = maintain(kinds_of(_LINUX, _REBOOT))

    assert_equal(rig.daemon().order(order), Reply.running())
    var waiting = record(rig).value().copy()
    assert_true(waiting.kinds[0].kind == RecordKind.linux())
    assert_equal(waiting.kinds[0].reboot_under_way, Optional(boot("boot-1")))
    assert_false(waiting.kinds[1].applied)

    reboot(rig)
    assert_driven(rig.daemon().resume_maintenance(), Driven.ended(Ending.done()))
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare", "hostkeeper cutover", "hostkeeper verify"))
    assert_false(_names(params_of(rig.launcher, 1), "MAINTENANCE_KIND_REBOOT"))
    assert_true(_names(params_of(rig.launcher, 1), "MAINTENANCE_KIND_LINUX"))
    assert_record(rig, done_record([RecordKind.linux(), RecordKind.reboot()], List[String]()))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that on the new boot the first write of the record (the one stopped right after it) already holds both the Linux kind and
# the `reboot` kind that follows it applied, so a daemon that restarts there resumes at the check and never launches a cutover of
# the `reboot` kind. Catches a second reboot asked for after a restart.
def test_the_reboot_kind_is_applied_in_the_same_write_as_the_reboot_it_rode_on() raises:
    var rig = PlainRig.new("resume_reboot_kind_one_write", NoHook())
    plain(rig, "alpha", "1.0.0")
    during_additive_reboot_on_cutover(rig.launcher, rig.clock, HookKind.linux())
    assert_equal(rig.daemon().order(maintain(kinds_of(_LINUX, _REBOOT))), Reply.running())

    reboot(rig)
    var stopped = rig.daemon().with_maintenance_crash_gate(stop_at(CrashPoint.after_write(1))).resume_maintenance()
    assert_true(Bool(stopped), "a stopped turn")
    assert_true(stopped.value().kind == Driven.STOPPED, String(stopped.value()))
    var written = record(rig).value().copy()
    assert_equal(len(written.kinds), 2)
    assert_true(written.kinds[0].kind == RecordKind.linux())
    assert_true(written.kinds[0].applied)
    assert_false(Bool(written.kinds[0].reboot_under_way))
    assert_true(written.kinds[1].kind == RecordKind.reboot())
    assert_true(written.kinds[1].applied)
    assert_false(Bool(written.kinds[1].reboot_under_way))
    assert_driven(rig.daemon().resume_maintenance(), Driven.ended(Ending.done()))
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare", "hostkeeper cutover", "hostkeeper verify"))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a run of the `reboot` kind alone, with no earlier kind that rebooted, launches the hook's cutover for it (its params name
# the kind), between the stage and the check. Catches a `reboot` kind applied without anything asking for the reboot.
def test_a_reboot_kind_with_no_earlier_reboot_launches_its_cutover() raises:
    var rig = PlainRig.new("resume_reboot_kind_alone", NoHook())
    plain(rig, "alpha", "1.0.0")
    assert_equal(rig.daemon().order(maintain(kinds_of(_REBOOT))), succeeded())
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare", "hostkeeper cutover", "hostkeeper verify"))
    assert_true(_names(params_of(rig.launcher, 1), "MAINTENANCE_KIND_REBOOT"))
    assert_record(rig, done_record([RecordKind.reboot()], List[String]()))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that when the boot id cannot be read the resumed turn keeps waiting, launches nothing, leaves the record as it is and logs
# two lines (the resume, and why it waits); once the boot id reads again and is a new one, the turn finishes. Catches a turn that
# goes on when the boot id cannot be read.
def test_a_boot_id_that_cannot_be_read_keeps_the_turn_waiting_and_is_logged() raises:
    var rig = PlainRig.new("resume_boot_id_lost", NoHook())
    plain(rig, "alpha", "1.0.0")
    during_additive_reboot_on_cutover(rig.launcher, rig.clock, HookKind.macos())
    assert_equal(rig.daemon().order(maintain(kinds_of(_MACOS))), Reply.running())
    var waiting = record(rig).value().copy()
    var before = launched(rig.launcher)

    rig.clock.lose_boot_id()
    var made = alerting(rig.daemon())
    var daemon = made[0].copy()
    var log = made[1].copy()
    assert_driven(daemon.resume_maintenance(), Driven.waiting(RecordKind.macos()))
    var said = lines(log)
    assert_equal(len(said), 2)
    assert_equal(said[0], "hostkeeper daemon: maintenance run run-1: resumed at wait for the reboot of macos")
    assert_true(
        said[1].startswith("hostkeeper daemon: maintenance run run-1: waits for the reboot of macos: "), said[1]
    )
    assert_equal(launched(rig.launcher), before)
    assert_record(rig, waiting)

    reboot(rig)
    assert_driven(rig.daemon().resume_maintenance(), Driven.ended(Ending.done()))
    assert_record(rig, done_record([RecordKind.macos()], List[String]()))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that with no run record `resume_maintenance` answers none, launches nothing and says nothing. Catches a start that makes
# up a turn.
def test_nothing_is_resumed_when_there_is_no_record() raises:
    var rig = PlainRig.new("resume_no_record", NoHook())
    plain(rig, "alpha", "1.0.0")
    var made = alerting(rig.daemon())
    var daemon = made[0].copy()
    var log = made[1].copy()
    assert_nothing_driven(daemon.resume_maintenance())
    assert_equal(len(launched(rig.launcher)), 0)
    assert_equal(len(lines(log)), 0)
    assert_no_record(rig)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
