# =============================================================================
# test_apt_damaged.mojo -- an `apt` service whose sealed version directory was damaged on the host: a tree that is not its seal, a
# `target.json` that does not read, one that is gone.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/apt_damaged.rs, all four of its tests:
# a_sealed_version_whose_tree_changed_is_not_activated_by_an_update_or_a_force,
# an_update_of_a_service_whose_target_json_does_not_read_is_release_unreadable,
# a_resumed_uninstall_whose_target_json_does_not_read_is_interrupted and
# a_resumed_uninstall_without_target_json_purges_by_the_recorded_installer. None is left out.
#
# Every test runs on the apt host of the harness (`StdApt`: the repository installer's fake of apt and dpkg answers the tool runs
# of the daemon's launcher); the shared builders are testing_apt_b's. A fault of the fake is its setter (`set_script_fails_for`,
# `set_purge_refused`, `set_busy`), and `damage` overwrites a file of the sealed version as the Rust function of that name.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.target import TARGET_FILE
from hostkeeper_daemon.testing_apt import APT_SERVICE, PROGRAM, StdApt, apt_entry, held, linked, labels_since, open_up, package
from hostkeeper_daemon.testing_apt_b import damage, exists, failed_before, force_of, install_of, same_inst, update_of
from hostkeeper_daemon.testing_assert import succeeded
from hostkeeper_daemon.testing_orders import uninstall_order
from hostkeeper_hook import Class
from hostkeeper_steps._sys import join, unlink


# Proves a version on the host whose tree is no longer the one its seal names is not used: the update that orders it again is
# refused with the unpack's refusal, nothing is installed or run, and a `force` of it ends `Failed` before the commit,
# `environment`, with the refusal's token. Catches a damaged version directory activated as the sealed one, or a force that
# reports a refusal of its stage as a success or a refusal.
def test_a_sealed_version_whose_tree_changed_is_not_activated_by_an_update_or_a_force() raises:
    var apt = StdApt.new("apt-tree-changed")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    var two = apt.publish(package("2.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    apt.host.set_script_fails_for("2.0.0-1")
    assert_equal(daemon.order(update_of("2.0.0", "2.0.0-1", two, 2)), failed_before(Class.RELEASE, "dpkg_error"))
    # The fake has no way to clear the fault; a version no package has is none that fails.
    apt.host.set_script_fails_for("none")
    damage(apt, "2.0.0", "tree/" + PROGRAM, "#!/bin/sh\necho other\n")
    var calls = len(apt.host.calls())
    var reply = daemon.order(update_of("2.0.0", "2.0.0-1", two, 3))
    var refusal = reply.refusal()
    assert_true(Bool(refusal), String(reply))
    var forced = daemon.order(force_of("2.0.0", "2.0.0-1", two, 4, 0))
    assert_equal(forced, failed_before(Class.ENVIRONMENT, refusal.value().token()))
    assert_equal(labels_since(apt, calls), List[String]())
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("1.0.0-1")))
    assert_equal(linked(apt, "current"), Optional[String]("1.0.0"))


# Proves the installer a service runs is read from the `target.json` of `current`, and a `target.json` that does not read stops
# the order before anything is fetched or run: an update is refused `release_unreadable`. Catches an update of a service whose
# installer is unknown, treated as an archive service.
def test_an_update_of_a_service_whose_target_json_does_not_read_is_release_unreadable() raises:
    var apt = StdApt.new("apt-target-unreadable")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    var two = apt.publish(package("2.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    damage(apt, "1.0.0", TARGET_FILE, "{")
    var calls = len(apt.host.calls())
    var reply = daemon.order(update_of("2.0.0", "2.0.0-1", two, 2))
    var refusal = reply.refusal()
    assert_true(Bool(refusal) and refusal.value() == Refusal.RELEASE_UNREADABLE, String(reply))
    assert_equal(labels_since(apt, calls), List[String]())


# Proves an uninstall resumed from its tombstone reads the entry from the `target.json` of `current` and does not go on when it
# cannot: a `target.json` that does not read interrupts the uninstall with `link_failed`, the package stays installed and the
# tombstone stays. Catches an uninstall resumed on a damaged version that purges with the wrong bound or installer.
def test_a_resumed_uninstall_whose_target_json_does_not_read_is_interrupted() raises:
    var apt = StdApt.new("apt-resume-unreadable")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    apt.host.set_purge_refused(True)
    var first = daemon.order(uninstall_order(APT_SERVICE, 2))
    assert_equal(first, failed_before(Class.ENVIRONMENT, "dependency_changes"))
    apt.host.set_purge_refused(False)
    damage(apt, "1.0.0", TARGET_FILE, "{")
    var reply = daemon.order(uninstall_order(APT_SERVICE, 3))
    assert_true(reply.kind == Reply.INTERRUPTED, "not interrupted: " + String(reply))
    assert_true(reply.cause == Refusal.LINK_FAILED, String(reply))
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("1.0.0-1")))


# Proves an uninstall resumed with the `target.json` of `current` gone still purges the package, by the installer the record
# names, waiting for a held lock as long as `--package-lock-wait-secs` says (10 seconds: 6 tries), and removes the service.
# Catches a resumed uninstall that cannot finish because the entry it was staged for is gone.
def test_a_resumed_uninstall_without_target_json_purges_by_the_recorded_installer() raises:
    var apt = StdApt.new("apt-resume-no-target")
    var daemon = apt.daemon_waiting(10)
    var one = apt.publish(package("1.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    apt.host.set_purge_refused(True)
    assert_equal(
        daemon.order(uninstall_order(APT_SERVICE, 2)), failed_before(Class.ENVIRONMENT, "dependency_changes")
    )
    apt.host.set_purge_refused(False)
    apt.host.set_busy("purge", 1000)
    open_up(join(apt.rig.packages_dir, APT_SERVICE))
    unlink(join(apt.version_dir("1.0.0"), TARGET_FILE))
    var before = len(apt.host.calls_of("dpkg --purge"))
    var reply = daemon.order(uninstall_order(APT_SERVICE, 3))
    assert_true(
        reply.kind == Reply.FINISHED and Bool(reply.reason) and reply.reason.value() == "package_manager_busy",
        String(reply),
    )
    assert_equal(len(apt.host.calls_of("dpkg --purge")) - before, 6)
    apt.host.set_busy("purge", 0)
    assert_equal(daemon.order(uninstall_order(APT_SERVICE, 4)), succeeded())
    assert_true(not Bool(apt.host.installed(APT_SERVICE)))
    assert_false(exists(join(apt.rig.packages_dir, APT_SERVICE)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
