# =============================================================================
# test_apt_uninstall.mojo -- the uninstall of an `apt` service: step 5 purges the package within the version's `remove_secs`, a
# hookless service needs no `[hook.timeout_secs] uninstall`, and a purge that does not complete keeps the tombstone so a later
# `uninstall` order finishes the work.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/apt_uninstall.rs, all three of its tests:
# a_purge_refused_by_a_dependent_package_keeps_the_tombstone_until_a_later_uninstall,
# a_purge_whose_lock_stays_held_is_deferred_after_the_daemons_lock_wait and
# an_uninstall_of_a_tree_that_is_not_its_seal_is_refused_before_anything_changes.
# Not ported: none.
#
# Deviations from the Rust, none of them a weaker assertion:
#   * The faults the Rust sets in a closure of `host.edit` are the fake's named setters: `set_purge_refused(on)`, and
#     `set_busy("purge", n)` (`set_busy("purge", 0)` for the Rust `busy.clear()`).
#   * The changed program of the last test is written by `write_private` (a temporary file renamed over the program, then its mode
#     set to 0755 again), where the Rust writes the file in place: the text and the mode are the Rust's.
#   * The Rust `seen::{install_of, failed, ...}` are `testing_assert` and the private `_install_of` here.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Class, Phase, Verdict, VerdictKind
from hostkeeper_proto.agent import Order
from hostkeeper_proto.release import InstallerBounds, Manifest
from hostkeeper_steps._sys import chmod, join, write_private

from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_apt import (
    APT_SERVICE,
    PROGRAM,
    StdApt,
    apt_entry,
    held,
    linked,
    open_up,
    package,
    recorded,
)
from hostkeeper_daemon.testing_assert import succeeded
from hostkeeper_daemon.testing_orders import install_order, uninstall_order, with_entry

comptime SERVICE = APT_SERVICE


def _install_of(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    """The order to install `version` from `package_version`, pinned to `pin`."""
    return with_entry(install_order(SERVICE, version, pin, order_try), apt_entry(package_version, pin))


def _failed(class_: Class, reason: String) -> Reply:
    """A reply that ran to `Failed` before the commit point, blamed on `class_`, with `reason`."""
    return Reply.finished(Verdict.failed(Phase.BEFORE_COMMIT, class_), Optional[String](reason), False)


def _is_held(apt: StdApt, version: String) -> Bool:
    """Whether the fake has the package installed and held at `version`."""
    var found = apt.host.installed(SERVICE)
    return Bool(found) and found.value() == held(version).value()


def _tombstoned[P: DaemonPorts](daemon: Daemon[P]) raises -> Bool:
    """Whether `placed.json` holds the tombstone of the service."""
    var record = daemon.ctx.placer().store().load()
    return Bool(record.tombstone(SERVICE))


# Proves a purge refused because another package depends on the service's package is the uninstall's `Failed` verdict,
# `environment`, `dependency_changes`; the package stays installed, the tombstone stays, `current` and the record stay, and a later
# `uninstall` order, once the dependent is gone, completes the uninstall and leaves nothing.
#
# Catches: an uninstall that drops the record or the version directories of a package that is still installed, or one that cannot
# be completed after a refused purge.
def test_a_purge_refused_by_a_dependent_package_keeps_the_tombstone_until_a_later_uninstall() raises:
    var apt = StdApt.new("apt-uninstall-dependent")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    assert_equal(daemon.order(_install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    apt.host.set_purge_refused(True)
    assert_equal(daemon.order(uninstall_order(SERVICE, 2)), _failed(Class.ENVIRONMENT, "dependency_changes"))
    assert_true(Bool(apt.host.installed(SERVICE)), "still installed")
    assert_true(_tombstoned(daemon))
    assert_equal(linked(apt, "current"), Optional[String]("1.0.0"))
    assert_true(Bool(recorded(daemon)))

    apt.host.set_purge_refused(False)
    open_up(join(apt.rig.packages_dir, SERVICE))
    assert_equal(daemon.order(uninstall_order(SERVICE, 3)), succeeded())
    assert_true(not Bool(apt.host.installed(SERVICE)))
    assert_true(not _tombstoned(daemon))
    assert_true(not Bool(recorded(daemon)))
    assert_true(not apt.rig.there("/packages/" + SERVICE))


# Proves a purge whose package manager lock stays held is tried for as long as `--package-lock-wait-secs` says, not the version's
# `remove_secs`, which bounds each run (a 20 second wait with a 10 second `remove_secs`: 11 tries, waiting on the daemon's clock
# between them), and then ends the uninstall `Deferred`, `package_manager_busy`, with the tombstone and the package kept; once the
# lock is free a later `uninstall` order completes it.
#
# Catches: an uninstall that waits a bound other than the daemon's, gives up as a failure, or forgets the half-done uninstall.
def test_a_purge_whose_lock_stays_held_is_deferred_after_the_daemons_lock_wait() raises:
    var apt = StdApt.new("apt-uninstall-busy")
    var daemon = apt.daemon_waiting(20)
    var one = apt.publish(package("1.0.0-1"))
    var bounded = apt_entry("1.0.0-1", one)
    var made = bounded.manifest.take()
    var bounds = made.installer_bounds.take()
    bounds.remove_secs = 10
    made.installer_bounds = Optional[InstallerBounds](bounds^)
    bounded.manifest = Optional[Manifest](made^)
    assert_equal(daemon.order(with_entry(install_order(SERVICE, "1.0.0", one, 1), bounded)), succeeded())
    apt.host.set_busy("purge", 1000)
    var reply = daemon.order(uninstall_order(SERVICE, 2))
    assert_true(
        reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.DEFERRED and not reply.resent,
        "not deferred: " + String(reply),
    )
    assert_equal(reply.reason, Optional[String]("package_manager_busy"))
    assert_equal(len(apt.host.calls_of("dpkg --purge")), 11)
    assert_true(_is_held(apt, "1.0.0-1"))
    assert_true(_tombstoned(daemon))

    apt.host.set_busy("purge", 0)
    open_up(join(apt.rig.packages_dir, SERVICE))
    assert_equal(daemon.order(uninstall_order(SERVICE, 3)), succeeded())
    assert_true(not Bool(apt.host.installed(SERVICE)))
    assert_true(not _tombstoned(daemon))


# Proves an uninstall of a hookless apt service checks the tree of `current` against its seal before it changes anything: a program
# of the extracted tree changed after the seal is refused `release_unreadable`, and no tombstone is written, no package purged and
# nothing removed.
#
# Catches: an uninstall that runs from a version directory that is not the one verified.
def test_an_uninstall_of_a_tree_that_is_not_its_seal_is_refused_before_anything_changes() raises:
    var apt = StdApt.new("apt-uninstall-tree")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    assert_equal(daemon.order(_install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    open_up(join(apt.rig.packages_dir, SERVICE))
    var program = join(join(apt.version_dir("1.0.0"), "tree"), String(PROGRAM))
    chmod(program, 0o755)
    write_private(program, "#!/bin/sh\necho changed\n".as_bytes())
    chmod(program, 0o755)
    var reply = daemon.order(uninstall_order(SERVICE, 2))
    assert_true(reply.refusal() == Optional[Refusal](Refusal.RELEASE_UNREADABLE), String(reply))
    assert_true(not _tombstoned(daemon))
    assert_equal(len(apt.host.calls_of("dpkg --purge")), 0)
    assert_true(_is_held(apt, "1.0.0-1"))
    assert_equal(linked(apt, "current"), Optional[String]("1.0.0"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
