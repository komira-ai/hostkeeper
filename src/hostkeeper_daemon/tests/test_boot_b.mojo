# =============================================================================
# test_boot_b.mojo -- the start pass (design section 6.5), second half: the order of the start, a release changed under an
# unfinished update, an update that cannot be rebuilt, a locked service, what the start cannot list, the alert line, the store seam,
# a link in a release, a service named `boot-id`, a daemon killed between two rewrites, stale entries of the boot id, and a record of
# another service.
# =============================================================================
#
# The port of the last thirteen tests of crates/hostkeeper-daemon/tests/boot.rs (the first half is test_boot_a.mojo):
# the_start_runs_its_parts_in_order_with_before_records_first, a_release_changed_under_an_unfinished_update_halts_it,
# an_update_that_cannot_be_rebuilt_is_held, an_update_whose_service_is_locked_at_the_start_is_left_busy,
# what_the_start_cannot_list_is_an_error_or_an_alert, an_alert_is_one_error_line_with_its_alert_field,
# a_store_seam_that_stops_nothing_changes_nothing, a_release_with_a_link_in_it_halts_the_update_and_a_halt_needs_its_record,
# a_service_named_boot_id_keeps_its_directory_and_takes_orders, a_daemon_killed_between_two_rewrites_reads_both_as_after_a_boot,
# stale_entries_of_the_boot_id_are_cleared_or_keep_the_old_boot_id and
# a_record_of_another_service_is_held_and_a_full_attempt_count_is_kept. Nothing is left out.
#
# How the Rust seams read here: see test_boot_a.mojo; also
#   * `Arc<AtomicU64>` counted by `crash_at(None, count)` is `CrashGate.never()` read through `before_writes()`;
#   * `rig.scratch.path().join(x)` is `rig.rig.dir.join(x)`; `rig.packages.join(x)` is `rig.packages_dir + "/" + x`;
#   * `open_up(path)` is the harness's `open_up` of `testing_apt`; `Daemon::new(config, dirs, ports, old)` is
#     `rig.daemon_running(old)`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_config.names import Version
from hostkeeper_hook import Phase, Step, Verdict
from hostkeeper_steps._sys import lstat, mkdir_p, read_text, remove_tree, symlink, unlink, write_private
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.record import RECORD_FILE, Finished, State
from hostkeeper_steps.record_store import CrashGate, RecordStore, WriteFault
from hostkeeper_steps.resume import ResumeAction
from hostkeeper_steps.record import CrashPoint

from hostkeeper_daemon.alerts import ALERT_JOURNAL, alert_line
from hostkeeper_daemon.boot import after_boot, boot_pass
from hostkeeper_daemon.boot_types import BOOT_ID_FILE, BootReport, BootStep, Outcome, Stage
from hostkeeper_daemon.locks import Package
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.start import startup_notifying
from hostkeeper_daemon.testing_apt import open_up
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_boot import (
    boot_id,
    calls,
    check_action,
    check_no_verdict,
    check_verdict,
    failed,
    lost_in,
    ok,
    put,
    rebooted_deferred,
    restart,
    same,
    there,
    two_unfinished,
    verdict_of,
    want,
    web,
)
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_orders import OWN, d
from hostkeeper_daemon.testing_packages import FakeNotifier


def _own() raises -> HostkeeperVersion:
    """The version of the daemon under test."""
    return HostkeeperVersion.parse(OWN)


def _full_disk() -> StoreSeam:
    """A seam that fails every write of a step record with `ENOSPC`."""
    return StoreSeam.faulting(WriteFault.every_write(28))


# Proves the start runs its parts in order: the registration socket and the placed links first, then the records, the boot id, the
# uninstalls, the updates, the watchers, the run units, the boot steps and the readiness notice. Catches a start whose parts run out
# of order.
def test_the_start_runs_its_parts_in_order_with_before_records_first() raises:
    var rig = StdHost.new("boot-order")
    var notifier = FakeNotifier.new(Notes())
    var started = startup_notifying(rig.settings(), rig.ports(), _own(), notifier)
    var report = started.boot_report()
    var order: List[Stage] = [
        Stage.UNLINK_REGISTRATION_SOCKET,
        Stage.CLEAR_POLICY_RC_D,
        Stage.BEFORE_RECORDS,
        Stage.READ_RECORDS,
        Stage.WRITE_BOOT_ID,
        Stage.RESUME_UNINSTALLS,
        Stage.RUN_UPDATES,
        Stage.RESTART_WATCHERS,
        Stage.START_RUN_UNITS,
        Stage.BOOT_STEPS,
        Stage.READY,
    ]
    assert_equal(len(report.stages), len(order))
    for i in range(len(order)):
        assert_equal(report.stages[i], order[i])
    assert_true(Bool(report.ready))
    assert_true(report.ready.value().ok)
    started^.end()
    _ = rig.state  # the host's directory goes with its last use: keep it until here


# Proves a release changed under an unfinished update is not run and not lost: the tree of 2.0.0 no longer has the digest the record
# verified, so the update halts with `artifact_changed` after its unit is stopped, and nothing of it runs; when the unit cannot be
# stopped, the update is left as it was. Catches a release changed under an unfinished update being run, or the update lost.
def test_a_release_changed_under_an_unfinished_update_halts_it() raises:
    var rig = StdHost.new("boot-changed")
    lost_in(rig, Step.CUTOVER)
    open_up(rig.packages_dir + "/web/2.0.0")
    put(rig.packages_dir + "/web/2.0.0/extra", "x")
    rig.launcher.fail_stops("web")
    var first = restart(rig)
    var outcome = web(first.report).outcome.copy()
    assert_true(outcome.kind == Outcome.INTERRUPTED and outcome.refusal == Refusal.LAUNCHER_FAILED, String(outcome))
    same(calls(first.log), want("stop updater-web-cutover-1"))
    check_no_verdict(verdict_of(rig, "web"))

    rig.launcher.allow_stops("web")
    var second = restart(rig)
    var halted = Finished(Verdict.halt(), Optional[String]("artifact_changed"))
    check_verdict(web(second.report).verdict(), halted)
    check_verdict(verdict_of(rig, "web"), halted)
    same(calls(second.log), want("stop updater-web-cutover-1"))


# Proves an update is not resumed without what it needs: with its params file gone, or its package directory gone, or under a daemon
# older than its manifest asks for, the update is held as unresumable and nothing of it runs. Catches an update resumed without what
# it needs.
def test_an_update_that_cannot_be_rebuilt_is_held() raises:
    var rig = StdHost.new("boot-no-params")
    lost_in(rig, Step.PREPARE)
    unlink(rig.state + "/web/params.toml")
    var first = restart(rig)
    assert_equal(web(first.report).outcome.kind, Outcome.UNRESUMABLE)
    same(calls(first.log), List[String]())

    var other = StdHost.new("boot-no-package")
    lost_in(other, Step.PREPARE)
    open_up(other.packages_dir + "/web/2.0.0")
    remove_tree(other.packages_dir + "/web/2.0.0")
    var second = restart(other)
    assert_equal(web(second.report).outcome.kind, Outcome.UNRESUMABLE)

    var third = StdHost.new("boot-old-daemon")
    lost_in(third, Step.PREPARE)
    var daemon = third.daemon_running(HostkeeperVersion.parse("0.0.1"))
    var report = boot_pass(daemon)
    assert_equal(web(report).outcome.kind, Outcome.UNRESUMABLE)
    # Only the lost prepare ran.
    assert_equal(len(third.launcher.steps("web")), 1)


# Proves a start pass does not run an update whose service is locked: the update is left as it is and reported busy, with the lock's
# holder named. Catches a start pass that runs an update whose service is locked.
def test_an_update_whose_service_is_locked_at_the_start_is_left_busy() raises:
    var rig = StdHost.new("boot-locked")
    lost_in(rig, Step.PREPARE)
    var daemon = rig.daemon()
    var package = Package(HookedVerb.FORCE_ROLLBACK, Version.parse("1.0.0"), PackageDigest.new(d()).value().copy())
    var held = daemon.ctx.locks.take(name("web"), package^)
    var report = boot_pass(daemon)
    var outcome = web(report).outcome.copy()
    assert_equal(outcome.kind, Outcome.INTERRUPTED)
    assert_true(outcome.refusal == Refusal.BUSY, String(outcome))
    assert_equal(outcome.detail, "service=web: locked by an order to force_rollback it to 1.0.0")
    held^.release()
    _ = rig.state  # the host's directory goes with its last use: keep it until here


# Proves a start pass does not go on without its records, nor stop at a package directory it cannot list: a state directory that is
# not a directory is an error naming it; a package directory that cannot be listed runs no boot step, and the notice still goes out
# (reported as failed when the service manager is gone). Catches a start pass that goes on without its records, or one that stops at a
# package directory it cannot list.
def test_what_the_start_cannot_list_is_an_error_or_an_alert() raises:
    var rig = StdHost.new("boot-unlisted")
    write_private(rig.state, List[UInt8]("not a directory".as_bytes()))
    var raised = False
    var text = String()
    try:
        _ = boot_pass(rig.daemon())
    except error:
        raised = True
        text = String(error)
    assert_true(raised, "refused")
    assert_true(text.startswith("cannot list the step records under " + rig.state), text)

    var other = StdHost.new("boot-packages-unlisted")
    remove_tree(other.packages_dir)
    write_private(other.packages_dir, List[UInt8]("not a directory".as_bytes()))
    var pair = other.booted()
    var daemon = pair[0].copy()
    var report = pair[1].copy()
    var notifier = FakeNotifier.failing()
    after_boot(daemon, report, notifier)
    assert_true(report.services.is_empty())
    assert_equal(notifier.sent(), 1)
    assert_true(Bool(report.ready))
    assert_false(report.ready.value().ok)
    assert_equal(report.ready.value().error, "the service manager is gone")


# Proves an alert is one line a search for `alert=` finds, naming its level: the line is exactly the daemon's prefix, `level=error`,
# the `alert=` field and the detail. Catches an alert that a log search for `alert=` would miss, or that names no level.
def test_an_alert_is_one_error_line_with_its_alert_field() raises:
    assert_equal(
        alert_line(String(ALERT_JOURNAL), "service=web: disk full"),
        "hostkeeper daemon: level=error alert=journal_unavailable service=web: disk full",
    )


# Proves a seam that stops nothing changes nothing outside a test: with a gate that stops nothing, an update runs to its verdict and
# every write is counted (the first record, then `pending`, `running` and `done` for each of the four steps but the first's
# `pending`, then the verdict). Catches a seam that changes the daemon's own record writes outside a test.
def test_a_store_seam_that_stops_nothing_changes_nothing() raises:
    var rig = StdHost.new("boot-seam")
    rig.add_staged("web", "2.0.0")
    var count = CrashGate.never()
    var daemon = rig.daemon().with_stores(StoreSeam.crashing(count.copy()))
    assert_equal(daemon.order(rig.update("web", "2.0.0", 1)), Reply.finished(Verdict.succeeded(False), Optional[String](), False))
    assert_equal(count.before_writes(), 13)
    assert_equal(rig.record("web").state.kind, State.FINISHED)


# Proves a release that is not a tree of plain files is not run, and its halt is not lost when the record cannot be written: a link in
# 2.0.0 halts the update with `artifact_changed`; when the halt cannot be written either, no hook runs and the update is
# `journal_unavailable`. Catches a release with a link in it being run, or its halt lost.
def test_a_release_with_a_link_in_it_halts_the_update_and_a_halt_needs_its_record() raises:
    var rig = StdHost.new("boot-link")
    lost_in(rig, Step.CUTOVER)
    open_up(rig.packages_dir + "/web/2.0.0")
    symlink("nowhere", rig.packages_dir + "/web/2.0.0/link")
    var first = restart(rig)
    check_verdict(web(first.report).verdict(), Finished(Verdict.halt(), Optional[String]("artifact_changed")))
    same(calls(first.log), want("stop updater-web-cutover-1"))

    var other = StdHost.new("boot-halt-unwritten")
    lost_in(other, Step.PREPARE)
    open_up(other.packages_dir + "/web/2.0.0")
    put(other.packages_dir + "/web/2.0.0/extra", "x")
    var daemon = other.daemon().with_stores(_full_disk())
    var report = boot_pass(daemon)
    assert_equal(web(report).outcome.kind, Outcome.JOURNAL_UNAVAILABLE)
    check_no_verdict(verdict_of(other, "web"))
    var steps = other.launcher.steps("web")
    assert_equal(len(steps), 1)
    assert_true(steps[0] == Step.PREPARE)


# Proves the daemon's own file does not take the place of a service: a service named `boot-id` has its directory and record read as
# any other, the boot id is written beside it, and a new update of that service runs. Catches the daemon's own file taking the place
# of a service.
def test_a_service_named_boot_id_keeps_its_directory_and_takes_orders() raises:
    var rig = StdHost.new("boot-named-boot-id")
    rig.add_staged("boot-id", "2.0.0")
    var pair = rig.booted()
    var first = pair[0].copy()
    rig.launcher.lose("boot-id", Step.PREPARE)
    var reply = first.order(rig.update("boot-id", "2.0.0", 1))
    assert_true(Bool(reply.refusal()) and reply.refusal().value() == Refusal.LAUNCHER_FAILED, String(reply))
    var again = restart(rig)
    check_verdict(again.report.services.of("boot-id").verdict(), ok())
    assert_true(again.report.boot_id_written)
    assert_true(Bool(lstat(rig.state + "/boot-id")))
    assert_equal(boot_id(rig), "boot-1")

    rig.add_staged("boot-id", "3.0.0")
    var next = again.daemon.order(rig.update("boot-id", "3.0.0", 2))
    assert_equal(next, Reply.finished(Verdict.succeeded(False), Optional[String](), False))
    _ = rig.state  # the host's directory goes with its last use: keep it until here


# Proves a daemon killed between the rewrites of two services does not write the boot id, nor read one record twice as after a boot:
# the first record is rewritten and the daemon dies; the boot id stays, and the next start reads both as after a boot, each reaching
# its cell's verdict. Catches a daemon killed between the rewrites of two services that writes the boot id.
def test_a_daemon_killed_between_two_rewrites_reads_both_as_after_a_boot() raises:
    var rig = StdHost.new("boot-two-rewrites")
    two_unfinished(rig)
    rig.reboot()
    var dying = rig.daemon().with_stores(StoreSeam.crashing(CrashGate.across(CrashPoint.after_write(1))))
    var report = boot_pass(dying)
    assert_equal(report.services.of("beta").outcome.kind, Outcome.JOURNAL_UNAVAILABLE)
    assert_false(report.boot_id_written)
    _ = dying^
    var again = restart(rig)
    assert_true(again.report.rebooted)
    check_action(again.report.services.of("alpha"), ResumeAction(ResumeAction.RERUN_STEP))
    check_verdict(again.report.services.of("alpha").verdict(), rebooted_deferred())
    check_verdict(again.report.services.of("beta").verdict(), failed(Phase.BEFORE_COMMIT))
    same(calls(again.log), want("run updater-alpha-rollback-1", "run updater-beta-rollback-1"))


def _blocked_boot_id(kase: String, blocked: String) raises:
    """A start whose boot id, or its temporary file, is a directory keeps the old boot id and runs no hook, still sends the readiness
    notice, and once the directory is cleared the next start reads the record as after a boot."""
    var rig = StdHost.new("boot-stale-" + kase)
    lost_in(rig, Step.PREPARE)
    unlink(rig.state + "/" + String(BOOT_ID_FILE))
    mkdir_p(rig.state + "/" + blocked + "/inside")
    rig.reboot()
    var log = Notes()
    rig.launcher.log_to(log)
    var report = boot_pass(rig.daemon())
    assert_false(report.boot_id_written, kase)
    assert_equal(web(report).outcome.kind, Outcome.JOURNAL_UNAVAILABLE)
    after_boot(rig.daemon(), report, FakeNotifier.new(log))
    same(calls(log), want("ready"))
    remove_tree(rig.state + "/" + blocked)
    var again = restart(rig)
    assert_true(again.report.rebooted, kase)
    check_verdict(web(again.report).verdict(), rebooted_deferred())


# Proves a stale temporary file of the boot id does not stop every later start, is not followed, and does not leave hooks running when
# it cannot be cleared: a stale file and a stale link are replaced (the link's target untouched); a stale directory, and a directory
# where the boot id goes, keep the old boot id, no hook runs, the readiness notice still goes out, and once cleared the next start
# reads the records as after a boot. Catches a stale temporary file of the boot id that stops every later start, is followed, or
# leaves hooks running when it cannot be cleared.
def test_stale_entries_of_the_boot_id_are_cleared_or_keep_the_old_boot_id() raises:
    var tmp = String(BOOT_ID_FILE) + ".tmp"
    var rig = StdHost.new("boot-stale-file")
    mkdir_p(rig.state)
    put(rig.state + "/" + tmp, "stale")
    var target = rig.rig.dir.join("target")
    put(target, "kept")
    var first = rig.booted()
    assert_true(first[1].boot_id_written)
    var other = StdHost.new("boot-stale-link")
    mkdir_p(other.state)
    symlink(target, other.state + "/" + tmp)
    var second = other.booted()
    assert_true(second[1].boot_id_written)
    assert_equal(read_text(target), "kept")
    assert_equal(boot_id(other), "boot-1")
    _ = rig.state  # the host's directory goes with its last use: keep it until here

    _blocked_boot_id("dir", tmp)
    _blocked_boot_id("id-dir", String(BOOT_ID_FILE))


# Proves a record is not trusted for a service it does not name, and a counter at its end does not stop the start: a record naming
# another service is held as corrupt while the other services go on; a cut-off `rollback` whose attempt is the largest count runs
# again and the update ends. Catches a record trusted for a service it does not name, or a counter at its end that stops the start.
def test_a_record_of_another_service_is_held_and_a_full_attempt_count_is_kept() raises:
    var rig = StdHost.new("boot-misfiled")
    two_unfinished(rig)
    var alpha = rig.record("alpha")
    alpha.service = "beta"
    RecordStore(rig.state + "/alpha").save(alpha)
    var notifier = FakeNotifier.new(Notes())
    var started = startup_notifying(rig.settings(), rig.ports(), _own(), notifier)
    var report = started.boot_report()
    assert_equal(
        report.services.of("alpha").outcome, Outcome.corrupt('the step record names the service "beta"')
    )
    check_verdict(report.services.of("beta").verdict(), ok())
    assert_equal(notifier.sent(), 1)
    started^.end()
    _ = rig.state  # the host's directory goes with its last use: keep it until here

    var other = StdHost.new("boot-full-attempt")
    other.launcher.exits("web", Step.VERIFY, 1)
    lost_in(other, Step.ROLLBACK)
    var rec = other.record("web")
    rec.attempt = UInt32.MAX
    RecordStore(other.state + "/web").save(rec)
    other.reboot()
    var again = restart(other)
    check_verdict(web(again.report).verdict(), failed(Phase.GATE_RELEASE))
    assert_equal(other.record("web").attempt, UInt32.MAX)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
