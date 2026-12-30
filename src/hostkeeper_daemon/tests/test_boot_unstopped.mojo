# =============================================================================
# test_boot_unstopped.mojo -- a step the dead-man cannot stop during the start pass (design section 6.3): the daemon keeps serving,
# keeps the service locked and its record `running`, and a later run stops the unit first.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/boot_unstopped.rs, its one test:
# unstopped_keeps_serving_holds_the_lock_and_leaves_the_step_running. Nothing is left out.
#
# How the Rust seams read here:
#
#   * `crash_at(Some(AfterWrite(1)), counter)` is `crash_at(CrashPoint.after_write(1))`.
#   * The start pass on a thread is `testing_boot_more.StartPass` (a `Job`) run by `spawn_job`; its report is the `Slot` the test
#     keeps. `drop(daemon)` is `_ = daemon^`.
#   * `Daemon::new(config, dirs, ports, OWN)` with a frozen clock is `rig.daemon_with_ports(ports)`, `deadman_poll_secs` is
#     `ports.poll_secs`, and `FakeClock::frozen()` is `TestClock.frozen()`.
#   * `daemon.ctx().locks.take(..).is_err()` is a `try` that notes whether the lock was taken.
#   * The log of the launcher's calls is `Notes`, `Log` of the Rust being the harness's `Notes`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import Version
from hostkeeper_hook import Step
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.record import CrashPoint, State

from hostkeeper_daemon.boot import boot_pass
from hostkeeper_daemon.boot_types import BootReport, Outcome
from hostkeeper_daemon.locks import Package
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import RecordState, Reply
from hostkeeper_daemon.testing_assert import alerting, lines, name, succeeded
from hostkeeper_daemon.testing_boot_more import StartPass, ok_finished, same_finished
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_orders import d
from hostkeeper_daemon.testing_seams import crash_at
from hostkeeper_daemon.testing_signal import Slot
from hostkeeper_daemon.testing_threads import spawn_job


# Proves a daemon whose start pass meets a step it cannot stop exits nothing, lets go of nothing and rewrites nothing: `alpha`'s
# resumed `prepare` runs past its bound and the dead-man's stop fails; the start pass ends with `alpha` interrupted `unstopped`
# (its detail begins `service=alpha: `); the status still answers, for `beta` too, and reports `alpha` under way (stuck, its
# record unfinished and `running`) and `beta` with no record and nothing running; `alpha`'s lock is held and stuck (a second take
# fails); another order of `alpha` is `busy`, and so is a resend of the same update, with the detail naming the step that holds it
# and the order; `beta`'s order runs to `Succeeded`; the one alert is `unstoppable_unit` naming the unit and saying the step is
# left running. Once stops work again, the next start stops the unit first (`stop updater-alpha-prepare-1`, then `run
# updater-alpha-prepare-1`) and finishes the update `Succeeded`.
#
# Catches a daemon that exits, lets go of the service, or rewrites the record when a step of the start pass cannot be stopped.
def test_unstopped_keeps_serving_holds_the_lock_and_leaves_the_step_running() raises:
    var rig = StdHost.new("boot-unstopped")
    rig.add_staged("alpha", "2.0.0")
    rig.add_staged("alpha", "3.0.0")
    rig.add_staged("beta", "2.0.0")
    _ = rig.booted()
    # The daemon dies right after the first record of `alpha`'s update: `prepare` is pending.
    var dying = rig.daemon().with_stores(crash_at(CrashPoint.after_write(1)))
    var reply = dying.order(rig.update("alpha", "2.0.0", 1))
    assert_true(reply.refusal() == Optional[Refusal](Refusal.STORE_FAILED), String(reply))
    assert_equal(rig.record("alpha").state.kind, State.PENDING)
    _ = dying^

    rig.launcher.fail_stops("alpha")
    var stops = rig.launcher.stops_seen()
    var gate = rig.launcher.hold("alpha", Step.PREPARE)
    var clock = TestClock.frozen()
    # The Rust fake clock starts in boot `boot-1`, the boot the rig's clock wrote to the boot id file; a clock of another boot
    # reads the start as after a reboot and rolls `prepare` back instead of resuming it.
    clock.set_boot_id("boot-1")
    var ports = rig.ports()
    ports.clock = clock.copy()
    ports.poll_secs = Optional[UInt64](1)
    var armed = alerting(rig.daemon_with_ports(ports^))
    var daemon = armed[0].copy()
    var alerts = armed[1].copy()
    var report_slot = Slot[BootReport]()
    var pass_ = spawn_job(StartPass(daemon.copy(), report_slot), "the start pass")
    gate.entered(pass_)
    # Past the bound of `prepare` (600 seconds): the dead-man tries to stop the step, and fails. It ticks, then sleeps on the clock:
    # by its second sleep from here, one whole tick has looked past the bound.
    clock.advance(601)
    var ticked = clock.sleeps(2)
    assert_equal(stops.wait(ticked), "updater-alpha-prepare-1", "the dead-man's stop")
    gate.release()
    _ = pass_.result()
    var report = report_slot.take()
    var alpha_boot = report.services.of("alpha")
    assert_equal(alpha_boot.outcome.kind, Outcome.INTERRUPTED, String(alpha_boot.outcome))
    assert_true(alpha_boot.outcome.refusal == Refusal.UNSTOPPED, String(alpha_boot.outcome))
    assert_true(alpha_boot.outcome.detail.startswith("service=alpha: "), alpha_boot.outcome.detail)

    var alpha = name("alpha")
    assert_true(daemon.ctx.locks.holder(alpha).value().stuck, "the lock of alpha is held and stuck")
    assert_equal(rig.record("alpha").state.kind, State.RUNNING)
    var status = daemon.status()
    assert_equal(len(status.services), 2)
    assert_equal(status.services[0].service.as_str(), "alpha")
    assert_equal(status.services[1].service.as_str(), "beta")
    assert_true(status.services[0].stuck and status.services[0].step_running(), "alpha is stuck with a step running")
    assert_equal(status.services[0].record.kind, RecordState.UNFINISHED, "alpha's update is under way")
    assert_equal(status.services[0].record.record.value().state.kind, State.RUNNING)
    assert_equal(status.services[1].record.kind, RecordState.ABSENT)
    assert_false(status.services[1].step_running(), "beta runs no step")
    var package = Package(HookedVerb.UPDATE, Version.parse("2.0.0"), PackageDigest.new(d()).value())
    var taken = True
    try:
        _ = daemon.ctx.locks.take(alpha, package)
    except held:
        taken = False
    assert_false(taken, "a second take of alpha's lock fails")
    var other = daemon.order(rig.update("alpha", "3.0.0", 2))
    assert_true(other.refusal() == Optional[Refusal](Refusal.BUSY), String(other))
    var resend = daemon.order(rig.update("alpha", "2.0.0", 1))
    assert_equal(
        resend,
        Reply.refused(
            Refusal.BUSY,
            "a step of alpha that could not be stopped holds it, for an order to update it to 2.0.0",
        ),
    )
    assert_equal(daemon.order(rig.update("beta", "2.0.0", 1)), succeeded())
    var unstoppable = (
        "hostkeeper daemon: level=error alert=unstoppable_unit service=alpha: the dead-man could not stop updater-alpha-prepare-1 at its"
        " bound (the launcher failed: updater-alpha-prepare-1 could not be stopped); the step is left running"
    )
    var alerted = lines(alerts)
    assert_equal(len(alerted), 1)
    assert_equal(alerted[0], unstoppable)
    _ = daemon^

    rig.launcher.allow_stops("alpha")
    var log = Notes()
    rig.launcher.log_to(log)
    var again = rig.booted()
    var next = again[1].copy()
    same_finished(next.services.of("alpha").verdict(), ok_finished(), "alpha's update after the next start")
    var calls = lines(log)
    assert_true(len(calls) >= 2, "the launcher's first two calls")
    assert_equal(calls[0], "stop updater-alpha-prepare-1")
    assert_equal(calls[1], "run updater-alpha-prepare-1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
