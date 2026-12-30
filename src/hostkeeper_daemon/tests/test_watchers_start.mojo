# =============================================================================
# test_watchers_start.mojo -- a post-success watcher whose thread cannot start: it ends at once with the launcher's error, which the
# daemon alerts, and a watcher that has ended is replaced by the next one.
# =============================================================================
#
# Not a port of a Rust test: the Rust `Watchers::start` calls `thread::spawn`, which panics when the thread cannot start, so no Rust
# test reaches that case. The Mojo `Watchers.start` turns the failure into the end of the watcher (`RunError.LAUNCH`, "the watcher
# thread could not start: ..."), which `supervise` is given and the daemon alerts as `watcher_interrupted`, so that arm is a
# behaviour of the port. The thread's name is what the platform refuses here: `Watchers.named` gives a name over 15 bytes. The
# tests of the watchers that start are test_boot_watchers.mojo's (ported from crates/hostkeeper-daemon/tests/boot_watchers.rs).
# Not ported: nothing; there is no Rust test to port.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps.launcher import LaunchError
from hostkeeper_steps.order import RunError

from hostkeeper_daemon.boot import boot_pass
from hostkeeper_daemon.boot_types import Outcome
from hostkeeper_daemon.testing_assert import alerting, lines, name
from hostkeeper_daemon.testing_boot_more import alert, watched
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.watchers import Watchers

comptime LONG_NAME = "a-thread-name-over-fifteen-bytes"
"""A thread name the platform refuses: more than 15 bytes."""

comptime NOT_STARTED = "the watcher thread could not start: "
"""The start of the text of the launcher's error of a watcher whose thread did not start."""


# Proves a watcher whose thread cannot start is not lost unseen: the start pass reports the update as watched, no watcher runs
# afterwards, the watcher's end is the launcher's error "the watcher thread could not start: ..." (a launch error, not a verdict),
# and the daemon alerts `watcher_interrupted` with that text and leaves the service unlocked. A second start pass replaces the
# watcher that has ended with another, which ends the same way and alerts again.
# Catches a watcher that is dropped without an end, one whose failure to start is never told to the daemon, and a table that keeps
# the watcher that ended in place of the next one.
def test_a_watcher_thread_that_cannot_start_ends_with_the_launchers_error() raises:
    var rig = StdHost.new("watchers-no-thread")
    watched(rig)
    var armed = alerting(rig.daemon())
    var daemon = armed[0].copy()
    var alerts = armed[1].copy()
    daemon.ctx.watchers = Watchers.named(LONG_NAME)
    var web = name("web")

    var first = boot_pass(daemon)
    assert_true(first.services.of("web").outcome == Outcome.watching(), String(first.services.of("web").outcome))
    assert_false(daemon.ctx.watchers.running(web), "the watcher that could not start does not run")
    var prefix = alert("watcher_interrupted", "the launcher failed: " + String(NOT_STARTED))
    var one = lines(alerts)
    assert_equal(len(one), 1)
    assert_true(one[0].startswith(prefix), one[0])

    var second = boot_pass(daemon)
    assert_true(second.services.of("web").outcome == Outcome.watching(), String(second.services.of("web").outcome))
    var two = lines(alerts)
    assert_equal(len(two), 2)
    assert_true(two[1].startswith(prefix), two[1])
    assert_false(Bool(daemon.ctx.locks.holder(web)), "the service is not locked")

    var ended = daemon.ctx.watchers.wait(web)
    assert_true(Bool(ended), "the watcher left its end for the wait")
    assert_false(ended.value().is_ok(), String(ended.value()))
    assert_equal(ended.value().error.value().kind, RunError.LAUNCH, String(ended.value()))
    assert_equal(ended.value().error.value().launch.kind, LaunchError.LAUNCHER, String(ended.value()))
    assert_true(ended.value().error.value().launch.message.startswith(NOT_STARTED), String(ended.value()))
    assert_false(Bool(daemon.ctx.watchers.wait(web)), "no watcher is left to wait for")
    # The rig's directory goes with the rig: kept to here, past the daemon.
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
