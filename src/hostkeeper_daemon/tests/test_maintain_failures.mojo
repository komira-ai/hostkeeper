# =============================================================================
# test_maintain_failures.mojo -- the ways a `maintain` turn ends short of done: a stage that fails or defers leaves every service
# serving, a drain deadline puts the drained services back, and any other failure from drain on halts the turn with the host as the
# hooks left it (no `resume`, no `rollback`), and a halted host refuses another turn while a deferred one does not.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/maintain_failures.rs, all 13 of its tests (each on a host whose `alpha` and `beta`
# both drain):
#   * test_a_stage_that_fails_defers_with_nothing_drained: `prepare` exits 1 with its report, so the turn defers with the hook's
#     reason and detail, nothing drained, the record done with the deferral set. Catches a stage that fails taking a service out of
#     service.
#   * test_a_stage_that_defers_defers_the_turn_with_nothing_drained: exit 75 is a deferral with the exit in the reason. Catches a
#     stage that defers read as a failure.
#   * test_a_drain_that_defers_puts_every_drained_service_back_and_defers: `beta`'s drain exits 75, so no cutover runs, both
#     services are resumed in reverse and the turn defers. Catches a drain whose deadline passes leaving a service drained.
#   * test_a_drain_the_launcher_ended_at_its_deadline_defers: `beta`'s drain is killed after the clock passed the deadline, so the
#     turn defers with the deadline in the reason. Catches a drain the launcher ended at its bound read as a failure.
#   * test_a_drain_that_fails_halts_with_the_drained_services_left_drained: `beta`'s drain exits 1, so the turn halts with both
#     services still drained in the record. Catches a drain that fails being put back or carried on past.
#   * test_an_apply_that_fails_halts_without_resume_or_rollback: the `cutover` exits 1, the launches end there. Catches a failed
#     apply rolled back or the services put back.
#   * test_a_check_that_fails_halts_without_resume: `verify` exits 1 after the kind applied; no `resume`, the kind recorded applied.
#     Catches a failed check answered by putting the services back.
#   * test_a_resume_that_fails_halts_before_the_next_resume: `beta`'s resume exits 1, `alpha`'s is not launched, both stay drained.
#     Catches a failed `resume` carried past.
#   * test_a_launcher_that_cannot_start_the_stage_defers_the_turn: a `prepare` that does not start defers the turn with the
#     launcher's words, its unit stopped once before and once after. Catches a hook that does not start read as anything but a
#     failed stage.
#   * test_a_launcher_that_loses_the_cutover_halts_and_stops_its_unit: a lost `cutover` halts with the launcher's words and its unit
#     is stopped twice. Catches a unit the launcher lost left running.
#   * test_a_halted_host_refuses_another_order: after a halt another order id is `busy` naming the halted turn. Catches a halted
#     host taking another turn.
#   * test_a_deferred_host_takes_a_new_turn: after a deferral another order id runs every step to done. Catches a deferred turn
#     holding the host.
#   * test_a_failed_macos_install_halts_the_record_with_the_reports_words_alone: the macOS `cutover` exits 1 with the report line of
#     an install that echoed a password; the halted reason is exactly the words of the report and the record's bytes hold no
#     password. Catches the hook's report reaching the run record other than as the step, the exit, the reason and the detail.
#
# Deviations from the Rust, none of them a weaker assertion:
#   * the rig's `additive_replies(service, [(code, line)])` is `additive_replies(service, codes, lines)`; `additive_exits(service,
#     [codes])` is `additive_codes`; a fault is `additive_fault_of(service, AdditiveFault.X)`.
#   * the closures `during_additive` takes are the effects of `testing_launcher_maintain` (the clock moved at the drain of `beta`,
#     the `cutover` lost): data, one at a time.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName
from hostkeeper_proto.agent_maintenance import MaintenanceKind
from hostkeeper_steps._sys import join, read_text
from hostkeeper_steps.maintenance_record import MAINTENANCE_RECORD_FILE, Kind as RecordKind, MaintenanceRecord, RunStep

from hostkeeper_daemon_maintenance.run_state import run_state
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import deferred, halted, succeeded
from hostkeeper_daemon.testing_launcher import AdditiveFault
from hostkeeper_daemon.testing_launcher_maintain import during_additive_advance_by, during_additive_fault_on_step, launched
from hostkeeper_daemon.testing_maintain import (
    HOOK,
    ORDER,
    RUN,
    assert_record,
    count_of,
    fresh,
    host,
    kinds_of,
    linux_kinds,
    maintain,
    order_of,
    record,
    services_of,
    strings,
    terms,
)

comptime _PASSWORD = "Up date=pa\"ss$HOME\\1"
"""The password of the update account in the macOS hook's own tests: the install program there echoes it to both of its
streams."""
comptime _MACOS_INSTALL_REPORT = '{"class":"release","detail":"softwareupdate --install: the program exited with code 1","promotion_pending":false,"reason":"macos_install_failed"}'
"""The report line the macOS hook writes for a failed `softwareupdate --install` that echoed the password: the step and the exit
code alone."""


def _alpha_beta() raises -> List[ServiceName]:
    return services_of(strings("alpha", "beta"))


# Proves `prepare` ending with exit 1 and its report defers the turn with the hook's reason and detail, drains and resumes nothing,
# and leaves the record done with the deferral set. Catches a stage that fails taking a service out of service.
def test_a_stage_that_fails_defers_with_nothing_drained() raises:
    var rig = host("maintain-failures-stage")
    rig.launcher.additive_replies(
        String(HOOK), [1], ['{"class":"release","reason":"disk_full","detail":"no space left"}']
    )
    var daemon = rig.daemon()
    var reply = daemon.order(maintain(linux_kinds()))
    var why = "stage: exit 1, disk_full: no space left"
    assert_equal(reply, deferred(why))
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare"))
    var expected = fresh()
    expected.step = RunStep.done()
    expected.deferred = Optional[String](why)
    assert_record(rig, expected)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a stage that defers (exit 75) ends the turn deferred the same way, with the exit in the reason, and no service is touched.
# Catches a stage that defers read as a failure.
def test_a_stage_that_defers_defers_the_turn_with_nothing_drained() raises:
    var rig = host("maintain-failures-stage-75")
    rig.launcher.additive_codes(String(HOOK), [75])
    var daemon = rig.daemon()
    assert_equal(daemon.order(maintain(linux_kinds())), deferred("stage: exit 75"))
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare"))
    var expected = fresh()
    expected.step = RunStep.done()
    expected.deferred = Optional[String]("stage: exit 75")
    assert_record(rig, expected)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that when `beta`'s drain defers (exit 75) no cutover runs, both drained services are resumed in reverse (the one whose
# drain deferred included), and the turn ends deferred with every service put back. Catches a drain whose deadline passes leaving
# a service drained.
def test_a_drain_that_defers_puts_every_drained_service_back_and_defers() raises:
    var rig = host("maintain-failures-drain-75")
    rig.launcher.additive_codes("beta", [75])
    var daemon = rig.daemon()
    var order = order_of(String(ORDER), 1, terms(linux_kinds(), Optional[UInt64](60)))
    var why = "drain beta: exit 75"
    assert_equal(daemon.order(order), deferred(why))
    assert_equal(
        launched(rig.launcher),
        strings("hostkeeper prepare", "alpha drain", "beta drain", "beta resume", "alpha resume"),
    )
    var expected = fresh()
    expected.step = RunStep.done()
    expected.deferred = Optional[String](why)
    assert_record(rig, expected)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a drain the launcher killed with no exit code after the clock passed the deadline defers the turn with the deadline in its
# reason, and both services are put back. Catches a drain the launcher ended at its bound being read as a failure.
def test_a_drain_the_launcher_ended_at_its_deadline_defers() raises:
    var rig = host("maintain-failures-drain-deadline")
    rig.launcher.additive_fault_of("beta", AdditiveFault.KILLED)
    during_additive_advance_by(rig.launcher, rig.clock, "beta", "drain", 60)
    var daemon = rig.daemon()
    var order = order_of(String(ORDER), 1, terms(linux_kinds(), Optional[UInt64](60)))
    var why = "drain beta: the drain deadline passed: ended with no exit code"
    assert_equal(daemon.order(order), deferred(why))
    assert_equal(
        launched(rig.launcher),
        strings("hostkeeper prepare", "alpha drain", "beta drain", "beta resume", "alpha resume"),
    )
    var expected = fresh()
    expected.step = RunStep.done()
    expected.deferred = Optional[String](why)
    assert_record(rig, expected)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves `beta`'s drain exiting 1 with no deadline halts the turn, runs no cutover and no `resume`, and the record still holds both
# drained services. Catches a drain that fails being put back or carried on past.
def test_a_drain_that_fails_halts_with_the_drained_services_left_drained() raises:
    var rig = host("maintain-failures-drain-1")
    rig.launcher.additive_codes("beta", [1])
    var daemon = rig.daemon()
    var why = "drain beta: exit 1"
    assert_equal(daemon.order(maintain(linux_kinds())), halted(why))
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare", "alpha drain", "beta drain"))
    var expected = fresh()
    expected.step = RunStep.drain()
    expected.drained = _alpha_beta()
    expected.halted = Optional[String](why)
    assert_record(rig, expected)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the `cutover` of `linux` exiting 1 halts the turn, the launches end at the cutover (no `resume`, no `rollback`), and the
# reason names the kind and the exit. Catches a failed apply being rolled back or the services being put back.
def test_an_apply_that_fails_halts_without_resume_or_rollback() raises:
    var rig = host("maintain-failures-apply")
    rig.launcher.additive_codes(String(HOOK), [0, 1])
    var daemon = rig.daemon()
    var why = "apply linux: exit 1"
    assert_equal(daemon.order(maintain(linux_kinds())), halted(why))
    var ran = launched(rig.launcher)
    assert_equal(ran, strings("hostkeeper prepare", "alpha drain", "beta drain", "hostkeeper cutover"))
    for i in range(len(ran)):
        assert_false("resume" in ran[i])
        assert_false("rollback" in ran[i])
    var expected = fresh()
    expected.step = RunStep.apply()
    expected.drained = _alpha_beta()
    expected.halted = Optional[String](why)
    assert_record(rig, expected)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the hook's `verify` exiting 1 after the kind applied halts the turn with no `resume` launched and the kind recorded
# applied. Catches a failed check being answered by putting the services back.
def test_a_check_that_fails_halts_without_resume() raises:
    var rig = host("maintain-failures-check")
    rig.launcher.additive_codes(String(HOOK), [0, 0, 1])
    var daemon = rig.daemon()
    var why = "check: exit 1"
    assert_equal(daemon.order(maintain(linux_kinds())), halted(why))
    assert_equal(
        launched(rig.launcher),
        strings(
            "hostkeeper prepare",
            "alpha drain",
            "beta drain",
            "hostkeeper cutover",
            "hostkeeper verify",
        ),
    )
    var expected = fresh()
    expected.step = RunStep.check()
    expected.drained = _alpha_beta()
    expected.kinds[0].applied = True
    expected.halted = Optional[String](why)
    assert_record(rig, expected)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves `beta`'s `resume` (the first of the reverse order) exiting 1 halts the turn, `alpha`'s `resume` is not launched, and the
# record still holds both services as drained. Catches a failed `resume` being carried past.
def test_a_resume_that_fails_halts_before_the_next_resume() raises:
    var rig = host("maintain-failures-resume")
    rig.launcher.additive_codes("beta", [0, 1])
    var daemon = rig.daemon()
    var why = "resume beta: exit 1"
    assert_equal(daemon.order(maintain(linux_kinds())), halted(why))
    assert_equal(
        launched(rig.launcher),
        strings(
            "hostkeeper prepare",
            "alpha drain",
            "beta drain",
            "hostkeeper cutover",
            "hostkeeper verify",
            "beta resume",
        ),
    )
    var expected = fresh()
    expected.step = RunStep.put_back()
    expected.drained = _alpha_beta()
    expected.kinds[0].applied = True
    expected.halted = Optional[String](why)
    assert_record(rig, expected)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a launcher that cannot start `prepare` defers the turn with the launcher's words, its unit stopped once before the launch
# and once after, and nothing drained. Catches a hook that does not start being read as anything but a failed stage.
def test_a_launcher_that_cannot_start_the_stage_defers_the_turn() raises:
    var rig = host("maintain-failures-nostart")
    rig.launcher.additive_fault_of(String(HOOK), AdditiveFault.NO_START)
    var daemon = rig.daemon()
    var why = "stage: the launcher failed: the hook did not start: no such file"
    assert_equal(daemon.order(maintain(linux_kinds())), deferred(why))
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare"))
    assert_equal(count_of(rig.launcher.stops(), "updater-hostkeeper-prepare-1"), 2)
    var expected = fresh()
    expected.step = RunStep.done()
    expected.deferred = Optional[String](why)
    assert_record(rig, expected)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a lost `cutover` halts the turn with the launcher's words and its unit is stopped (once before the launch, once after the
# loss). Catches a unit the launcher lost being left running.
def test_a_launcher_that_loses_the_cutover_halts_and_stops_its_unit() raises:
    var rig = host("maintain-failures-lost")
    during_additive_fault_on_step(rig.launcher, String(HOOK), "cutover", AdditiveFault.LOST)
    var daemon = rig.daemon()
    var why = "apply linux: the launcher failed: the launcher failed: updater-hostkeeper-cutover-1 was lost"
    assert_equal(daemon.order(maintain(linux_kinds())), halted(why))
    assert_equal(
        launched(rig.launcher),
        strings("hostkeeper prepare", "alpha drain", "beta drain", "hostkeeper cutover"),
    )
    assert_equal(count_of(rig.launcher.stops(), "updater-hostkeeper-cutover-1"), 2)
    var expected = fresh()
    expected.step = RunStep.apply()
    expected.drained = _alpha_beta()
    expected.halted = Optional[String](why)
    assert_record(rig, expected)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that after a halt an order with another id is refused `busy` with the halted turn named, and nothing more is launched.
# Catches a halted host taking another turn.
def test_a_halted_host_refuses_another_order() raises:
    var rig = host("maintain-failures-halted-busy")
    rig.launcher.additive_codes(String(HOOK), [0, 1])
    var daemon = rig.daemon()
    assert_equal(daemon.order(maintain(linux_kinds())), halted("apply linux: exit 1"))
    var ran = launched(rig.launcher)
    var held = record(rig).value().copy()
    var reply = daemon.order(order_of("order-2", 1, terms(linux_kinds(), Optional[UInt64]())))
    assert_equal(
        reply,
        Reply.refused(Refusal.BUSY, "the maintenance turn of order order-1 (run run-1) stands at halted"),
    )
    assert_equal(launched(rig.launcher), ran)
    assert_record(rig, held)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that after a deferral an order with another id starts a new turn that runs every step to done, and the record is that
# turn's. Catches a deferred turn holding the host.
def test_a_deferred_host_takes_a_new_turn() raises:
    var rig = host("maintain-failures-deferred-new")
    rig.launcher.additive_codes(String(HOOK), [75])
    var daemon = rig.daemon()
    assert_equal(daemon.order(maintain(linux_kinds())), deferred("stage: exit 75"))
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare"))
    var reply = daemon.order(order_of("order-2", 1, terms(linux_kinds(), Optional[UInt64]())))
    assert_equal(reply, succeeded())
    var ran = launched(rig.launcher)
    var after = List[String]()
    for i in range(1, len(ran)):
        after.append(ran[i])
    assert_equal(
        after,
        strings(
            "hostkeeper prepare",
            "alpha drain",
            "beta drain",
            "hostkeeper cutover",
            "hostkeeper verify",
            "beta resume",
            "alpha resume",
        ),
    )
    var expected = MaintenanceRecord.new(String(RUN), "order-2", 1, [RecordKind.linux()], _alpha_beta())
    expected.step = RunStep.done()
    expected.kinds[0].applied = True
    assert_record(rig, expected)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the report of a failed install (its reason and detail, from a program that echoed the update account's password) reaches
# the run record as the step, the exit and that reason and detail alone: the `macos` cutover exits 1 with the report line, the turn
# halts, the record's halted reason is exactly the words of the report, the run state says the same words, and the record's bytes
# on disk hold no password. Catches a password reaching the run record.
def test_a_failed_macos_install_halts_the_record_with_the_reports_words_alone() raises:
    var rig = host("maintain-failures-macos-install")
    rig.launcher.additive_replies(String(HOOK), [0, 1], [String(), String(_MACOS_INSTALL_REPORT)])
    var daemon = rig.daemon()
    var reply = daemon.order(maintain(kinds_of(MaintenanceKind.MAINTENANCE_KIND_MACOS)))
    var why = "apply macos: exit 1, macos_install_failed: softwareupdate --install: the program exited with code 1"
    assert_equal(reply, halted(why))
    var expected = MaintenanceRecord.new(String(RUN), String(ORDER), 1, [RecordKind.macos()], _alpha_beta())
    expected.step = RunStep.apply()
    expected.drained = _alpha_beta()
    expected.halted = Optional[String](why)
    var stored = record(rig).value().copy()
    assert_equal(stored, expected)
    assert_equal(run_state(stored).halted_reason, why)
    var bytes = read_text(join(rig.maintenance_dir(), String(MAINTENANCE_RECORD_FILE)))
    assert_false(String(_PASSWORD) in bytes, "the password is in the record")
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
