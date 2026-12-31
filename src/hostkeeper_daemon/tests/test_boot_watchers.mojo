# =============================================================================
# test_boot_watchers.mojo -- the post-success watchers the start pass restarts (design section 6.4): on a thread of the daemon,
# never running `rollback`, bounded by the promotion ceiling measured from a stamp of this boot, one per service, and stopped by a
# new order of the service.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/boot_watchers.rs, all 13 of its tests:
# the_watcher_never_runs_rollback, a_wait_on_a_watcher_that_has_ended_fails_naming_it,
# the_watcher_restarts_after_a_reboot_and_never_runs_rollback, the_watcher_ceiling_ends_failed_after_commit,
# a_new_order_stops_the_watcher_and_only_one_watcher_runs_per_service, a_watcher_stopped_while_it_waits_runs_nothing_more,
# a_watcher_that_cannot_be_rebuilt_is_not_restarted, an_update_that_reaches_its_watcher_at_the_start_is_watched_on_its_thread,
# a_watcher_that_cannot_stop_its_verify_locks_the_service_and_alerts, a_watcher_that_stops_without_a_verdict_alerts,
# a_watcher_stopped_in_its_wait_ends_at_once, the_daemon_ends_its_watchers_when_it_ends and
# a_watcher_runs_while_another_service_holds_a_long_step. None is left out.
#
# How the Rust seams read here (the helpers are `testing_boot_more`'s):
#
#   * `watched(rig)` and `booted_watched(rig)` are the same two helpers; `booted_watched` gives a tuple of the daemon, the start
#     report and the party of the watcher's end (`WatchEndText`, which `watcher_ends` makes).
#   * `rig.verdict("web")` of the Rust rig (an `Option<Finished>`) is `finished_of(rig, "web")`.
#   * A closure run by `spawn` is a `Job`: `StopWatcher` for `watchers.stop`, `DaemonEnd` for `drop(daemon)`; an order is
#     `spawn_order`. The Rust comments "dropped before the daemon, which joins the watcher the gate holds" have no counterpart: a
#     `Gate` is not released when dropped, and each test releases its gates.
#   * `Signal::<()>::new()` is a `Signal[String]` that nothing sends to.
#   * `std::fs::write` of a file into the sealed tree is `write_private` after `rig.open_up()` (the harness's `open_up` of the
#     tree), and `remove_file` of the params file is `unlink`.
#   * The disk-full store is `StoreSeam.faulting(WriteFault.every_write(28))`: every write fails with errno 28.
#   * `drop(daemon)` is `_ = daemon^`; `Err(RunError::Launch(LaunchError::Launcher(why)))` is a `WatchEnd` whose error has the kind
#     `RunError.LAUNCH` and whose launch error has the kind `LaunchError.LAUNCHER`, with `message == STOPPED`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step, Verdict
from hostkeeper_steps._sys import join, unlink, write_private
from hostkeeper_steps.launcher import LaunchError
from hostkeeper_steps.order import RunError
from hostkeeper_steps.record import PARAMS_FILE, Finished
from hostkeeper_steps.record_store import WriteFault
from hostkeeper_steps.resume import ResumeAction

from hostkeeper_daemon.boot import boot_pass
from hostkeeper_daemon.boot_types import BootReport, Outcome
from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.signal import Gate, Missed, Signal
from hostkeeper_daemon.testing_assert import alerting, lines, name, succeeded
from hostkeeper_daemon.testing_boot_more import (
    DaemonEnd,
    StopWatcher,
    after_commit,
    alert,
    booted_watched,
    finished_of,
    halt_finished,
    later_steps,
    ok_finished,
    PENDING_LINE,
    same_finished,
    steps_are,
    watched,
)
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_launcher import StepReply
from hostkeeper_daemon.testing_signal import Slot
from hostkeeper_daemon.testing_start import watcher_ends, watcher_stops
from hostkeeper_daemon.testing_threads import spawn_job, spawn_order
from hostkeeper_daemon.watchers import STOPPED, WatchEnd


def _steps(*steps: Step) -> List[Step]:
    """The steps as a list."""
    var out = List[Step]()
    for step in steps:
        out.append(step)
    return out^


def _pending(n: Int) -> List[String]:
    """`n` replies of a `verify` whose promotion is pending."""
    var out = List[String]()
    for _ in range(n):
        out.append(String(PENDING_LINE))
    return out^


def _zeros(n: Int) -> List[Int]:
    """`n` exit codes 0."""
    var out = List[Int]()
    for _ in range(n):
        out.append(0)
    return out^


def _verify_pends(rig: StdHost, n: Int):
    """The next `n` runs of `web`'s `verify` report the promotion pending."""
    rig.launcher.replies_seq("web", Step.VERIFY, _zeros(n), _pending(n))


def _ended_with(ended: Optional[WatchEnd], what: String) raises -> WatchEnd:
    """What the watcher ended with; fails when there was no watcher."""
    if not ended:
        raise Error(what + ": there was no watcher")
    return ended.value().copy()


def _verdict_of(end: WatchEnd) raises -> Finished:
    """The verdict the watcher ended with."""
    if not end.finished:
        raise Error("the watcher ended without a verdict: " + String(end))
    return end.finished.value().copy()


def _stopped(end: WatchEnd, what: String) raises:
    """The watcher ended because it was stopped: no verdict, a launcher error saying so."""
    assert_false(end.is_ok(), what + ": " + String(end))
    var error = end.error.value().copy()
    assert_equal(error.kind, RunError.LAUNCH, what + ": " + String(end))
    assert_equal(error.launch.kind, LaunchError.LAUNCHER, what + ": " + String(end))
    assert_equal(error.launch.message, String(STOPPED))


# Proves a restarted watcher never runs `rollback`, and shows what ended it: a `verify` that fails (exit 1) ends it
# `Failed(after_commit)` and one that halts (exit 76) ends it with a halt; each start reports the service `Watching`, resumed as
# `WatcherRestart`, and the only step run after the first four is `verify`.
#
# Catches a watcher that rolls back, or that hides what ended it.
def test_the_watcher_never_runs_rollback() raises:
    for round in range(2):
        var code = 1 if round == 0 else 76
        var want = after_commit() if round == 0 else halt_finished()
        var rig = StdHost.new("watch-never-rolls-back-" + String(code))
        watched(rig)
        rig.launcher.exits("web", Step.VERIFY, code)
        var pair = rig.booted()
        var daemon = pair[0].copy()
        var report = pair[1].copy()
        var web = report.services.of("web")
        assert_true(web.outcome == Outcome.watching(), String(web.outcome))
        assert_true(Bool(web.action) and web.action.value() == ResumeAction(ResumeAction.WATCHER_RESTART), "the cell")
        # The watcher ends by itself; joining it waits for nothing the test holds.
        _ = _ended_with(daemon.ctx.watchers.wait(name("web")), "exit " + String(code))
        _ = daemon^
        steps_are(later_steps(rig), _steps(Step.VERIFY), "exit " + String(code))
        same_finished(finished_of(rig, "web"), want, "exit " + String(code))


# Proves an end of a watcher is something a wait can see: once the restarted watcher has ended by itself (`Failed(after_commit)`),
# a wait that names the watcher's party fails at once, with `Missed` saying `the watcher of web ended`.
#
# Catches a watcher's end that a wait cannot see.
def test_a_wait_on_a_watcher_that_has_ended_fails_naming_it() raises:
    var rig = StdHost.new("watch-ends")
    watched(rig)
    rig.launcher.exits("web", Step.VERIFY, 1)
    var started = booted_watched(rig)
    var daemon = started[0].copy()
    var report = started[1].copy()
    var ends = started[2].copy()
    assert_true(report.services.of("web").outcome == Outcome.watching(), "the start reports the watcher")
    var ended = _ended_with(daemon.ctx.watchers.wait(name("web")), "the wait")
    assert_true(_verdict_of(ended) == after_commit(), String(ended))
    var nothing = Signal[String]()
    var missed = Optional[Missed]()
    try:
        _ = nothing.wait(ends)
    except m:
        missed = Optional[Missed](m.copy())
    assert_true(Bool(missed), "a wait on a watcher that has ended fails")
    assert_equal(missed.value(), Missed("the watcher of web ended"))
    # The rig's directory goes with the rig: kept to here, past the watcher.
    _ = rig^


# Proves a watcher's ceiling begins in the new boot and never runs out early or late: the clock moved far past the ceiling (100
# seconds) in the old boot; after the reboot the watcher is restarted, `verify` stays pending until the ceiling runs out (five runs
# of `verify`: four waits of 30 seconds past 100), the update ends `Failed(after_commit)` with no `rollback`, and the stamp of the
# watcher is of boot `boot-2`.
#
# Catches a watcher whose ceiling never runs out after a reboot, or that rolls back.
def test_the_watcher_restarts_after_a_reboot_and_never_runs_rollback() raises:
    var rig = StdHost.new("watch-reboot")
    watched(rig)
    rig.clock.advance(10_000)
    rig.reboot()
    _verify_pends(rig, 10)
    var pair = rig.booted()
    var daemon = pair[0].copy()
    var report = pair[1].copy()
    assert_true(report.rebooted, "the start saw the reboot")
    assert_true(report.services.of("web").outcome == Outcome.watching(), "the watcher is restarted")
    var ended = _ended_with(daemon.ctx.watchers.wait(name("web")), "the wait")
    assert_true(_verdict_of(ended) == after_commit(), String(ended))
    steps_are(later_steps(rig), _steps(Step.VERIFY, Step.VERIFY, Step.VERIFY, Step.VERIFY, Step.VERIFY), "the later steps")
    var rec = rig.record("web")
    var began = rec.progress.watching.value().copy()
    assert_equal(began.boot_id.value().as_str(), "boot-2")


# Proves a promotion that stays pending is not watched without end: `verify` keeps reporting the promotion pending, and once the
# ceiling of 100 seconds has passed the watcher ends `Failed(after_commit)`, after five runs of `verify` and with no `rollback`.
#
# Catches a promotion that is watched without end.
def test_the_watcher_ceiling_ends_failed_after_commit() raises:
    var rig = StdHost.new("watch-ceiling")
    watched(rig)
    _verify_pends(rig, 10)
    var pair = rig.booted()
    var daemon = pair[0].copy()
    var report = pair[1].copy()
    assert_false(report.rebooted, "no reboot")
    var ended = _ended_with(daemon.ctx.watchers.wait(name("web")), "the wait")
    assert_true(_verdict_of(ended) == after_commit(), String(ended))
    steps_are(later_steps(rig), _steps(Step.VERIFY, Step.VERIFY, Step.VERIFY, Step.VERIFY, Step.VERIFY), "the later steps")
    assert_false(Step.ROLLBACK in later_steps(rig), "no rollback ran")


# Proves a service has one watcher, and a new order replaces it without running beside it: while the watcher's `verify` runs, a
# second start pass starts no other (the report says `Watching`, the later steps are the one `verify`); a new order of the service
# (3.0.0) tells the watcher to stop (the signal names `web`) and waits for it; once `verify` is released the order runs to
# `Succeeded`, no watcher runs or is left to wait for, the unit of the watcher's `verify` (`updater-web-verify-1`) was stopped by
# name, never more than one step ran at once, and the record is generation 2 of 3.0.0.
#
# Catches a second watcher of a service, or a new order refused or run beside the watcher.
def test_a_new_order_stops_the_watcher_and_only_one_watcher_runs_per_service() raises:
    var rig = StdHost.new("watch-new-order")
    watched(rig)
    rig.add_staged("web", "3.0.0")
    rig.launcher.replies("web", Step.VERIFY, StepReply(0, String(PENDING_LINE)))
    var gate = rig.launcher.hold("web", Step.VERIFY)
    var started = booted_watched(rig)
    var daemon = started[0].copy()
    var ends = started[2].copy()
    gate.entered(ends)
    var web = name("web")
    assert_true(daemon.ctx.watchers.running(web), "the watcher runs")
    var again = boot_pass(daemon)
    assert_true(again.services.of("web").outcome == Outcome.watching(), "a second start pass starts no other watcher")
    steps_are(later_steps(rig), _steps(Step.VERIFY), "the later steps")
    var stops = watcher_stops(daemon.ctx.watchers)
    var order = spawn_order(daemon, rig.update("web", "3.0.0", 2))
    # The order has told the watcher to stop and waits for it.
    assert_equal(stops.wait(order), "web", "the watcher is told to stop")
    gate.release()
    assert_equal(order.result(), succeeded())
    assert_false(daemon.ctx.watchers.running(web), "no watcher runs")
    assert_false(Bool(daemon.ctx.watchers.wait(web)), "no watcher is left to wait for")
    var unit_stopped = False
    var stopped = rig.launcher.stops()
    for i in range(len(stopped)):
        if stopped[i] == "updater-web-verify-1":
            unit_stopped = True
    assert_true(unit_stopped, "the unit of the watcher's verify was stopped by name")
    assert_equal(rig.launcher.most_running(), 1)
    var rec = rig.record("web")
    assert_equal(rec.generation, 2)
    assert_equal(rec.target_version, "3.0.0")


# Proves a stopped watcher runs nothing more: stopped while its `verify` runs (the signal names `web`), that `verify` ends, the
# wait after it ends at once, no other `verify` starts, and the watcher says why it ended (the launcher failed with `STOPPED`);
# the update has no verdict.
#
# Catches a stopped watcher that runs one more `verify`, or that waits out its poll.
def test_a_watcher_stopped_while_it_waits_runs_nothing_more() raises:
    var rig = StdHost.new("watch-stopped")
    watched(rig)
    rig.launcher.replies_seq("web", Step.VERIFY, _zeros(3), _pending(3))
    var gate = rig.launcher.hold("web", Step.VERIFY)
    var started = booted_watched(rig)
    var daemon = started[0].copy()
    var report = started[1].copy()
    var ends = started[2].copy()
    assert_true(report.services.of("web").outcome == Outcome.watching(), "the start reports the watcher")
    gate.entered(ends)
    var stops = watcher_stops(daemon.ctx.watchers)
    var slot = Slot[WatchEnd]()
    var stopping = spawn_job(StopWatcher(daemon.ctx.watchers.copy(), "web", slot), "the stop")
    assert_equal(stops.wait(stopping), "web", "the watcher is told to stop")
    gate.release()
    _ = stopping.result()
    _stopped(slot.take(), "stopped")
    steps_are(later_steps(rig), _steps(Step.VERIFY), "the later steps")
    assert_false(Bool(finished_of(rig, "web")), "the update has no verdict")
    # The daemon is kept to here: its end waits for its watcher, which the gate held until released above.
    _ = daemon^


# Proves a watcher that cannot be rebuilt is not restarted: a version directory no longer the tree the record verified (a file
# added to it) halts the update `artifact_changed`, with no watcher to wait for; with the params file gone the start reports the
# update `Unresumable` and the launcher runs no further step.
#
# Catches a watcher restarted over a release that changed, or without what it needs.
def test_a_watcher_that_cannot_be_rebuilt_is_not_restarted() raises:
    var rig = StdHost.new("watch-changed")
    watched(rig)
    rig.open_up()
    write_private(join(rig.packages_dir, "web/2.0.0/extra"), List[UInt8]("x".as_bytes()))
    var pair = rig.booted()
    var daemon = pair[0].copy()
    var report = pair[1].copy()
    var halted = Finished(Verdict.halt(), Optional[String]("artifact_changed"))
    same_finished(report.services.of("web").verdict(), halted, "the changed tree")
    assert_false(Bool(daemon.ctx.watchers.wait(name("web"))), "no watcher was started")

    var other = StdHost.new("watch-no-params")
    watched(other)
    unlink(join(join(other.state, "web"), PARAMS_FILE))
    var again = other.booted()
    var lost = again[1].copy()
    assert_equal(lost.services.of("web").outcome.kind, Outcome.UNRESUMABLE, String(lost.services.of("web").outcome))
    assert_equal(len(other.launcher.steps("web")), 4)


# Proves an update resumed at the start that reaches its watcher does not hold up the start and its watcher is not lost: the
# update's `cleanup` was cut off (the launcher lost it); at the start it is resumed as `StopUnitAndRerun`, the report says
# `Watching`, the start pass goes on, and the watcher on its thread ends the update `Succeeded`; after the first four steps the
# launcher ran `cleanup` and `verify`.
#
# Catches an update resumed at the start that reaches its watcher and holds up the start, or whose watcher is lost.
def test_an_update_that_reaches_its_watcher_at_the_start_is_watched_on_its_thread() raises:
    var rig = StdHost.new("watch-handoff")
    rig.add_staged("web", "2.0.0")
    var first = rig.booted()
    var daemon = first[0].copy()
    var texts = List[String]()
    texts.append(String(PENDING_LINE))
    texts.append(String())
    rig.launcher.replies_seq("web", Step.VERIFY, _zeros(2), texts)
    rig.launcher.lose("web", Step.CLEANUP)
    var reply = daemon.order(rig.update("web", "2.0.0", 1))
    assert_true(reply.kind == Reply.INTERRUPTED, String(reply))
    _ = daemon^
    var second = rig.booted()
    var restarted = second[0].copy()
    var report = second[1].copy()
    var web = report.services.of("web")
    assert_true(
        Bool(web.action) and web.action.value() == ResumeAction(ResumeAction.STOP_UNIT_AND_RERUN),
        "the cell",
    )
    assert_true(web.outcome == Outcome.watching(), String(web.outcome))
    var ended = _ended_with(restarted.ctx.watchers.wait(name("web")), "the wait")
    assert_true(_verdict_of(ended) == ok_finished(), String(ended))
    var steps = rig.launcher.steps("web")
    assert_equal(len(steps), 6)
    assert_true(steps[4] == Step.CLEANUP and steps[5] == Step.VERIFY, "cleanup, then verify")


# Proves a watcher whose `verify` the dead-man cannot stop is not forgotten: the watcher's `verify` runs past its bound (1000
# seconds) and its stop fails; once the watcher has ended, `web`'s lock is held and stuck, the status says the service is stuck,
# the one alert is `unstoppable_unit` naming `updater-web-verify-1`, and an order of the service is `busy`.
#
# Catches a watcher whose `verify` the dead-man cannot stop being forgotten.
def test_a_watcher_that_cannot_stop_its_verify_locks_the_service_and_alerts() raises:
    var rig = StdHost.new("watch-unstopped")
    watched(rig)
    rig.launcher.fail_stops("web")
    var stops = rig.launcher.stops_seen()
    var gate = rig.launcher.hold("web", Step.VERIFY)
    var clock = TestClock.frozen()
    var ports = rig.ports()
    ports.clock = clock.copy()
    ports.poll_secs = Optional[UInt64](1)
    var armed = alerting(rig.daemon_with_ports(ports^))
    var daemon = armed[0].copy()
    var alerts = armed[1].copy()
    var ends = watcher_ends(daemon.ctx.watchers)
    var report = boot_pass(daemon)
    assert_true(report.services.of("web").outcome == Outcome.watching(), "the start reports the watcher")
    gate.entered(ends)
    # Past the bound of `verify` (1000 seconds): the dead-man tries to stop it, and fails. It ticks, then sleeps on the clock: by
    # its second sleep from here, one whole tick has looked past the bound.
    clock.advance(1001)
    var ticked = clock.sleeps(2)
    assert_equal(stops.wait(ticked), "updater-web-verify-1", "the dead-man's stop")
    gate.release()
    var web = name("web")
    _ = _ended_with(daemon.ctx.watchers.wait(web), "the wait")
    assert_true(daemon.ctx.locks.holder(web).value().stuck, "the lock is held and stuck")
    var status = daemon.status()
    assert_true(status.services[0].stuck, "the status says the service is stuck")
    var alerted = lines(alerts)
    assert_equal(len(alerted), 1)
    assert_equal(
        alerted[0],
        alert(
            "unstoppable_unit",
            "the dead-man could not stop updater-web-verify-1 at its bound (the launcher failed: updater-web-verify-1 could not be"
            " stopped); the step is left running",
        ),
    )
    var reply = daemon.order(rig.update("web", "2.0.0", 1))
    assert_true(reply.refusal() == Optional[Refusal](Refusal.BUSY), String(reply))


# Proves a watcher that stops without a verdict is not unseen, and does not lock the service: one whose record cannot be written
# (every write fails, disk full) ends with a record error and alerts `journal_unavailable` with the exact text `cannot use the
# state directory: No space left on device (os error 28)`; one whose `verify` the launcher loses ends with a launch error and
# alerts `watcher_interrupted` with `the launcher failed: updater-web-verify-1 was lost`; neither leaves `web` locked.
#
# Catches a watcher that stops without a verdict unseen.
def test_a_watcher_that_stops_without_a_verdict_alerts() raises:
    var rig = StdHost.new("watch-journal")
    watched(rig)
    var full = rig.daemon().with_stores(StoreSeam.faulting(WriteFault.every_write(28)))
    var armed = alerting(full^)
    var daemon = armed[0].copy()
    var alerts = armed[1].copy()
    _ = boot_pass(daemon)
    var ended = _ended_with(daemon.ctx.watchers.wait(name("web")), "the wait")
    assert_false(ended.is_ok(), String(ended))
    assert_equal(ended.error.value().kind, RunError.RECORD, String(ended))
    var alerted = lines(alerts)
    assert_equal(len(alerted), 1)
    assert_equal(
        alerted[0],
        alert("journal_unavailable", "cannot use the state directory: No space left on device (os error 28)"),
    )
    assert_false(Bool(daemon.ctx.locks.holder(name("web"))), "the service is not locked")
    _ = rig^

    var lost = StdHost.new("watch-lost")
    watched(lost)
    lost.launcher.lose("web", Step.VERIFY)
    var armed_lost = alerting(lost.daemon())
    var daemon_lost = armed_lost[0].copy()
    var alerts_lost = armed_lost[1].copy()
    _ = boot_pass(daemon_lost)
    var ended_lost = _ended_with(daemon_lost.ctx.watchers.wait(name("web")), "the wait")
    assert_false(ended_lost.is_ok(), String(ended_lost))
    assert_equal(ended_lost.error.value().kind, RunError.LAUNCH, String(ended_lost))
    var alerted_lost = lines(alerts_lost)
    assert_equal(len(alerted_lost), 1)
    assert_equal(
        alerted_lost[0],
        alert("watcher_interrupted", "the launcher failed: updater-web-verify-1 was lost"),
    )
    assert_false(Bool(daemon_lost.ctx.locks.holder(name("web"))), "the service is not locked")
    _ = lost^


# Proves a stopped watcher does not wait out its poll: stopped while it waits between two runs of `verify` (the clock's next sleep
# is parked), it ends as soon as the wait sees the stop, with the launcher failing `STOPPED`, and starts no other `verify`.
#
# Catches a watcher that waits out its poll once stopped.
def test_a_watcher_stopped_in_its_wait_ends_at_once() raises:
    var rig = StdHost.new("watch-stopped-waiting")
    watched(rig)
    _verify_pends(rig, 3)
    var wait = rig.clock.park_next_sleep()
    var started = booted_watched(rig)
    var daemon = started[0].copy()
    var ends = started[2].copy()
    wait.entered(ends)
    var stops = watcher_stops(daemon.ctx.watchers)
    var slot = Slot[WatchEnd]()
    var stopping = spawn_job(StopWatcher(daemon.ctx.watchers.copy(), "web", slot), "the stop")
    assert_equal(stops.wait(stopping), "web", "the watcher is told to stop")
    wait.release()
    _ = stopping.result()
    _stopped(slot.take(), "stopped")
    steps_are(later_steps(rig), _steps(Step.VERIFY), "the later steps")
    # The daemon is kept to here: its end waits for its watcher, which the parked sleep held until released above.
    _ = daemon^


# Proves a daemon's end neither waits forever on a watcher nor leaves it running: the daemon ends while its watcher's `verify`
# runs, and again while it waits between two runs; each time the daemon's end returns once the held `verify` or wait is released,
# and no `rollback` ran.
#
# Catches a daemon whose end waits forever on a watcher, or leaves it running.
def test_the_daemon_ends_its_watchers_when_it_ends() raises:
    for round in range(2):
        var in_verify = round == 0
        var rig = StdHost.new("watch-shutdown-" + String(round))
        watched(rig)
        _verify_pends(rig, 10)
        var gate = Optional[Gate]()
        var wait = Optional[Gate]()
        if in_verify:
            gate = Optional[Gate](rig.launcher.hold("web", Step.VERIFY))
        else:
            wait = Optional[Gate](rig.clock.park_next_sleep())
        var started = booted_watched(rig)
        var daemon = started[0].copy()
        var ends = started[2].copy()
        if gate:
            gate.value().entered(ends)
        if wait:
            wait.value().entered(ends)
        var ending = spawn_job(DaemonEnd(daemon^), "the daemon's end")
        if gate:
            gate.value().release()
        if wait:
            wait.value().release()
        _ = ending.result()
        assert_false(Step.ROLLBACK in later_steps(rig), "no rollback ran")


# Proves a watcher is not held up by another service's long step: while `beta`'s `prepare` runs (and holds the step lock), `web`'s
# watcher runs its `verify` (exit 1) and ends the update `Failed(after_commit)`; `beta`'s order then runs to `Succeeded`.
#
# Catches a watcher held up by another service's long step.
def test_a_watcher_runs_while_another_service_holds_a_long_step() raises:
    var rig = StdHost.new("watch-beside")
    watched(rig)
    rig.add_staged("beta", "2.0.0")
    rig.launcher.exits("web", Step.VERIFY, 1)
    var watcher_verify = rig.launcher.hold("web", Step.VERIFY)
    var started = booted_watched(rig)
    var daemon = started[0].copy()
    var ends = started[2].copy()
    watcher_verify.entered(ends)
    var beta_prepare = rig.launcher.hold("beta", Step.PREPARE)
    var beta = spawn_order(daemon, rig.update("beta", "2.0.0", 1))
    beta_prepare.entered(beta)
    watcher_verify.release()
    var ended = _ended_with(daemon.ctx.watchers.wait(name("web")), "the wait")
    assert_true(_verdict_of(ended) == after_commit(), String(ended))
    beta_prepare.release()
    assert_equal(beta.result(), succeeded())
    _ = daemon^
    # The rig's directory goes with the rig: kept past the order and the watcher.
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
