# =============================================================================
# test_ctx_watch_end.mojo -- what the daemon does when a post-success watcher ends because the dead-man could not stop its step:
# the service is locked for good unless an order holds its lock, and the alert `unstoppable_unit` is said either way.
# =============================================================================
#
# The port of `WatchSupervisor::end` of crates/hostkeeper-daemon/src/ctx.rs (the `RunError::Unstopped` arm). The Rust covers the arm
# where the lock is free through the tests of the watchers (tests/watchers.rs, ported in test_boot_watchers.mojo); the arm where an
# order holds the lock ("that order's run stops the unit first") has no Rust test, so this one writes it.
#
# Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_config.names import Version
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.launcher import LaunchError
from hostkeeper_steps.order import RunError

from hostkeeper_daemon.alerts import ALERT_UNSTOPPABLE, AlertSink, alert_line
from hostkeeper_daemon.ctx import WatchSupervisor
from hostkeeper_daemon.locks import Held, Holder, Package, ServiceLocks
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.testing_assert import lines, name
from hostkeeper_daemon.testing_orders import d
from hostkeeper_daemon.watchers import WatchEnd


def _package() raises -> Package:
    """The package a post-success watcher of `web` was started for: an update to 2.0.0."""
    return Package(HookedVerb.UPDATE, Version.parse("2.0.0"), PackageDigest.new(d()).value())


def _unstopped() -> RunError:
    """The end of a watcher whose dead-man could not stop its unit."""
    var error = RunError(RunError.UNSTOPPED)
    error.text = String("web-verify.service")
    error.launch = LaunchError.launcher(String("the unit would not stop"))
    return error^


def _held(locks: ServiceLocks, holder: Holder) -> Optional[Held]:
    """Who holds the lock of `web`, tried for `holder`; none when it was free (and is let go again)."""
    try:
        var guard = locks.take_for(name("web"), holder)
        guard^.release()
    except held:
        return Optional[Held](held.copy())
    return None


# Proves a watcher that ends unstopped while an order holds the service's lock leaves that lock to the order, which stops the unit
# first, and still says `unstoppable_unit` with the service and the reason; the lock is still the order's, not stuck. Catches a
# watcher that takes the lock over from a running order, or one that ends in silence.
def test_an_unstopped_watcher_leaves_the_lock_to_the_order_that_holds_it() raises:
    var locks = ServiceLocks()
    var log = Notes()
    var order = locks.take_for(name("web"), Holder.uninstall())
    var supervisor = WatchSupervisor(locks.copy(), AlertSink.into(log), name("web"), _package())
    var error = _unstopped()
    supervisor.end(WatchEnd.failed(error.copy()))
    var want = List[String]()
    want.append(alert_line(String(ALERT_UNSTOPPABLE), "service=web: " + String(error)))
    assert_equal(lines(log), want)
    var held = _held(locks, Holder.uninstall())
    assert_true(Bool(held), "still held")
    assert_true(held.value().holder == Holder.uninstall(), "by the order")
    assert_true(not held.value().stuck, "not stuck")
    order^.release()
    assert_true(not Bool(_held(locks, Holder.uninstall())), "free once the order is over")


# Proves a watcher that ends unstopped with the lock free keeps the service locked for good as its package, stuck, and says
# `unstoppable_unit`; another order is then told who holds it. Catches an unstoppable unit left with the service unlocked, which
# a new order would run beside.
def test_an_unstopped_watcher_locks_a_free_service_for_good() raises:
    var locks = ServiceLocks()
    var log = Notes()
    var package = _package()
    var supervisor = WatchSupervisor(locks.copy(), AlertSink.into(log), name("web"), package.copy())
    var error = _unstopped()
    supervisor.end(WatchEnd.failed(error.copy()))
    var want = List[String]()
    want.append(alert_line(String(ALERT_UNSTOPPABLE), "service=web: " + String(error)))
    assert_equal(lines(log), want)
    var held = _held(locks, Holder.uninstall())
    assert_true(Bool(held), "locked")
    assert_true(held.value().holder == Holder.of_package(package), "as its package")
    assert_true(held.value().stuck, "stuck")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
