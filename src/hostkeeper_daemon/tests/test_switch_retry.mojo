# =============================================================================
# test_switch_retry.mojo -- the switch around a hooked step is tried again when it fails.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/switch_retry.rs, all three of its tests:
# a_refused_reload_in_the_switch_back_is_tried_again_and_the_rollback_runs_once,
# a_switch_back_refused_on_four_tries_works_on_its_fifth and
# a_switch_back_that_keeps_failing_is_tried_five_times_then_stops_the_update_link_failed.
#
# The installer's `activate` of the target before `cutover`, and of the release the update replaced before `rollback`, can meet
# a service manager that refuses one call for a moment. The update keeps its one run, and a resend of the order while it runs
# is answered `Running`, not run again.
#
# The host is an apt host: the repository installer's fake of apt and dpkg answers the tool runs of the daemon's step launcher,
# and `AptHook.refuse_reloads` makes `systemctl daemon-reload`, the last tool run of an `activate`, refuse its next calls with
# exit 5 and the text `Failed to reload daemon: Connection timed out`. The two "8 seconds" are seconds of the daemon's TestClock
# (the retries sleep on it, two seconds each), never of the wall clock.
# =============================================================================

from hostkeeper_install.fakes_apt import Inst
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_apt import labels_since, linked
from hostkeeper_daemon.testing_assert import alerting, lines, succeeded
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_threads import spawn_order
from hostkeeper_hook import Class, Phase, Step, Verdict

comptime WEB = "web"

# The refusal of a `systemctl daemon-reload` that the service manager is not ready for.
comptime REFUSED = "Failed to reload daemon: Connection timed out"

# What `daemon-reload` says when it is refused, as the installer reports it.
comptime WHY = "io_error: systemctl daemon-reload failed: Failed to reload daemon: Connection timed out"


def _failed_in_verify() -> Reply:
    return Reply.finished(Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE), Optional[String](), False)


def _retried(attempt: Int) -> String:
    """The warning of a try of the switch back that failed."""
    return String(
        "hostkeeper daemon: level=warn alert=switch_retried service=web: the switch Back failed (try ",
        attempt,
        " of 5), tried again in 2s: ",
        WHY,
    )


def _published(farm: StdHost) raises:
    """Versions 1.0.0 and 2.0.0 of `web` in the host's repository."""
    _ = farm.publish(WEB, "1.0.0")
    _ = farm.publish(WEB, "2.0.0")


# Proves a switch back that one refusal of the service manager would end is tried again: an update of `web` from 1.0.0 to 2.0.0
# whose `verify` fails meets, in the switch back, a `systemctl daemon-reload` that exits 5. The switch is tried again, the
# installer's `activate` of 1.0.0 runs again from its start and works, `rollback` runs, and the update ends with `verify`'s
# failure, not `link_failed`. A resend of the same order (same try) while `rollback` runs is answered `Running`: every step ran
# once. The retry is logged with what failed, and nothing else is. Catches a switch back that one refusal ends, a resend that
# runs the update twice, and a retry that is not told.
def test_a_refused_reload_in_the_switch_back_is_tried_again_and_the_rollback_runs_once() raises:
    var farm = StdHost.new("switch-retry-reload")
    _published(farm)
    var pair = alerting(farm.daemon())
    var daemon = pair[0].copy()
    var alerts = pair[1].copy()
    assert_equal(daemon.order(farm.install(WEB, "1.0.0", 1)), succeeded())

    farm.launcher.exits(WEB, Step.VERIFY, 1)
    var verify = farm.launcher.hold(WEB, Step.VERIFY)
    var rollback = farm.launcher.hold(WEB, Step.ROLLBACK)
    var update = farm.update(WEB, "2.0.0", 2)
    var first = spawn_order(daemon, update.copy())
    verify.entered(first)
    assert_equal(linked(farm.apt, "current"), Optional[String]("2.0.0"))
    var before_back = len(farm.apt.host.calls())
    farm.apt.hook.refuse_reloads(1, REFUSED)
    verify.release()

    rollback.entered(first)
    assert_equal(linked(farm.apt, "current"), Optional[String]("1.0.0"))
    assert_equal(daemon.order(update), Reply.running())
    rollback.release()
    assert_equal(first.join(), _failed_in_verify())

    var steps = List[Step]()
    # The install of 1.0.0.
    steps.append(Step.PREPARE)
    steps.append(Step.CUTOVER)
    steps.append(Step.VERIFY)
    steps.append(Step.CLEANUP)
    # The update to 2.0.0, once.
    steps.append(Step.PREPARE)
    steps.append(Step.CUTOVER)
    steps.append(Step.VERIFY)
    steps.append(Step.ROLLBACK)
    assert_equal(farm.launcher.steps(WEB), steps)
    # The `activate` of 1.0.0 ends with its reload: the first try's is refused (the fake host never sees it), so the second try
    # runs the whole of it again, and its reload works.
    var activate = labels_since(farm.apt, before_back)
    var reloads = 0
    var installs = 0
    for label in activate:
        if label == "systemctl daemon-reload":
            reloads += 1
        if label == "apt-get install":
            installs += 1
    assert_equal(reloads, 1, String(len(activate)) + " labels")
    assert_equal(installs, 2, String(len(activate)) + " labels")
    var installed = farm.apt.host.installed(WEB)
    assert_true(Bool(installed), "web is installed")
    assert_true(installed.value() == Inst(WEB, "1.0.0-1", "i", True))
    var expected = List[String]()
    expected.append(_retried(1))
    assert_equal(lines(alerts), expected)


# Proves the last try is made: the switch back meets four refused reloads in a row and works on its fifth and last try, 8
# seconds of the daemon's clock later, so `rollback` runs and the update ends with `verify`'s failure; the four failed tries are
# logged, and the update is not. Catches a last try that is not made, or a retry that waits another time than two seconds.
def test_a_switch_back_refused_on_four_tries_works_on_its_fifth() raises:
    var farm = StdHost.new("switch-retry-last")
    _published(farm)
    var pair = alerting(farm.daemon())
    var daemon = pair[0].copy()
    var alerts = pair[1].copy()
    assert_equal(daemon.order(farm.install(WEB, "1.0.0", 1)), succeeded())
    farm.launcher.exits(WEB, Step.VERIFY, 1)
    var verify = farm.launcher.hold(WEB, Step.VERIFY)
    var update = farm.update(WEB, "2.0.0", 2)
    var first = spawn_order(daemon, update.copy())
    verify.entered(first)
    farm.apt.hook.refuse_reloads(4, REFUSED)
    var at = farm.clock.mono_secs()
    verify.release()

    assert_equal(first.join(), _failed_in_verify())
    assert_equal(Int(farm.clock.mono_secs() - at), 8)
    assert_equal(linked(farm.apt, "current"), Optional[String]("1.0.0"))
    var steps = farm.launcher.steps(WEB)
    assert_true(steps[len(steps) - 1] == Step.ROLLBACK)
    var expected = List[String]()
    for attempt in range(1, 5):
        expected.append(_retried(attempt))
    assert_equal(lines(alerts), expected)


# Proves a switch is not tried without end and its failure is told: a `daemon-reload` that keeps failing in the switch back is
# tried five times, two seconds of the daemon's clock apart, each failure but the last logged, and then stops the update
# `link_failed` with the step record still at `rollback`, not run, and the last failure logged as `order_interrupted`. Catches
# a switch tried without end, and one whose failure is not told.
def test_a_switch_back_that_keeps_failing_is_tried_five_times_then_stops_the_update_link_failed() raises:
    var farm = StdHost.new("switch-retry-exhausted")
    _published(farm)
    var pair = alerting(farm.daemon())
    var daemon = pair[0].copy()
    var alerts = pair[1].copy()
    assert_equal(daemon.order(farm.install(WEB, "1.0.0", 1)), succeeded())
    farm.launcher.exits(WEB, Step.VERIFY, 1)
    var verify = farm.launcher.hold(WEB, Step.VERIFY)
    var update = farm.update(WEB, "2.0.0", 2)
    var first = spawn_order(daemon, update.copy())
    verify.entered(first)
    farm.apt.hook.refuse_reloads(4294967295, REFUSED)
    var at = farm.clock.mono_secs()
    verify.release()

    var reply = first.join()
    var stopped = "the switch before the step failed; nothing ran and the step is still pending"
    assert_equal(reply, Reply.interrupted(Refusal.LINK_FAILED, stopped + ": " + WHY))
    assert_equal(Int(farm.clock.mono_secs() - at), 8)
    var record = farm.rig.record(WEB)
    assert_true(record.step == Step.ROLLBACK)
    for step in farm.launcher.steps(WEB):
        assert_true(step != Step.ROLLBACK, "rollback was not run")
    var expected = List[String]()
    for attempt in range(1, 5):
        expected.append(_retried(attempt))
    expected.append(
        "hostkeeper daemon: level=error alert=order_interrupted service=web: link_failed: " + stopped + ": " + WHY
    )
    assert_equal(lines(alerts), expected)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
