# =============================================================================
# test_boot_a.mojo -- the start pass (design section 6.5), first half: each cell of the resume table end to end through the daemon, a
# resend after a death in the start pass, the boot id written only after every record was read, a daemon killed while it writes the
# boot id, a corrupt record, a record that cannot be written, and the boot id file.
# =============================================================================
#
# The port of the first fourteen tests of crates/hostkeeper-daemon/tests/boot.rs (the second half is test_boot_b.mojo):
# a_daemon_restart_in_the_same_boot_stops_the_unit_and_reruns_the_step, a_reboot_during_prepare_rolls_back_and_reports_deferred_rebooted,
# a_reboot_before_commit_during_cutover_rolls_back_before_any_unit_starts, a_reboot_after_commit_continues_with_the_next_step,
# a_reboot_during_rollback_or_cleanup_runs_it_again, the_verify_window_restarts_after_a_reboot,
# resend_after_a_death_during_the_boot_pass_returns_the_recorded_verdict, the_new_boot_id_is_written_only_after_every_record_was_read,
# a_daemon_killed_between_reading_records_and_writing_the_boot_id_reads_them_as_after_a_boot, a_corrupt_record_holds_only_its_service,
# a_record_that_cannot_be_written_runs_no_hook, the_boot_id_file_is_a_bare_id_and_an_unknown_future_record_schema_is_held,
# an_unreadable_boot_id_is_a_boot_and_is_never_written and a_start_whose_boot_id_cannot_be_read_reports_a_reboot_and_runs_no_hook.
# Nothing is left out.
#
# How the Rust seams read here (the helpers they share with the second half are testing_boot):
#   * `Log` is `Notes`; `rig.launcher.log_to(log)` writes `run <unit>` and `stop <unit>` to it, `FakeNotifier.new(log)` writes `ready`.
#   * `launcher.replies("web", Step, &[(0, IRREVERSIBLE)])` is `replies("web", step, StepReply(0, IRREVERSIBLE))`, and
#     `exits("web", step, &[1])` is `exits("web", step, 1)`.
#   * `rig.verdict(service)` of the Rust (none while unfinished) is `verdict_of`; the `Option<Finished>` equalities are `check_verdict`.
#   * `crash_after_writing(record, text)` is the harness's, `with_stores(|_, store| store.with_write_fault(full))` is
#     `StoreSeam.faulting(WriteFault.every_write(28))`, and `drop(daemon)` is `_ = daemon^`.
#   * `boot_pass_into(&mut report, &|step| step == WriteStep::BeforeRename)` is `boot_pass_into(daemon, report, WriteGate.at(...))`.
#   * `rig.scratch.path()` is `rig.rig.dir`; `fs::remove_dir` and `fs::remove_dir_all` are `remove_tree`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Phase, Step, Verdict
from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_steps._sys import lstat, mkdir, mkdir_p, read_text, remove_tree, rename
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.record import RECORD_FILE, Finished
from hostkeeper_steps.record_store import WriteFault
from hostkeeper_steps.resume import ResumeAction

from hostkeeper_daemon.boot import after_boot, boot_pass, boot_pass_into
from hostkeeper_daemon.boot_id import boot_changed, commit_boot
from hostkeeper_daemon.boot_types import BOOT_ID_FILE, BootReport, BootStep, Outcome, journal_unavailable
from hostkeeper_daemon.files import WriteGate, WriteStep
from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.start import startup_notifying
from hostkeeper_daemon.testing_assert import alerting, lines
from hostkeeper_daemon.testing_boot import (
    IRREVERSIBLE,
    boot_id,
    calls,
    check_action,
    check_verdict,
    failed,
    lost_in,
    ok,
    put,
    rebooted_deferred,
    restart,
    same,
    two_unfinished,
    verdict_of,
    want,
    web,
)
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_launcher import StepReply
from hostkeeper_daemon.testing_manifest import manifest_with
from hostkeeper_daemon.testing_orders import OWN
from hostkeeper_daemon.testing_packages import FakeNotifier
from hostkeeper_daemon.testing_seams import crash_after_writing


def _kind(report: BootReport, service: String) raises -> Int:
    """The kind of the outcome the start reached for `service`."""
    return report.services.of(service).outcome.kind


# Proves a restart in the same boot does not leave a step's live unit: the unit of the cut-off `prepare` is stopped by name, then the
# step runs again, and the update ends as it would have. Catches a restart in the same boot that runs a step again over its live
# unit, or skips it.
def test_a_daemon_restart_in_the_same_boot_stops_the_unit_and_reruns_the_step() raises:
    var rig = StdHost.new("boot-same-boot")
    lost_in(rig, Step.PREPARE)
    var again = restart(rig)
    assert_false(again.report.rebooted)
    check_action(web(again.report), ResumeAction(ResumeAction.STOP_UNIT_AND_RERUN))
    check_verdict(web(again.report).verdict(), ok())
    same(
        calls(again.log),
        want(
            "stop updater-web-prepare-1",
            "run updater-web-prepare-1",
            "run updater-web-cutover-1",
            "run updater-web-verify-1",
            "run updater-web-cleanup-1",
        ),
    )


# Proves a `prepare` cut off by a reboot is rolled back and the update is `Deferred` with the reason `rebooted`. Catches a `prepare`
# cut off by a reboot that is run again or reported as a failure.
def test_a_reboot_during_prepare_rolls_back_and_reports_deferred_rebooted() raises:
    var rig = StdHost.new("boot-prepare-reboot")
    lost_in(rig, Step.PREPARE)
    rig.reboot()
    var again = restart(rig)
    assert_true(again.report.rebooted)
    check_action(web(again.report), ResumeAction.rollback_then_deferred("rebooted"))
    check_verdict(web(again.report).verdict(), rebooted_deferred())
    check_verdict(verdict_of(rig, "web"), rebooted_deferred())
    same(calls(again.log), want("run updater-web-rollback-1"))


# Proves a `cutover` cut off by a reboot before the commit is rolled back before anything starts: `rollback` is the one call to the
# launcher, and the update is `Failed(before_commit)`. Catches a `cutover` cut off before the commit that is run again, or anything
# started before its rollback.
def test_a_reboot_before_commit_during_cutover_rolls_back_before_any_unit_starts() raises:
    var rig = StdHost.new("boot-cutover-reboot")
    lost_in(rig, Step.CUTOVER)
    rig.reboot()
    var again = restart(rig)
    check_action(web(again.report), ResumeAction.rollback_then_failed(Phase.BEFORE_COMMIT))
    check_verdict(web(again.report).verdict(), failed(Phase.BEFORE_COMMIT))
    same(calls(again.log), want("run updater-web-rollback-1"))


# Proves a committed update is not undone by a reboot: after `prepare` said `reversible: false`, a `cutover` cut off by the reboot is
# over (the reboot restarted the new release) and the update goes on with `verify`; nothing is rolled back. Catches a committed
# update undone by a reboot, or its cut-off step run again.
def test_a_reboot_after_commit_continues_with_the_next_step() raises:
    var rig = StdHost.new("boot-commit-reboot")
    rig.launcher.replies("web", Step.PREPARE, StepReply(0, IRREVERSIBLE))
    lost_in(rig, Step.CUTOVER)
    assert_true(rig.record("web").progress.committed)
    rig.reboot()
    var again = restart(rig)
    check_action(web(again.report), ResumeAction(ResumeAction.RESTART_NEW_RELEASE_CONTINUE_NEXT))
    check_verdict(web(again.report).verdict(), ok())
    same(calls(again.log), want("run updater-web-verify-1", "run updater-web-cleanup-1"))


# Proves a `rollback` or a `cleanup` cut off by a reboot runs again: each ends the update as it would have. Catches a `rollback` or
# `cleanup` cut off by a reboot that is skipped, or read as a failure.
def test_a_reboot_during_rollback_or_cleanup_runs_it_again() raises:
    var rig = StdHost.new("boot-rollback-reboot")
    rig.launcher.exits("web", Step.VERIFY, 1)
    lost_in(rig, Step.ROLLBACK)
    rig.reboot()
    var again = restart(rig)
    check_action(web(again.report), ResumeAction(ResumeAction.RERUN_STEP))
    check_verdict(web(again.report).verdict(), failed(Phase.GATE_RELEASE))
    same(calls(again.log), want("run updater-web-rollback-1"))

    var other = StdHost.new("boot-cleanup-reboot")
    lost_in(other, Step.CLEANUP)
    other.reboot()
    var second = restart(other)
    check_action(web(second.report), ResumeAction(ResumeAction.RERUN_STEP))
    check_verdict(web(second.report).verdict(), ok())
    same(calls(second.log), want("run updater-web-cleanup-1"))


# Proves the time of another boot is not counted against a committed update's verify window: the clock is far past the old deadline,
# and `verify` still runs again with a whole window and the update succeeds, its window begun on the new boot. Catches the time of
# another boot counted against a committed update's verify window.
def test_the_verify_window_restarts_after_a_reboot() raises:
    var rig = StdHost.new("boot-verify-window")
    rig.launcher.replies("web", Step.CUTOVER, StepReply(0, IRREVERSIBLE))
    lost_in(rig, Step.VERIFY)
    rig.clock.advance(10_000)
    rig.reboot()
    var again = restart(rig)
    check_action(web(again.report), ResumeAction(ResumeAction.CONTINUE_VERIFY_FRESH_WINDOW))
    check_verdict(web(again.report).verdict(), ok())
    same(calls(again.log), want("run updater-web-verify-1", "run updater-web-cleanup-1"))
    var began = rig.record("web").progress.verify_started.copy()
    assert_true(Bool(began), "verify has a start")
    assert_true(Bool(began.value().boot_id), "the start names its boot")
    assert_equal(began.value().boot_id.value().as_str(), "boot-2")


# Proves a resend after the daemon died between its verdict and the reply is answered with the recorded verdict: the start pass ends
# the update and dies after writing `Finished`; the next daemon runs nothing at its start, and the same order, same try, is answered
# with the recorded verdict. Catches a resend answered by running the update again.
def test_resend_after_a_death_during_the_boot_pass_returns_the_recorded_verdict() raises:
    var rig = StdHost.new("boot-resend")
    lost_in(rig, Step.PREPARE)
    var record = rig.state + "/web/" + String(RECORD_FILE)
    var dying = rig.daemon().with_stores(crash_after_writing(record, '"state": "finished"'))
    var report = boot_pass(dying)
    assert_equal(web(report).outcome.kind, Outcome.JOURNAL_UNAVAILABLE)
    check_verdict(verdict_of(rig, "web"), ok())
    _ = dying^
    var again = restart(rig)
    assert_equal(web(again.report).outcome, Outcome.idle())
    var reply = again.daemon.order(rig.update("web", "2.0.0", 1))
    assert_equal(reply, Reply.finished(Verdict.succeeded(False), Optional[String](), True))
    same(calls(again.log), List[String]())
    _ = rig.state  # the host's directory goes with its last use: keep it until here


# Proves the new boot id is written only after every record was read: after a boot, `beta`'s record cannot be read; the boot id keeps
# the old boot, no hook runs for any service, and the next start still reads both records as after a boot. Catches the boot id
# written before every record was read.
def test_the_new_boot_id_is_written_only_after_every_record_was_read() raises:
    var rig = StdHost.new("boot-unread")
    two_unfinished(rig)
    var record = rig.state + "/beta/" + String(RECORD_FILE)
    var aside = rig.state + "/beta/aside.json"
    rename(record, aside)
    mkdir(record)
    rig.reboot()
    var first = restart(rig)
    assert_equal(_kind(first.report, "beta"), Outcome.UNREADABLE)
    assert_equal(_kind(first.report, "alpha"), Outcome.JOURNAL_UNAVAILABLE)
    check_verdict(first.report.services.of("alpha").verdict(), journal_unavailable())
    assert_false(first.report.boot_id_written)
    assert_equal(boot_id(rig), "boot-1")
    same(calls(first.log), List[String]())

    remove_tree(record)
    rename(aside, record)
    var second = restart(rig)
    assert_true(second.report.rebooted)
    assert_true(second.report.boot_id_written)
    assert_equal(boot_id(rig), "boot-2")
    check_verdict(second.report.services.of("alpha").verdict(), rebooted_deferred())
    check_verdict(second.report.services.of("beta").verdict(), failed(Phase.BEFORE_COMMIT))
    same(calls(second.log), want("run updater-alpha-rollback-1", "run updater-beta-rollback-1"))


# Proves a boot id is not taken as written when the daemon died writing it: stopped before the rename, the old id stays, no hook runs,
# and the next start reads the records as after a boot; stopped after the rename, the new id is durable and the next start reads
# them as after a death of the daemon. Catches a boot id taken as written when the daemon died writing it.
def test_a_daemon_killed_between_reading_records_and_writing_the_boot_id_reads_them_as_after_a_boot() raises:
    var rig = StdHost.new("boot-killed-before-id")
    lost_in(rig, Step.PREPARE)
    rig.reboot()
    var log = Notes()
    rig.launcher.log_to(log)
    var report = BootReport()
    boot_pass_into(rig.daemon(), report, WriteGate.at(WriteStep.BEFORE_RENAME))
    assert_false(report.boot_id_written)
    assert_equal(web(report).outcome.kind, Outcome.JOURNAL_UNAVAILABLE)
    assert_equal(boot_id(rig), "boot-1")
    same(calls(log), List[String]())
    var again = restart(rig)
    assert_true(again.report.rebooted)
    check_verdict(web(again.report).verdict(), rebooted_deferred())
    same(calls(again.log), want("run updater-web-rollback-1"))

    var other = StdHost.new("boot-killed-after-id")
    lost_in(other, Step.CUTOVER)
    other.reboot()
    var killed = BootReport()
    boot_pass_into(other.daemon(), killed, WriteGate.at(WriteStep.AFTER_RENAME))
    assert_false(killed.boot_id_written)
    assert_equal(boot_id(other), "boot-2")
    var second = restart(other)
    assert_false(second.report.rebooted)
    # The cut-off cutover was read as killed before the death.
    check_action(web(second.report), ResumeAction(ResumeAction.RECOMPUTE_NEXT))
    check_verdict(web(second.report).verdict(), failed(Phase.BEFORE_COMMIT))


# Proves a corrupt record holds only its service: `alpha` is held as corrupt, `beta` runs to its verdict, and the readiness notice
# goes out. Catches a corrupt record that stops the daemon or the other services.
def test_a_corrupt_record_holds_only_its_service() raises:
    var rig = StdHost.new("boot-corrupt")
    two_unfinished(rig)
    put(rig.state + "/alpha/" + String(RECORD_FILE), "{")
    var log = Notes()
    var notifier = FakeNotifier.new(log)
    var started = startup_notifying(rig.settings(), rig.ports(), HostkeeperVersion.parse(OWN), notifier)
    var report = started.boot_report()
    assert_equal(_kind(report, "alpha"), Outcome.CORRUPT)
    assert_equal(report.services.of("alpha").boot_step, BootStep.held())
    check_verdict(report.services.of("beta").verdict(), ok())
    assert_equal(notifier.sent(), 1)
    var reply = started.daemon_handle().order(rig.update("alpha", "2.0.0", 1))
    var refusal = reply.refusal()
    assert_true(Bool(refusal) and refusal.value() == Refusal.RECORD_UNREADABLE, String(reply))
    _ = rig.state  # the host's directory goes with its last use: keep it until here
    started^.end()


# Proves no hook runs for a service whose record cannot be written: the rewrite of `web`'s record fails with a full disk; nothing of
# `web` is launched (no step, no rollback, no boot step), its update is `Deferred` `journal_unavailable`, the two alerts are exactly
# the daemon's lines, and the daemon still comes ready. Catches a hook run for a service whose record cannot be written.
def test_a_record_that_cannot_be_written_runs_no_hook() raises:
    var rig = StdHost.new("boot-enospc")
    var extra = List[String]()
    extra.append('boot = "restore"')
    rig.add_with("web", "1.0.0", manifest_with("web", "1.0.0", extra))
    rig.link("web", "current", "1.0.0")
    lost_in(rig, Step.PREPARE)
    rig.reboot()
    var log = Notes()
    rig.launcher.log_to(log)
    var pair = alerting(rig.daemon().with_stores(StoreSeam.faulting(WriteFault.every_write(28))))
    var daemon = pair[0].copy()
    var alerts = pair[1].copy()
    var report = boot_pass(daemon)
    after_boot(daemon, report, FakeNotifier.new(log))
    same(
        lines(alerts),
        want(
            "hostkeeper daemon: level=error alert=journal_unavailable service=web: cannot use the state directory: No space left on device (os error 28)",
            "hostkeeper daemon: level=error alert=journal_unavailable the boot id is not written: a step record could not be read or rewritten, so the old boot id is kept; no hook runs in this start",
        ),
    )
    assert_equal(web(report).outcome.kind, Outcome.JOURNAL_UNAVAILABLE)
    check_verdict(
        web(report).verdict(),
        Finished(Verdict.deferred(None), Optional[String]("journal_unavailable")),
    )
    assert_equal(web(report).boot_step, BootStep.held())
    assert_false(report.boot_id_written)
    assert_equal(boot_id(rig), "boot-1")
    same(calls(log), want("ready"))
    assert_equal(len(rig.launcher.additive_runs()), 0)
    assert_true(Bool(report.ready))
    assert_true(report.ready.value().ok)


# Proves the boot id file is the id alone and a future record schema is held: the file holds the id and nothing else; a file with the
# id and a newline, as one written by hand, is the same boot; a missing one is a boot; a record of schema 2 is held as `record_newer`,
# unchanged, and the boot id is written all the same. Catches a boot id written with anything but the id, a written id read as a
# boot, or a newer record that stops the daemon.
def test_the_boot_id_file_is_a_bare_id_and_an_unknown_future_record_schema_is_held() raises:
    var rig = StdHost.new("boot-id-file")
    assert_true(boot_changed(rig.state, rig.clock))
    mkdir_p(rig.state)
    commit_boot(rig.state, rig.clock)
    assert_equal(read_text(rig.state + "/" + String(BOOT_ID_FILE)), "boot-1")
    put(rig.state + "/" + String(BOOT_ID_FILE), "boot-1\n")
    assert_false(boot_changed(rig.state, rig.clock))
    rig.reboot()
    assert_true(boot_changed(rig.state, rig.clock))

    var newer = String('{"schema": 2, "service": "web", "a_field_of_schema_2": true}')
    mkdir_p(rig.state + "/web")
    put(rig.state + "/web/" + String(RECORD_FILE), newer)
    var again = restart(rig)
    assert_equal(web(again.report).outcome, Outcome.record_newer(2))
    assert_true(again.report.boot_id_written)
    assert_equal(read_text(rig.state + "/web/" + String(RECORD_FILE)), newer)
    _ = rig^  # the host's directory goes with the last use of the whole rig, not of its state field: keep it until here


# Proves an unreadable boot id is a boot and is never written: a changed id is read as a boot and the same id as none, a clock whose
# boot id cannot be read is a boot whatever the file holds, or when there is no file; the boot id is then not written, the error says
# why, and the file keeps the old id with no temporary file left. Catches an unreadable boot id read as the same boot, or written as
# an empty one.
def test_an_unreadable_boot_id_is_a_boot_and_is_never_written() raises:
    var rig = StdHost.new("boot-id-unreadable")
    mkdir_p(rig.state)
    assert_true(boot_changed(rig.state, rig.clock))
    rig.clock.lose_boot_id()
    assert_true(boot_changed(rig.state, rig.clock))
    rig.clock.set_boot_id("boot-1")
    commit_boot(rig.state, rig.clock)
    assert_false(boot_changed(rig.state, rig.clock))
    rig.clock.set_boot_id("boot-2")
    assert_true(boot_changed(rig.state, rig.clock))

    rig.clock.lose_boot_id()
    assert_true(boot_changed(rig.state, rig.clock))
    var raised = False
    var text = String()
    try:
        commit_boot(rig.state, rig.clock)
    except error:
        raised = True
        text = String(error)
    assert_true(raised, "no boot id to write")
    assert_equal(text, "the boot id read from the fake clock is empty")
    assert_equal(boot_id(rig), "boot-1")
    assert_false(Bool(lstat(rig.state + "/" + String(BOOT_ID_FILE) + ".tmp")))


# Proves a Mac that lost power mid-update is not read as not rebooted because its boot id cannot be read: the start pass reports a
# reboot, alerts that the boot id is not written, and runs no hook; once the id can be read again and is another boot's, the next
# start reads the record as after a boot, rolls the cut-off `prepare` back and reports `Deferred` `rebooted`. Catches a start whose
# unreadable boot id is taken for the same boot.
def test_a_start_whose_boot_id_cannot_be_read_reports_a_reboot_and_runs_no_hook() raises:
    var rig = StdHost.new("boot-id-unknown-start")
    lost_in(rig, Step.PREPARE)
    rig.clock.lose_boot_id()
    var log = Notes()
    rig.launcher.log_to(log)
    var pair = alerting(rig.daemon())
    var daemon = pair[0].copy()
    var alerts = pair[1].copy()
    var report = boot_pass(daemon)
    assert_true(report.rebooted)
    assert_false(report.boot_id_written)
    assert_equal(boot_id(rig), "boot-1")
    same(
        lines(alerts),
        want(
            "hostkeeper daemon: level=error alert=journal_unavailable the boot id is not written: the boot id read from the fake clock is empty; no hook runs in this start",
            "hostkeeper daemon: level=error alert=journal_unavailable service=web: the boot id is not written: the boot id read from the fake clock is empty",
        ),
    )
    check_action(web(report), ResumeAction.rollback_then_deferred("rebooted"))
    assert_equal(web(report).outcome.kind, Outcome.JOURNAL_UNAVAILABLE)
    same(calls(log), List[String]())

    rig.reboot()
    var again = restart(rig)
    assert_true(again.report.rebooted)
    assert_true(again.report.boot_id_written)
    assert_equal(boot_id(rig), "boot-2")
    check_verdict(web(again.report).verdict(), rebooted_deferred())
    check_verdict(verdict_of(rig, "web"), rebooted_deferred())
    same(calls(again.log), want("run updater-web-rollback-1"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
