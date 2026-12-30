# =============================================================================
# test_prune_nothing_and_lock_point.mojo -- the prune that deletes nothing (a host-local `hostkeeper activate` keeps every version)
# and the force lock point of the host, where nothing happens.
# =============================================================================
#
# The port of `LayoutPrune::nothing` (the host-local verbs' `Prune` of crates/hostkeeper-daemon/src/local.rs) and of `NoLockPoint`
# (the `ForceLockPoint` of the host) of crates/hostkeeper-daemon/src/prune.rs. The Rust tests of the prune (ported in
# test_prune_a.mojo, test_prune_b.mojo and test_prune_keep.mojo) run the prune of the layout and the test doubles; the two ports of
# a host that does nothing are called here on their own.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import Version
from hostkeeper_steps._sys import list_names, mkdir_p, write_private
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.prune import Protected, PruneReport

from hostkeeper_daemon.locks import Package, ServiceLocks
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.prune import ForceLockPoint, LayoutPrune, NoLockPoint
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_orders import d
from hostkeeper_daemon_health.testing_scratch import Scratch


def _after_switch[F: ForceLockPoint](point: F):
    """What a force does between its switch of `current` and its prune."""
    point.after_switch_before_prune()


# Proves the prune that deletes nothing keeps every version and reports an empty prune: three versions of a package directory, none
# protected and none kept as the newest, are all there after it, with their seals, and the report is the empty one. Catches a
# host-local `activate` that prunes the versions the operator did not ask to lose.
def test_the_prune_that_deletes_nothing_keeps_every_version() raises:
    var scratch = Scratch.new("prune-nothing")
    var dir = scratch.join("web")
    var versions: List[String] = ["1.0.0", "2.0.0", "3.0.0"]
    for i in range(len(versions)):
        mkdir_p(dir + "/" + versions[i])
        write_private(dir + "/" + versions[i] + "/file", "x".as_bytes())
        write_private(dir + "/" + versions[i] + ".seal", "{}".as_bytes())
    var before = list_names(dir)
    var guard = ServiceLocks().take(
        name("web"), Package(HookedVerb.FORCE_ROLLBACK, Version.parse("3.0.0"), PackageDigest.new(d()).value().copy())
    )
    var report = LayoutPrune.nothing().prune(Layout.package(dir), Protected(), guard)
    guard^.release()
    assert_true(report == PruneReport())
    assert_equal(len(report.deleted), 0)
    assert_equal(list_names(dir), before)
    assert_equal(len(before), 6)
    _ = scratch^


# Proves the force lock point of the host does nothing: a directory beside the call is as it was after it, and a generic caller
# that takes any `ForceLockPoint` can be given it. Catches a point that acts where a test would interleave another order.
def test_the_force_lock_point_of_the_host_does_nothing() raises:
    var scratch = Scratch.new("prune-lock-point")
    write_private(scratch.join("kept"), "x".as_bytes())
    var before = list_names(scratch.path)
    _after_switch(NoLockPoint())
    NoLockPoint().after_switch_before_prune()
    assert_equal(list_names(scratch.path), before)
    assert_false(len(before) == 0)
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
