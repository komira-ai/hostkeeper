# =============================================================================
# test_force_faults.mojo -- a force that meets a fault in its own files or in the version it resumes, and the reconcile a force
# runs after its switch.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/force_faults.rs, all ten tests:
# a_force_over_a_lost_update_that_cannot_write_its_records_is_refused, a_force_whose_halt_lift_cannot_clear_the_halt_record_is_refused,
# a_resumed_force_whose_version_is_gone_fails_release_unreadable, a_resumed_force_the_daemon_is_too_old_for_fails_daemon_too_old,
# a_force_runs_the_targets_boot_step_after_the_switch_and_before_its_units,
# a_force_whose_boot_step_fails_starts_nothing_and_fails_boot_step_failed,
# a_force_whose_boot_step_cannot_run_or_be_stopped_fails_and_a_stuck_lock_is_taken_over,
# a_force_of_a_hook_only_package_applies_it_by_its_boot_step_or_fails_hook_not_run,
# the_start_after_a_force_runs_the_boot_step_again_without_the_force_key and
# a_force_bounds_the_boot_step_by_the_prepare_ceiling_when_prepare_is_0. Nothing is left out.
#
# Deviations from the Rust, none of them a weaker assertion:
#   * The Rust helpers return `(rig, daemon)`; here a helper returns the host and a test makes its daemon with `host.daemon()`:
#     a daemon is a handle on the host's directories, and the one the force of 1.0.0 ran on holds nothing the later orders read.
#   * Rust `crash_at(Some(BeforeWrite(n)), counter)` is `StoreSeam.crashing(CrashGate.across(CrashPoint.before_write(n)))`.
#   * Rust's `during_additive` closure (it reads `current` when the boot step runs) is the harness's
#     `during_additive_current_mark`, which writes the same `boot <step> current=<link>` mark into the placed log.
#   * Rust's `Params::parse(..).after_force()` and `.target_version()` are `params_flag` and `params_value` over the params text.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import HostkeeperVersion
from hostkeeper_hook import Class, Phase, Step, Verdict
from hostkeeper_placed.fakes import Event, UnitCall
from hostkeeper_steps._sys import lstat, unlink
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.force import ForceFailure, ForceVerdict
from hostkeeper_steps.launcher import Bound
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.record import PARAMS_FILE, CrashPoint, Finished
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon.boot import after_boot, boot_pass
from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import alerting, lines, name, succeeded
from hostkeeper_daemon.testing_force import UNIT, WEB, failed, link_of, started
from hostkeeper_daemon.testing_host import StdHost, TestDaemon, runs
from hostkeeper_daemon.testing_launcher import AdditiveFault, params_flag, params_value
from hostkeeper_daemon.testing_packages import FakeNotifier


def _list(*items: String) -> List[String]:
    """The given texts as one list."""
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def _is_refused(reply: Reply, refusal: Refusal) -> Bool:
    """Whether `reply` is a refusal or an interruption with the token `refusal`."""
    var got = reply.refusal()
    return Bool(got) and got.value() == refusal


def _exists(path: String) raises -> Bool:
    """Whether anything is at `path`, a link not followed."""
    return Bool(lstat(path))


def _failing_from(host: StdHost, nth: Int) raises -> TestDaemon:
    """A daemon of `host` whose step records fail to write from the `nth` write on."""
    var seam = StoreSeam.crashing(CrashGate.across(CrashPoint.before_write(UInt64(nth))))
    return host.daemon().with_stores(seam^)


def _lost_update(label: String) raises -> StdHost:
    """`web` at 1.0.0 whose update of 1.0.0 lost its `prepare` (the launcher lost the step, so the record holds it running), with
    3.0.0 beside it."""
    var host = StdHost.new(label)
    host.add(WEB, "1.0.0")
    _ = host.pin(WEB, "3.0.0")
    var booted = host.booted()
    var daemon = booted[0].copy()
    host.launcher.lose(WEB, Step.PREPARE)
    var lost = daemon.order(host.update(WEB, "1.0.0", 1))
    assert_true(_is_refused(lost, Refusal.LAUNCHER_FAILED), label + ": " + String(lost))
    return host^


# Proves a force over an update that was lost mid-step, which writes its records twice before it switches (it flags the update,
# then closes it `forced_over`), is refused `store_failed` when either write fails, and `current` is not moved. Catches a force
# that switches on after a record it could not write.
def test_a_force_over_a_lost_update_that_cannot_write_its_records_is_refused() raises:
    for nth in range(1, 3):
        var host = _lost_update("force-faults-write-" + String(nth))
        var reply = _failing_from(host, nth).order(host.force(WEB, "3.0.0", 2, 0))
        assert_true(_is_refused(reply, Refusal.STORE_FAILED), "write " + String(nth) + ": " + String(reply))
        assert_equal(link_of(host, WEB, "current"), Optional[String]("0.0.0"), "write " + String(nth))


# Proves a force that lifts a standing halt clears the halt record, and when that write fails the force is refused `store_failed`
# and `current` is not moved. Catches a force that goes on to switch with the halt record still standing.
def test_a_force_whose_halt_lift_cannot_clear_the_halt_record_is_refused() raises:
    var host = StdHost.new("force-faults-halt")
    host.add(WEB, "1.0.0")
    _ = host.pin(WEB, "3.0.0")
    host.launcher.exits(WEB, Step.PREPARE, 76)
    var booted = host.booted()
    var daemon = booted[0].copy()
    var halted = daemon.order(host.update(WEB, "1.0.0", 1))
    assert_true(halted.kind == Reply.FINISHED and halted.verdict == Verdict.halt(), String(halted))
    daemon.ctx.halts.raise_to(name(WEB), 2)
    var reply = _failing_from(host, 1).order(host.force(WEB, "3.0.0", 2, 3))
    assert_true(_is_refused(reply, Refusal.STORE_FAILED), String(reply))
    assert_equal(link_of(host, WEB, "current"), Optional[String]("0.0.0"))


def _crashed_force(label: String) raises -> StdHost:
    """The unfinished force of web to 2.0.0 that a crash after the first write of its record leaves, with 1.0.0 forced before it."""
    var host = StdHost.new(label)
    host.manifest(WEB, "1.0.0", runs(WEB, "1.0.0", _list(UNIT)))
    host.manifest(WEB, "2.0.0", runs(WEB, "2.0.0", _list(UNIT)))
    host.forced(host.daemon(), "1.0.0", 1)
    var seam = StoreSeam.crashing(CrashGate.across(CrashPoint.after_write(UInt64(1))))
    var first = host.daemon().with_stores(seam^).order(host.force(WEB, "2.0.0", 2, 0))
    assert_true(_is_refused(first, Refusal.STORE_FAILED), String(first))
    return host^


def _failed_finished(phase: Phase, class_: Class, reason: String) -> Finished:
    """How an update ends that `Failed` in `phase`, blamed on `class_`, for `reason`."""
    return Finished(Verdict.failed(phase, class_), Optional[String](reason))


def _verdict_is(got: Optional[Finished], want: Finished) -> Bool:
    """Whether the start pass's verdict is `want`."""
    return Bool(got) and got.value() == want


# Proves the start pass resumes a force from its record alone, with no entry to stage from: when the version the record names is
# no longer whole on the host (its seal is gone) the force ends `Failed` before the commit, `release_unreadable`, blamed on the
# environment, and `current` is not moved. Catches a resumed force that switches to a version it cannot read.
def test_a_resumed_force_whose_version_is_gone_fails_release_unreadable() raises:
    var host = _crashed_force("force-faults-gone")
    var seal = Layout.package(host.rig.packages_dir + "/" + WEB).seal_path("2.0.0")
    unlink(seal)
    var booted = host.booted()
    var verdict = booted[1].services.of(WEB).verdict()
    assert_true(
        _verdict_is(verdict, _failed_finished(Phase.BEFORE_COMMIT, Class.ENVIRONMENT, "release_unreadable")),
        "the verdict of the resumed force",
    )
    assert_equal(link_of(host, WEB, "current"), Optional[String]("1.0.0"))


# Proves the start pass of a daemon older than the version's `min_hostkeeper` cannot read the manifest of the force it resumes:
# the force ends `Failed` before the commit, as the environment's fault (`daemon_too_old`), and `current` is not moved. Catches a
# resumed force that runs a manifest its daemon does not understand.
def test_a_resumed_force_the_daemon_is_too_old_for_fails_daemon_too_old() raises:
    var host = _crashed_force("force-faults-old")
    var daemon = host.daemon_running(HostkeeperVersion(0, 0, 9))
    var report = boot_pass(daemon)
    assert_true(
        _verdict_is(report.services.of(WEB).verdict(), _failed_finished(Phase.BEFORE_COMMIT, Class.ENVIRONMENT, "daemon_too_old")),
        "the verdict of the resumed force",
    )
    assert_equal(link_of(host, WEB, "current"), Optional[String]("1.0.0"))


def _restoring(version: String, run: List[String]) -> String:
    """The manifest of `web` at `version`, running `run`, whose hook names the boot step `restore`."""
    return runs(WEB, version, run).replace("[hook]\n", '[hook]\nboot = "restore"\n')


def _forced_from_one(label: String, version: String, text: String) raises -> StdHost:
    """`web` forced to 1.0.0, which runs `UNIT` and names no boot step, with `version` beside it as `text` says; the placed log is
    cleared."""
    var host = StdHost.new(label)
    host.manifest(WEB, "1.0.0", runs(WEB, "1.0.0", _list(UNIT)))
    host.manifest(WEB, version, text)
    host.forced(host.daemon(), "1.0.0", 1)
    return host^


def _calls_and_boot(host: StdHost) -> List[String]:
    """The unit calls of the host's log, and the marks the boot step left (`boot ...`), in order."""
    var out = List[String]()
    var events = host.placed_log.log().events()
    for i in range(len(events)):
        ref event = events[i]
        if event.kind == Event.UNIT:
            if event.call.kind == UnitCall.STOP:
                out.append("stop " + event.call.unit)
            elif event.call.kind == UnitCall.START:
                out.append("start " + event.call.unit)
            elif event.call.kind == UnitCall.DAEMON_RELOAD:
                out.append("reload")
        elif event.kind == Event.MARK and event.text.startswith("boot "):
            out.append(event.text)
    return out^


# Proves a force to a version whose hook names a boot step runs it once `current` names the target, after `daemon-reload` and
# before the target's unit starts, with `updater.after_force = true` and the target's version in its params, bounded by the
# target's `prepare` and `cutover` bounds together (600 + 300 s); its params file is gone after it; the force succeeds.
#
# Catches a force that leaves what the hook sets up undone until the daemon's next start (the boot step ran only there), runs it
# from the version left or after the units started, or does not tell the hook a force came.
def test_a_force_runs_the_targets_boot_step_after_the_switch_and_before_its_units() raises:
    var host = _forced_from_one("force-reconcile", "2.0.0", _restoring("2.0.0", _list(UNIT)))
    var daemon = host.daemon()
    host.launcher.during_additive_current_mark(host.placed_log, host.rig.packages_dir + "/" + WEB + "/current")
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 2, 0)), succeeded())
    assert_equal(
        _calls_and_boot(host),
        _list("stop " + UNIT, "reload", "boot restore current=2.0.0", "start " + UNIT),
    )
    var ran = host.launcher.additive_ran()
    assert_equal(len(ran), 1, String(len(ran)))
    assert_equal(ran[0].call.service, WEB)
    assert_equal(ran[0].call.step, "restore")
    assert_equal(ran[0].call.bound, Bound.seconds(900))
    assert_true(params_flag(ran[0].params_text, "updater.after_force"), ran[0].params_text)
    assert_equal(params_value(ran[0].params_text, "updater.target_version"), Optional[String]("2.0.0"))
    assert_false(_exists(host.state + "/" + WEB + "/" + PARAMS_FILE))
    assert_equal(link_of(host, WEB, "current"), Optional[String]("2.0.0"))


# Proves a boot step that exits 1 fails the force after the commit, `boot_step_failed`, blamed on the release, with one
# `force_failed` alert naming the step's end: `current` is on the target, its unit is not started, the force record keeps
# `start_failed` (a token every release reads), and a resend is answered from the record with the same reason. Once the step
# passes, a second force of the version starts the unit.
#
# Catches a force that reports a host converged, or starts its unit, while the reconcile of what it needs failed.
def test_a_force_whose_boot_step_fails_starts_nothing_and_fails_boot_step_failed() raises:
    var host = _forced_from_one("force-reconcile-fails", "2.0.0", _restoring("2.0.0", _list(UNIT)))
    var pair = alerting(host.daemon())
    var daemon = pair[0].copy()
    var alerts = pair[1].copy()
    host.launcher.additive_reply(WEB, 1, '{"reason":"no_marker"}')
    var boot_failed = failed(Phase.AFTER_COMMIT, Class.RELEASE, "boot_step_failed")
    var order = host.force(WEB, "2.0.0", 2, 0)
    assert_equal(daemon.order(order), boot_failed)
    assert_equal(link_of(host, WEB, "current"), Optional[String]("2.0.0"))
    assert_equal(len(started(host)), 0, String(len(started(host))))
    assert_equal(len(host.units.active()), 0)
    var verdict = host.record(WEB).force.value().verdict.copy()
    assert_true(
        Bool(verdict) and verdict.value() == ForceVerdict.failed(ForceFailure.START_FAILED),
        "the force record keeps start_failed",
    )
    assert_equal(
        lines(alerts),
        _list(
            'hostkeeper daemon: level=error alert=force_failed service=web: boot_step_failed: the boot step ended with code Some(1): {"reason":"no_marker"}'
        ),
    )
    var again = daemon.order(order)
    assert_equal(again.kind, Reply.FINISHED, "a resend is answered from the record")
    assert_equal(again.reason, Optional[String]("boot_step_failed"))
    assert_true(again.resent)
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 3, 0)), succeeded())
    assert_equal(started(host), _list(UNIT))


# Proves a boot step whose hook does not start fails the force `boot_step_failed`, and the service's lock is free after it; one
# whose unit the launcher lost and cannot stop fails it the same way, with an `unstoppable_unit` alert, and keeps the service
# locked for good (stuck), as a boot step at the daemon's start does: a resend of that force is answered from its record, and
# another force takes the stuck lock over, as it takes over any step's that could not be stopped.
#
# Catches a force that lets go of the lock while a boot step may still run, or a stuck lock no force can take over.
def test_a_force_whose_boot_step_cannot_run_or_be_stopped_fails_and_a_stuck_lock_is_taken_over() raises:
    var host = _forced_from_one("force-reconcile-lost", "2.0.0", _restoring("2.0.0", _list(UNIT)))
    var pair = alerting(host.daemon())
    var daemon = pair[0].copy()
    var alerts = pair[1].copy()
    var boot_failed = failed(Phase.AFTER_COMMIT, Class.RELEASE, "boot_step_failed")
    host.launcher.additive_fault_of(WEB, AdditiveFault.NO_START)
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 2, 0)), boot_failed)
    assert_false(Bool(daemon.ctx.locks.holder(name(WEB))))
    host.launcher.additive_fault_of(WEB, AdditiveFault.LOST_UNSTOPPABLE)
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 3, 0)), boot_failed)
    assert_equal(len(started(host)), 0, String(len(started(host))))
    var held = daemon.ctx.locks.holder(name(WEB))
    assert_true(Bool(held), "held")
    assert_true(held.value().stuck, String(held.value().holder))
    var seen = lines(alerts)
    assert_equal(len(seen), 3, String(len(seen)))
    assert_true(
        seen[0].startswith(
            "hostkeeper daemon: level=error alert=force_failed service=web: boot_step_failed: the hook did not start"
        ),
        seen[0],
    )
    assert_true(
        seen[1].startswith("hostkeeper daemon: level=error alert=unstoppable_unit service=web: "),
        seen[1],
    )
    assert_true(seen[1].endswith(", so web stays locked"), seen[1])
    assert_true(
        seen[2].startswith("hostkeeper daemon: level=error alert=force_failed service=web: boot_step_failed: "),
        seen[2],
    )
    var again = daemon.order(host.force(WEB, "2.0.0", 3, 0))
    assert_equal(again.kind, Reply.FINISHED, "a resend is answered from the record")
    assert_equal(again.reason, Optional[String]("boot_step_failed"))
    assert_true(again.resent)
    assert_equal(daemon.order(host.force(WEB, "1.0.0", 4, 0)), succeeded())
    assert_false(Bool(daemon.ctx.locks.holder(name(WEB))))
    assert_equal(started(host), _list(UNIT))


# Proves a package that runs no unit and has a hook makes its whole effect in its hook: forced to a version with no boot step,
# nothing of it is applied, so the force fails `hook_not_run` after the commit, runs no step and starts nothing, rather than
# report the host converged; forced to a version with a boot step, the force runs it, tells it of the force, and succeeds.
#
# Catches a force of a configuration package judged `Succeeded` by an empty run set alone, while none of its configuration was
# written.
def test_a_force_of_a_hook_only_package_applies_it_by_its_boot_step_or_fails_hook_not_run() raises:
    var host = _forced_from_one("force-hook-only", "2.0.0", runs(WEB, "2.0.0", List[String]()))
    host.manifest(WEB, "3.0.0", _restoring("3.0.0", List[String]()))
    var daemon = host.daemon()
    assert_equal(
        daemon.order(host.force(WEB, "2.0.0", 2, 0)),
        failed(Phase.AFTER_COMMIT, Class.RELEASE, "hook_not_run"),
    )
    assert_equal(link_of(host, WEB, "current"), Optional[String]("2.0.0"))
    assert_equal(len(host.launcher.additive_ran()), 0)
    assert_equal(len(started(host)), 0, String(len(started(host))))
    assert_equal(daemon.order(host.force(WEB, "3.0.0", 3, 0)), succeeded())
    var ran = host.launcher.additive_ran()
    assert_equal(len(ran), 1, String(len(ran)))
    assert_equal(ran[0].call.step, "restore")
    assert_true(params_flag(ran[0].params_text, "updater.after_force"), ran[0].params_text)
    assert_equal(link_of(host, WEB, "current"), Optional[String]("3.0.0"))


# Proves that after a force has run the target's boot step, the daemon's next start runs it again from `current`, as at every
# start, without `updater.after_force`: the step is the hook's reconcile, run by both, and at the start it is bounded by the
# `cutover` bound alone (300 s).
#
# Catches a boot step that a force runs in place of the start's, or a start that tells the hook of a force that is over.
def test_the_start_after_a_force_runs_the_boot_step_again_without_the_force_key() raises:
    var host = _forced_from_one("force-reconcile-start", "2.0.0", _restoring("2.0.0", _list(UNIT)))
    var daemon = host.daemon()
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 2, 0)), succeeded())
    _ = daemon^
    var booted = host.booted()
    var restarted = booted[0].copy()
    var report = booted[1].copy()
    after_boot(restarted, report, FakeNotifier.new(Notes()))
    var ran = host.launcher.additive_ran()
    assert_equal(len(ran), 2, String(len(ran)))
    assert_false(params_flag(ran[1].params_text, "updater.after_force"), ran[1].params_text)
    assert_equal(ran[1].call.bound, Bound.seconds(300))


# Proves a target whose `prepare` bound is 0 (the updater's ceiling) gives the boot step a force runs the ceiling, 3600 s, plus
# its `cutover` bound, 300 s.
#
# Catches a force that bounds a boot step which may have to fetch what `prepare` would have by the `cutover` bound alone, or by
# none.
def test_a_force_bounds_the_boot_step_by_the_prepare_ceiling_when_prepare_is_0() raises:
    var text = _restoring("2.0.0", _list(UNIT)).replace("prepare = 600", "prepare = 0")
    var host = _forced_from_one("force-reconcile-ceiling", "2.0.0", text)
    var daemon = host.daemon()
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 2, 0)), succeeded())
    var ran = host.launcher.additive_ran()
    assert_equal(len(ran), 1, String(len(ran)))
    assert_equal(ran[0].call.bound, Bound.seconds(3900))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
