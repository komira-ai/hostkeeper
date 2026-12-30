# =============================================================================
# test_apt_orders.mojo -- the daemon's orders for an `apt` service that end early, differently or again: an install that cannot
# activate, an installer that is not the service's, an entry that is not the one sealed, a resend, the sealed executable of an apt
# version and the prune after an apt update (packages-repositories.md section 4).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/apt_orders.rs, nine of its ten tests:
# a_first_install_whose_package_script_fails_is_purged_and_leaves_nothing,
# an_install_that_finds_the_package_manager_busy_is_deferred_and_leaves_nothing,
# an_install_whose_hold_finds_the_lock_held_for_a_while_waits_and_succeeds,
# a_first_install_whose_rollback_never_gets_the_lock_is_deferred_not_halted,
# a_service_keeps_its_installer_and_an_order_without_an_entry_is_invalid,
# a_version_on_the_host_ordered_for_another_entry_is_target_changed, a_resend_of_an_apt_order_is_answered_from_its_record,
# the_sealed_digest_of_an_apt_version_is_that_of_its_program_in_the_tree and
# updates_of_an_apt_service_prune_all_but_current_and_previous.
#
# Not ported: a_dpkg_query_that_cannot_run_gives_no_drift_and_a_log_line. Its subject is the heartbeat's observer of the
# coordinator link (`DaemonObserver::observe` of link_adapters.rs and the `Drift` the link reports), which is step H18's; the
# daemon here has the drift query (`Repository.drift`) but not the adapter that logs "the installed version could not be read
# for its drift" and gives `None`.
#
# Every test runs on the apt host of the harness (`StdApt`); the order builders and `failed_before` / `deferred` are
# testing_apt_b's. A fault of the fake is its setter (`set_script_fails_for`, `set_busy`). "Seconds" of a lock wait are those of
# the daemon's TestClock, never of the wall clock.
# =============================================================================

from crypto import sha256
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.observer import SealedExe
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.target import TARGET_FILE, read as read_target, to_json
from hostkeeper_daemon.testing_apt import APT_SERVICE, PROGRAM, StdApt, held, labels_since, linked, open_up, package, recorded
from hostkeeper_daemon.testing_apt_b import deferred, exists, failed_before, install_of, is_dir, rollback_of, same_inst, update_of
from hostkeeper_daemon.testing_assert import alerting, lines, succeeded
from hostkeeper_daemon.testing_orders import d, own_version, update_order
from hostkeeper_daemon.testing_prune import TestPrune
from hostkeeper_hook import Class, Verdict, VerdictKind
from hostkeeper_observe.limits import same_digest
from hostkeeper_steps._sys import chmod, join, read_file, unlink, write_private


def _has(items: List[String], item: String) -> Bool:
    for i in range(len(items)):
        if items[i] == item:
            return True
    return False


def _count(items: List[String], item: String) -> Int:
    var n = 0
    for i in range(len(items)):
        if items[i] == item:
            n += 1
    return n


# Proves a first install whose package fails in a maintainer script is rolled back by purging it: nothing is installed afterwards,
# `current` is not made, `placed.json` holds no record, and the verdict is `Failed`, `release`, `dpkg_error`. Catches a first
# install whose failed `activate` leaves the package installed, or `current` naming a version that does not run.
def test_a_first_install_whose_package_script_fails_is_purged_and_leaves_nothing() raises:
    var apt = StdApt.new("apt-first-install-fails")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    apt.host.set_script_fails_for("1.0.0-1")
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), failed_before(Class.RELEASE, "dpkg_error"))
    assert_true(not Bool(apt.host.installed(APT_SERVICE)))
    assert_true(not Bool(linked(apt, "current")))
    assert_true(not Bool(recorded(daemon)))
    assert_true(_has(apt.host.labels(), "dpkg --purge"))


# Proves an install that finds the package manager's lock held, for as long as the installer waits, ends `Deferred` with the reason
# `package_manager_busy` (to be ordered again) and leaves nothing installed. Catches a busy package manager reported as a failure
# of the release, or a first install that leaves a half-made version current.
def test_an_install_that_finds_the_package_manager_busy_is_deferred_and_leaves_nothing() raises:
    var apt = StdApt.new("apt-install-busy")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    apt.host.set_busy("install", 1000)
    var reply = daemon.order(install_of("1.0.0", "1.0.0-1", one, 1))
    assert_true(reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.DEFERRED, "not a deferred order: " + String(reply))
    assert_true(not reply.resent, String(reply))
    assert_true(Bool(reply.reason) and reply.reason.value() == "package_manager_busy", String(reply))
    assert_true(not Bool(apt.host.installed(APT_SERVICE)))
    assert_true(not Bool(linked(apt, "current")))
    assert_true(not Bool(recorded(daemon)))


# Proves an install whose hold finds the host's package manager locked (an unattended upgrade) for five tries waits for it on the
# daemon's clock and succeeds: the package is installed and held, and the wait is said in the log once, at its start, as a
# `lock_wait` warning naming the service, apt-mark, the seconds waited and the bound the ports carry, and the holder. Catches an
# install that fails at a lock another process holds for seconds, or a wait the operator cannot see.
def test_an_install_whose_hold_finds_the_lock_held_for_a_while_waits_and_succeeds() raises:
    var apt = StdApt.new("apt-install-lock-released")
    var pair = alerting(apt.daemon_waiting(20))
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var one = apt.publish(package("1.0.0-1"))
    apt.host.set_busy("hold", 5)
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("1.0.0-1")))
    var waits = List[String]()
    var logged = lines(log)
    for i in range(len(logged)):
        if "alert=lock_wait" in logged[i]:
            waits.append(logged[i])
    var want = List[String]()
    want.append(
        "hostkeeper daemon: level=warn alert=lock_wait service="
        + String(APT_SERVICE)
        + " tool=apt-mark waited_secs=0 bound_secs=20: apt-mark: E: Unable to acquire the dpkg frontend lock"
        " (/var/lib/dpkg/lock-frontend), is another process using it?"
    )
    assert_equal(waits, want)
    assert_equal(len(apt.host.calls_of("apt-mark hold")), 6)


# Proves a first install that never gets the package manager's lock, neither for its install nor for the purge of its rollback (an
# unattended upgrade that outlasts every wait), ends `Deferred` with the reason `package_manager_busy`, to be ordered again on this
# host, and not in a `halt`, which would stop the service on every host: the rollback is run again until its window (the
# manifest's `timeout_secs.rollback`, 60 seconds) has passed, each purge waiting the whole bound, and then the update is over.
# Catches a host's busy package manager halting a service farm-wide.
def test_a_first_install_whose_rollback_never_gets_the_lock_is_deferred_not_halted() raises:
    var apt = StdApt.new("apt-install-lock-held")
    var daemon = apt.daemon_waiting(10)
    var one = apt.publish(package("1.0.0-1"))
    apt.host.set_busy("install", UInt32(4294967295))
    apt.host.set_busy("purge", UInt32(4294967295))
    var reply = daemon.order(install_of("1.0.0", "1.0.0-1", one, 1))
    assert_equal(reply, deferred("package_manager_busy"))
    assert_true(not Bool(apt.host.installed(APT_SERVICE)))
    assert_true(not Bool(linked(apt, "current")))
    # Two rollbacks, each purge tried every two seconds for ten: the first defers, waits the whole 60 seconds of its window, and
    # the second defers 70 seconds after the first, past it.
    assert_equal(len(apt.host.calls_of("dpkg --purge")), 2 * 6)


# Proves a service keeps the installer it was installed with: a service whose running version was staged for another installer
# than its entry's ends `Failed`, `release`, `installer_changed`, with no tool run and the installed package untouched; a version
# with no `target.json` at all (one an earlier daemon staged) is `release_unreadable`; and an order with no entry is
# `order_invalid` before any of it. Catches an update that replaces a service's version directory beside a package of another
# installer, and the move from archives, which this daemon no longer accepts.
def test_a_service_keeps_its_installer_and_an_order_without_an_entry_is_invalid() raises:
    var apt = StdApt.new("apt-installer-kept")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    var two = apt.publish(package("2.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    var calls = len(apt.host.calls())
    var none = daemon.order(update_order(APT_SERVICE, "2.0.0", d(), 2))
    var none_refusal = none.refusal()
    assert_true(Bool(none_refusal) and none_refusal.value() == Refusal.ORDER_INVALID, String(none))

    # The running version was staged for another installer.
    open_up(apt.version_dir("1.0.0"))
    var target_json = join(apt.version_dir("1.0.0"), TARGET_FILE)
    var found = read_target(apt.version_dir("1.0.0"))
    assert_true(Bool(found), "a target.json")
    var entry = found.value().copy()
    chmod(target_json, 0o644)
    var staged_for_apt = read_file(target_json)
    entry.installer = "macos-pkg"
    write_private(target_json, to_json(entry).as_bytes())
    assert_equal(daemon.order(update_of("2.0.0", "2.0.0-1", two, 3)), failed_before(Class.RELEASE, "installer_changed"))
    assert_equal(labels_since(apt, calls), List[String]())
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("1.0.0-1")))
    assert_equal(linked(apt, "current"), Optional[String]("1.0.0"))

    # No `target.json`: not a version this daemon can tell the installer of.
    unlink(target_json)
    var reply = daemon.order(update_of("2.0.0", "2.0.0-1", two, 4))
    var refusal = reply.refusal()
    assert_true(Bool(refusal) and refusal.value() == Refusal.RELEASE_UNREADABLE, String(reply))
    assert_equal(labels_since(apt, calls), List[String]())
    write_private(target_json, Span(staged_for_apt))
    _ = apt.rig.state  # the host's directory goes with its last use: keep it until here


# Proves a version already on the host is the sealed one only for the entry it was staged for: ordered again with another
# `package_version`, it ends `Failed`, `release`, `target_changed`, runs no tool, and changes neither the installed package,
# `current` nor the record. Catches a sealed version that is activated for an entry other than its `target.json`.
def test_a_version_on_the_host_ordered_for_another_entry_is_target_changed() raises:
    var apt = StdApt.new("apt-target-changed")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    var two = apt.publish(package("2.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    assert_equal(daemon.order(update_of("2.0.0", "2.0.0-1", two, 2)), succeeded())
    var calls = len(apt.host.calls())
    var again = rollback_of("1.0.0", "1.0.1-1", one, 3)
    assert_equal(daemon.order(again), failed_before(Class.RELEASE, "target_changed"))
    assert_equal(labels_since(apt, calls), List[String]())
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("2.0.0-1")))
    assert_equal(linked(apt, "current"), Optional[String]("2.0.0"))
    var entry = recorded(daemon)
    assert_true(Bool(entry) and entry.value().version == Optional[String]("2.0.0-1"))
    _ = apt.rig.state  # the host's directory goes with its last use: keep it until here


# Proves a resend of an apt order is answered from its record: the same order and try after it ended `Succeeded` gives the same
# verdict with `resent: true` and runs no tool; a resend of a failed order is answered the same way. Catches a resend that stages
# or installs the version again.
def test_a_resend_of_an_apt_order_is_answered_from_its_record() raises:
    var apt = StdApt.new("apt-resend")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    var order = install_of("1.0.0", "1.0.0-1", one, 1)
    assert_equal(daemon.order(order.copy()), succeeded())
    var calls = len(apt.host.calls())
    var reply = daemon.order(order^)
    assert_true(reply.kind == Reply.FINISHED, "not an answer: " + String(reply))
    assert_true(reply.resent)
    assert_true(reply.verdict == Verdict.succeeded(False), String(reply))
    assert_true(not Bool(reply.reason))
    assert_equal(labels_since(apt, calls), List[String]())
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("1.0.0-1")))


# Proves the executable the observer confirms an apt version by is the program the package installs: the digest of an apt version
# is the SHA-256 of `tree/usr/bin/web`, found through the `ExecStart=` of its unit file in the extracted tree; a version with no
# seal, and one the service does not have, have none. Catches an apt version whose running executable is never matched, or
# matched against the wrong file of the tree.
def test_the_sealed_digest_of_an_apt_version_is_that_of_its_program_in_the_tree() raises:
    var apt = StdApt.new("apt-sealed-exe")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    var program = read_file(join(join(apt.version_dir("1.0.0"), "tree"), PROGRAM))
    var want = sha256(Span(program))
    var exe = SealedExe(apt.rig.packages_dir, own_version())
    var got = exe.digest(APT_SERVICE, "1.0.0")
    assert_true(Bool(got) and same_digest(got.value(), want))
    assert_true(not Bool(exe.digest(APT_SERVICE, "9.9.9")))
    _ = apt.rig.state  # the host's directory goes with its last use: keep it until here


# Proves an apt update that succeeds prunes the old version directories like any: after three updates, keeping no newest others
# (`--keep-versions 0`), only `current` and `previous` are left, and nothing is asked of the package manager for the versions
# deleted. Catches version directories of an apt service that pile up, or a prune that purges or reinstalls a package for a
# version it deletes.
def test_updates_of_an_apt_service_prune_all_but_current_and_previous() raises:
    var apt = StdApt.new("apt-prune")
    var ports = apt.ports()
    ports.prune = TestPrune.layout()
    var daemon = apt.rig.daemon_with(ports^).keeping_versions(0)
    var pins = List[String]()
    for version in ["1.0.0-1", "2.0.0-1", "3.0.0-1"]:
        pins.append(apt.publish(package(String(version))))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", pins[0], 1)), succeeded())
    assert_equal(daemon.order(update_of("2.0.0", "2.0.0-1", pins[1], 2)), succeeded())
    assert_true(is_dir(apt.version_dir("1.0.0")), "kept as previous")
    var before = len(apt.host.calls())
    # The order of 3.0.0 prunes 1.0.0.
    open_up(join(apt.rig.packages_dir, APT_SERVICE))
    assert_equal(daemon.order(update_of("3.0.0", "3.0.0-1", pins[2], 3)), succeeded())
    assert_false(exists(apt.version_dir("1.0.0")), "1.0.0 is pruned")
    assert_false(exists(join(join(apt.rig.packages_dir, APT_SERVICE), "1.0.0.seal")))
    assert_equal(linked(apt, "current"), Optional[String]("3.0.0"))
    assert_equal(linked(apt, "previous"), Optional[String]("2.0.0"))
    var after = labels_since(apt, before)
    assert_false(_has(after, "dpkg --purge"), "no purge for a pruned version")
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("3.0.0-1")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
