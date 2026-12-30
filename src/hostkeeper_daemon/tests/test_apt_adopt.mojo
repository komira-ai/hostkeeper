# =============================================================================
# test_apt_adopt.mojo -- an `install` order for a package the host's package manager already has (packages-lifecycle.md section
# 6.1, "A package that is already installed is adopted"): the package was installed by hand and `placed.json` knows nothing of it, so
# the coordinator orders a first install. The daemon adopts it and handles the order as an update from the installed version, so a
# failed update puts that version back and hostkeeper never purges a package it did not install.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/apt_adopt.rs, all thirteen of its tests:
# an_install_of_a_package_installed_by_hand_is_an_update_from_it,
# a_failed_install_of_a_package_installed_by_hand_restores_it_and_purges_nothing, an_install_of_the_installed_version_adopts_it,
# a_deferred_install_of_the_installed_version_keeps_the_package, an_install_of_an_absent_package_is_still_a_first_install,
# a_half_installed_package_is_not_adopted, an_installed_version_the_repository_lacks_ends_the_order_and_touches_nothing,
# an_installed_version_that_is_no_service_version_ends_the_order, a_package_the_record_names_is_not_adopted,
# a_failed_read_of_the_record_ends_the_order_and_leaves_the_package_alone,
# an_adoption_that_stopped_before_current_is_done_again,
# a_package_manager_that_cannot_be_asked_ends_the_order_and_touches_nothing and
# an_adopted_install_killed_after_any_write_of_its_record_is_resumed_as_an_update. None is left out.
#
# Every test runs on the apt host of the harness (`StdApt`). A fault of the fake is its setter (`set_script_fails_for`, `set_busy`)
# or its `answer`; a daemon whose host files fail is the rig's ports with the `FaultFs` of the placement replaced
# (`_daemon_failing_read`, `_daemon_failing_write`); the crash of the last test is a `CrashGate.across` shared by every store, whose
# `before_writes` is the Rust `count`. Of the Rust `daemon_on`, the `alerting` wrapper (the alerts are read by no test here) is left
# out. The number of the read or write that fails is the Rust's, counted as `FaultFs` counts (reads, writes of the placement).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, VerdictKind
from hostkeeper_install.fakes_apt import Answer, out
from hostkeeper_placed.fakes import FaultFs
from hostkeeper_placed.store import InstalledEntry
from hostkeeper_steps.record import CrashPoint
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.target import read as read_target
from hostkeeper_daemon.testing_apt import (
    APT_SERVICE,
    REPO,
    StdApt,
    TestDaemon,
    held,
    labels_since,
    linked,
    package,
    recorded,
)
from hostkeeper_daemon.testing_apt_a import (
    deferred,
    failed_before,
    install_of,
    purges,
    recorded_version,
    same_inst,
)
from hostkeeper_daemon.testing_assert import succeeded

comptime BY_HAND = "1.0.0-1"
"""The version of the package installed by hand."""
comptime ORDERED = "2.0.0-1"
"""The version the order installs."""


def _is_succeeded(reply: Reply) -> Bool:
    """Whether `reply` is a finished order whose verdict is `Succeeded`, whatever its promotion."""
    return reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.SUCCEEDED


def _by_hand_unheld(apt: StdApt) -> Bool:
    """Whether the package is installed at `BY_HAND` and not held."""
    var found = apt.host.installed(APT_SERVICE)
    return Bool(found) and found.value().version == BY_HAND and not found.value().held


# Proves an `install` order for a package installed by hand is an update from that version: the order ends `Succeeded`, the ordered
# version is installed and held, `current` names it and `previous` the adopted version, whose directory is sealed with the entry of its
# package version, and `placed.json` records the package at the ordered version. Catches an install that treats a package already on
# the host as absent and leaves no version to go back to.
def test_an_install_of_a_package_installed_by_hand_is_an_update_from_it() raises:
    var apt = StdApt.new("adopt-install")
    var daemon = apt.daemon()
    _ = apt.publish(package(BY_HAND))
    var two = apt.publish(package(ORDERED))
    apt.host.set_installed(APT_SERVICE, BY_HAND, "i", False)
    assert_equal(daemon.order(install_of("2.0.0", ORDERED, two, 1)), succeeded())
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held(ORDERED)))
    assert_equal(linked(apt, "current"), Optional[String]("2.0.0"))
    assert_equal(linked(apt, "previous"), Optional[String](BY_HAND))
    var sealed = read_target(apt.version_dir(BY_HAND))
    assert_true(Bool(sealed), "a target.json")
    assert_equal(sealed.value().package_version, Optional[String](BY_HAND))
    assert_equal(recorded_version(daemon), Optional[String](ORDERED))
    assert_equal(purges(apt), 0)


# Proves an `install` order for a package installed by hand whose update fails restores the installed version and does not purge: the
# verdict is the update's, the package is installed and held at the version it had, `current` names it, `placed.json` records it, and no
# purge ran. Catches a rollback of a first install that purges a package hostkeeper did not install.
def test_a_failed_install_of_a_package_installed_by_hand_restores_it_and_purges_nothing() raises:
    var apt = StdApt.new("adopt-rollback")
    var daemon = apt.daemon()
    _ = apt.publish(package(BY_HAND))
    var two = apt.publish(package(ORDERED))
    apt.host.set_installed(APT_SERVICE, BY_HAND, "i", False)
    apt.host.set_script_fails_for(ORDERED)
    assert_equal(daemon.order(install_of("2.0.0", ORDERED, two, 1)), failed_before(Class.RELEASE, "dpkg_error"))
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held(BY_HAND)))
    assert_equal(linked(apt, "current"), Optional[String](BY_HAND))
    assert_equal(recorded_version(daemon), Optional[String](BY_HAND))
    assert_equal(purges(apt), 0)


# Proves an `install` order for the version that is installed adopts it: the order ends `Succeeded`, the package is held and recorded,
# `current` names the version and nothing is purged. Catches an install of the installed version that installs it again as if it were
# absent.
def test_an_install_of_the_installed_version_adopts_it() raises:
    var apt = StdApt.new("adopt-same")
    var daemon = apt.daemon()
    var one = apt.publish(package(BY_HAND))
    apt.host.set_installed(APT_SERVICE, BY_HAND, "i", False)
    assert_equal(daemon.order(install_of("1.0.0", BY_HAND, one, 1)), succeeded())
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held(BY_HAND)))
    assert_equal(linked(apt, "current"), Optional[String]("1.0.0"))
    assert_equal(recorded_version(daemon), Optional[String](BY_HAND))
    _ = apt.rig.state  # the host's directory goes with its last use: keep it until here


# Proves an `install` order for the version that is installed rolls back to that version and purges nothing: the package manager is busy
# for the order's install, the order ends `Deferred`, and the package is still installed and held, `current` names it and `placed.json`
# records it. Catches an install of the installed version that purges the package when its step fails.
def test_a_deferred_install_of_the_installed_version_keeps_the_package() raises:
    var apt = StdApt.new("adopt-same-busy")
    var daemon = apt.daemon()
    var one = apt.publish(package(BY_HAND))
    apt.host.set_installed(APT_SERVICE, BY_HAND, "i", False)
    apt.host.set_busy("install", 1)
    assert_equal(daemon.order(install_of("1.0.0", BY_HAND, one, 1)), deferred("package_manager_busy"))
    assert_equal(purges(apt), 0)
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held(BY_HAND)))
    assert_equal(linked(apt, "current"), Optional[String]("1.0.0"))
    assert_equal(recorded_version(daemon), Optional[String](BY_HAND))
    _ = apt.rig.state  # the host's directory goes with its last use: keep it until here


# Proves a package that is not installed is still a first install: it is installed, held and recorded with no `previous`, and a first
# install that fails is purged as it always was. Catches an adoption that takes an absent package for an installed one.
def test_an_install_of_an_absent_package_is_still_a_first_install() raises:
    var apt = StdApt.new("adopt-absent")
    var daemon = apt.daemon()
    var two = apt.publish(package(ORDERED))
    assert_equal(daemon.order(install_of("2.0.0", ORDERED, two, 1)), succeeded())
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held(ORDERED)))
    assert_false(Bool(linked(apt, "previous")))

    var failing = StdApt.new("adopt-absent-fails")
    var again = failing.daemon()
    var pin = failing.publish(package(ORDERED))
    failing.host.set_script_fails_for(ORDERED)
    assert_equal(again.order(install_of("2.0.0", ORDERED, pin, 1)), failed_before(Class.RELEASE, "dpkg_error"))
    assert_false(Bool(failing.host.installed(APT_SERVICE)))
    assert_equal(purges(failing), 1)


# Proves a package installed half-configured is not adopted: the order is a first install, so the install repairs it as it did before
# (`drift_repaired`, with no `previous`). Catches an adoption of a package whose installation did not finish.
def test_a_half_installed_package_is_not_adopted() raises:
    var apt = StdApt.new("adopt-incomplete")
    var daemon = apt.daemon()
    var two = apt.publish(package(ORDERED))
    apt.host.set_installed(APT_SERVICE, BY_HAND, "F", False)
    var reply = daemon.order(install_of("2.0.0", ORDERED, two, 1))
    assert_true(
        reply.kind == Reply.FINISHED and reply.reason == Optional[String]("drift_repaired"),
        String(reply),
    )
    assert_false(Bool(linked(apt, "previous")))


# Proves an installed version the repository does not list cannot be adopted: the order ends `Failed` with `not_in_repository`, the
# package is left installed and unheld, and nothing is recorded, linked or purged. Catches an adoption that installs over a package it
# cannot put back.
def test_an_installed_version_the_repository_lacks_ends_the_order_and_touches_nothing() raises:
    var apt = StdApt.new("adopt-unlisted")
    var daemon = apt.daemon()
    var two = apt.publish(package(ORDERED))
    apt.host.set_installed(APT_SERVICE, BY_HAND, "i", False)
    var from_ = len(apt.host.calls())
    assert_equal(daemon.order(install_of("2.0.0", ORDERED, two, 1)), deferred("not_in_repository"))
    assert_true(_by_hand_unheld(apt))
    assert_false(Bool(recorded(daemon)))
    assert_false(Bool(linked(apt, "current")))
    for label in labels_since(apt, from_):
        assert_false(label == "dpkg --purge" or label == "apt-get install", label)


# Proves an installed version that is no version name of a service (an epoch) cannot be adopted: the order ends `Failed` with
# `manifest_invalid` and the package is left alone. Catches an adoption that names a version directory after text the packages
# directory refuses.
def test_an_installed_version_that_is_no_service_version_ends_the_order() raises:
    var apt = StdApt.new("adopt-epoch")
    var daemon = apt.daemon()
    var two = apt.publish(package(ORDERED))
    apt.host.set_installed(APT_SERVICE, "1:1.0.0-1", "i", False)
    assert_equal(daemon.order(install_of("2.0.0", ORDERED, two, 1)), failed_before(Class.RELEASE, "manifest_invalid"))
    var found = apt.host.installed(APT_SERVICE)
    assert_true(Bool(found) and found.value().version == "1:1.0.0-1")
    assert_equal(purges(apt), 0)


# Proves a package `placed.json` records for the service is hostkeeper's own and is not adopted: the install is a first install, whose
# failed rollback purges it. Catches an adoption of a package an earlier try of the same install left behind, which hostkeeper must
# remove.
def test_a_package_the_record_names_is_not_adopted() raises:
    var apt = StdApt.new("adopt-recorded")
    var daemon = apt.daemon()
    var two = apt.publish(package(ORDERED))
    apt.host.set_installed(APT_SERVICE, BY_HAND, "i", False)
    var placer = daemon.ctx.placer()
    var lock = placer.lock()
    var record = placer.store().load()
    var entry = InstalledEntry.new("apt")
    entry.package = Optional[String](String(APT_SERVICE))
    entry.version = Optional[String](String(BY_HAND))
    entry.repository = Optional[String](String(REPO))
    record.put_installed(APT_SERVICE, entry^)
    placer.store().save(record, lock)
    _ = lock^
    apt.host.set_script_fails_for(ORDERED)
    assert_equal(daemon.order(install_of("2.0.0", ORDERED, two, 1)), failed_before(Class.RELEASE, "dpkg_error"))
    assert_false(Bool(apt.host.installed(APT_SERVICE)))
    assert_equal(purges(apt), 1)


def _daemon_failing_read(apt: StdApt, n: Int) raises -> TestDaemon:
    """A daemon on the rig whose reads of the host's files fail at the `n`-th, once."""
    var fs = FaultFs.new(apt.rig.dir.path, apt.rig.placed_log.log()).failing_read(UInt64(n), False)
    return _daemon_on(apt, fs^)


def _daemon_failing_write(apt: StdApt, n: Int) raises -> TestDaemon:
    """A daemon on the rig whose writes of the host's files fail from the `n`-th on."""
    return _daemon_on(apt, FaultFs.failing_at(apt.rig.dir.path, UInt64(n), apt.rig.placed_log.log()))


def _daemon_on(apt: StdApt, var fs: FaultFs) raises -> TestDaemon:
    var ports = apt.ports()
    ports.fs = fs^
    return apt.rig.daemon_with(ports^)


def _installed_by_hand(apt: StdApt) -> String:
    """An installed package, as a rig of an adoption has it: `BY_HAND` installed, both versions published; answers the pin of
    `ORDERED`."""
    _ = apt.publish(package(BY_HAND))
    var two = apt.publish(package(ORDERED))
    apt.host.set_installed(APT_SERVICE, BY_HAND, "i", False)
    return two


# Proves a read of `placed.json` that fails while the adoption looks for a record, and one that fails while it records the package, each
# end the order `Failed`, `environment`, `io_error` with the package left as it was (installed, not held, no record, no `current`).
# Catches an adoption that goes on, or purges, after the host's files failed.
def test_a_failed_read_of_the_record_ends_the_order_and_leaves_the_package_alone() raises:
    for read in range(3, 5):
        var apt = StdApt.new("adopt-read-" + String(read))
        var two = _installed_by_hand(apt)
        var daemon = _daemon_failing_read(apt, read)
        assert_equal(
            daemon.order(install_of("2.0.0", ORDERED, two, 1)),
            failed_before(Class.ENVIRONMENT, "io_error"),
            "read " + String(read),
        )
        assert_true(_by_hand_unheld(apt), "read " + String(read))
        assert_false(Bool(recorded(daemon)), "read " + String(read))
        assert_false(Bool(linked(apt, "current")), "read " + String(read))
        assert_equal(purges(apt), 0, "read " + String(read))


# Proves an adoption that stops after the package was recorded and before `current` was made (the link could not be written) is done
# again by the next order, which ends `Succeeded`: the record an adoption writes names no repository, so it is not a package hostkeeper
# installed, and the order replaces the adopted version as an update does. Catches an order retried after a crash that takes the
# adopted package for one hostkeeper installed, and purges it.
def test_an_adoption_that_stopped_before_current_is_done_again() raises:
    var apt = StdApt.new("adopt-link-fails")
    var two = _installed_by_hand(apt)
    var stopped = _daemon_failing_write(apt, 5)
    var reply = stopped.order(install_of("2.0.0", ORDERED, two, 1))
    assert_true(reply.kind == Reply.REFUSED and reply.refusal() == Optional[Refusal](Refusal.LINK_FAILED), String(reply))
    assert_false(Bool(linked(apt, "current")))
    var entry = recorded(stopped)
    assert_true(Bool(entry), "the adopted package is recorded")
    assert_equal(entry.value().version, Optional[String](BY_HAND))
    assert_equal(entry.value().repository, Optional[String](""))
    var daemon = apt.daemon()
    assert_equal(daemon.order(install_of("2.0.0", ORDERED, two, 1)), succeeded())
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held(ORDERED)))
    assert_equal(linked(apt, "previous"), Optional[String](BY_HAND))
    assert_equal(purges(apt), 0)


# Proves a package manager that cannot be asked ends the order and touches nothing: when the query of the adoption's check cannot run,
# and when the query that records the adoption finds the package gone (`dpkg_error`) or cannot run, the package is not held, recorded
# or linked. Catches an adoption that records a package the package manager no longer shows.
def test_a_package_manager_that_cannot_be_asked_ends_the_order_and_touches_nothing() raises:
    var names: List[String] = ["first-cannot-run", "second-cannot-run", "second-gone"]
    var skips: List[Int] = [0, 1, 1]
    for i in range(3):
        var label = names[i]
        var apt = StdApt.new("adopt-query-" + label)
        var two = _installed_by_hand(apt)
        var daemon = apt.daemon()
        if label == "second-gone":
            apt.host.answer(
                "dpkg-query", skips[i], Answer.output(out(1, "", "dpkg-query: no packages found matching web"))
            )
        else:
            apt.host.answer("dpkg-query", skips[i], Answer.error("no dpkg-query"))
        var reply = daemon.order(install_of("2.0.0", ORDERED, two, 1))
        if label == "second-gone":
            assert_equal(reply, failed_before(Class.RELEASE, "dpkg_error"), label)
        else:
            assert_true(reply.kind == Reply.FINISHED, label + ": " + String(reply))
        assert_false(Bool(recorded(daemon)), label)
        assert_false(Bool(linked(apt, "current")), label)
        assert_equal(purges(apt), 0, label)


# Proves an adopted install the daemon died in, after any write of its step record, is resumed by the order sent again and ends
# `Succeeded` as an update from the adopted version: the ordered version is installed and held, `previous` names the adopted version and
# nothing is purged. Catches a resumed adoption whose order has no previous release, which would purge the package if it then rolled
# back.
def test_an_adopted_install_killed_after_any_write_of_its_record_is_resumed_as_an_update() raises:
    var writes = 0
    var n = 1
    while True:
        var apt = StdApt.new("adopt-resume-" + String(n))
        var two = _installed_by_hand(apt)
        var gate = CrashGate.across(CrashPoint.after_write(UInt64(n)))
        var dying = apt.daemon().with_stores(StoreSeam.crashing(gate.copy()))
        var order = install_of("2.0.0", ORDERED, two, 1)
        var reply = dying.order(order)
        _ = dying^
        if Int(gate.before_writes()) < n:
            assert_true(_is_succeeded(reply), "after " + String(n) + " writes: " + String(reply))
            writes = n - 1
            break
        assert_true(reply.kind == Reply.INTERRUPTED, String(reply))
        var daemon = apt.daemon()
        var resumed = daemon.order(order)
        assert_true(_is_succeeded(resumed), "after write " + String(n) + ": " + String(resumed))
        assert_true(same_inst(apt.host.installed(APT_SERVICE), held(ORDERED)), "after write " + String(n))
        assert_equal(linked(apt, "current"), Optional[String]("2.0.0"))
        assert_equal(linked(apt, "previous"), Optional[String](BY_HAND))
        assert_equal(purges(apt), 0, "after write " + String(n))
        n += 1
    assert_true(writes >= 4, "the order wrote its record " + String(writes) + " times")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
