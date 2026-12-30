# =============================================================================
# test_halt_absent.mojo -- the step record of a halted install of a service that is absent: a halt holds the orders of a service
# until `clear_halt`, but an `install` of a service with no release installed has nothing left to protect, so the record's halt no
# longer refuses it (the incident of a first install whose rollback failed after the package was purged). A halt of a service that
# is installed, a resend of the halted order itself and every other verb still stay halted.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/halt_absent.rs, whole:
# an_install_of_an_absent_service_runs_over_the_halt_of_its_failed_install,
# a_resend_of_the_halted_install_is_answered_from_the_record, a_halt_of_an_installed_service_stays_for_every_order,
# a_halt_that_cannot_be_judged_or_cleared_stands, only_an_install_that_is_not_a_resend_runs_over_the_halt and
# a_halt_of_a_tombstoned_service_stays.
#
# Not ported: nothing.
#
# How the Rust seams read here:
#
#   * `FaultFs::new(...).failing_read(1, false)` is `farm.fault_fs().failing_read(1, False)` (the filesystem of the rig's scratch
#     directory and its placed log), and the daemon whose placement goes through it is `farm.daemon_on_fs(fs)`.
#   * The crash gate `|point| matches!(point, CrashPoint::AfterWrite(_))` is `CrashGate.across(CrashPoint.after_write(1))` through
#     `StoreSeam.crashing`: the first write the daemon makes to a step record (here the write that clears the halt) is durable and
#     the updater is dead from then on.
#   * `placed.uninstalling.insert(..)` is `PlacedRecord.put_tombstone`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step, VerdictKind

from hostkeeper_daemon.halt import HELD_HALT_FILE, HaltStore
from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import alerting, lines, name, succeeded
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_placed.store import Tombstone
from hostkeeper_steps._sys import lstat
from hostkeeper_steps.record import CrashPoint
from hostkeeper_steps.record_store import CrashGate


def _halted(reply: Reply) -> Bool:
    """Whether `reply` is a finished order whose verdict is a halt, whatever its reason."""
    return reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.HALT


def _halted_install(farm: StdHost) raises -> TestDaemon:
    """A first install of `web` 2.0 whose `prepare` exits 76: halted, with nothing installed."""
    _ = farm.publish("web", "2.0")
    _ = farm.publish("web", "2.1")
    var daemon = farm.daemon()
    farm.launcher.exits("web", Step.PREPARE, 76)
    var reply = daemon.order(farm.install("web", "2.0", 1))
    assert_true(_halted(reply), String(reply))
    return daemon^


def _refused_as(reply: Reply, refusal: Refusal) -> Bool:
    """Whether `reply` is refused (or interrupted) with the token `refusal`."""
    return reply.refusal() == Optional(refusal)


# Proves the next install of a service whose halted install left nothing installed is run, not refused `halted`: the install
# succeeds, the record then holds its success, the daemon says in its log, once, that it lifted the halt of the absent service, the
# held-halt file of that halt is removed, and an update of the installed service follows. Catches an absent service held halted by
# the record of its failed install until an operator's `clear_halt`, though the coordinator orders the install again, or the
# held-halt file of that halt left behind once it is lifted.
def test_an_install_of_an_absent_service_runs_over_the_halt_of_its_failed_install() raises:
    var farm = StdHost.new("halt-absent-install")
    var pair = alerting(_halted_install(farm))
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    HaltStore(farm.state).raise_to(name("web"), 4)
    assert_equal(daemon.order(farm.install("web", "2.0", 2)), succeeded())
    var held = daemon.order(farm.update("web", "2.1", 3))
    assert_equal(held, succeeded(), "installed, so not halted: " + String(held))
    var record = farm.record("web")
    assert_true(record.state.is_finished())
    var said = lines(log)
    assert_equal(len(said), 1, String(len(said)) + " lines")
    assert_true("alert=halt_forgotten service=web" in said[0], said[0])
    assert_false(Bool(lstat(farm.state + "/web/" + HELD_HALT_FILE)))


# Proves a resend of the halted install itself (the same package and try) is answered from the record with its halt, as every
# resend is, though the service is absent; an update of the absent service is not an install and stays refused `halted`. Catches a
# resend that runs the install again.
def test_a_resend_of_the_halted_install_is_answered_from_the_record() raises:
    var farm = StdHost.new("halt-absent-stays")
    var daemon = _halted_install(farm)
    var resent = daemon.order(farm.install("web", "2.0", 1))
    assert_true(_halted(resent) and resent.resent, String(resent))
    # An update of an absent service is not an install: it stays refused by the halt.
    var update = daemon.order(farm.update("web", "2.1", 2))
    assert_true(_refused_as(update, Refusal.HALTED), String(update))
    _ = farm^  # the host's scratch directory is removed with it: keep it past the last order


# Proves a halt of a service that is installed stays: an update and an install of another version are both refused `halted`,
# whatever the verb. Catches a halt of a running service that any install order lifts.
def test_a_halt_of_an_installed_service_stays_for_every_order() raises:
    var farm = StdHost.new("halt-absent-installed")
    _ = farm.publish("web", "1.9.0")
    _ = farm.publish("web", "2.0.0")
    _ = farm.publish("web", "2.1.0")
    var daemon = farm.daemon()
    assert_equal(daemon.order(farm.install("web", "1.9.0", 1)), succeeded())
    farm.launcher.exits("web", Step.PREPARE, 76)
    assert_true(_halted(daemon.order(farm.update("web", "2.0.0", 2))))
    var installed = daemon.order(farm.install("web", "2.1.0", 3))
    assert_true(_refused_as(installed, Refusal.HALTED), String(installed))
    var updated = daemon.order(farm.update("web", "2.1.0", 3))
    assert_true(_refused_as(updated, Refusal.HALTED), String(updated))
    _ = farm^  # the host's scratch directory is removed with it: keep it past the last order


# Proves that when the host's record of placed services cannot be read, so that it is not known whether the service is being
# uninstalled, the install is refused and the halt stands; and when the record's halt cannot be cleared (a crash at the record's
# write) the install is refused `store_failed` and the halt stands for the next order. Catches an install run over a halt whose
# service state could not be read, and a halt record half cleared.
def test_a_halt_that_cannot_be_judged_or_cleared_stands() raises:
    var farm = StdHost.new("halt-absent-faults")
    var first = _halted_install(farm)
    _ = first^

    var fs = farm.fault_fs().failing_read(1, False)
    var blind = farm.daemon_on_fs(fs^)
    var refused = blind.order(farm.install("web", "2.0", 2))
    var cause = refused.refusal()
    assert_true(Bool(cause) and cause.value() != Refusal.HALTED, String(refused))
    var state = farm.record("web").state.copy()
    assert_true(state.is_finished() and state.verdict.kind == VerdictKind.HALT)

    var dies = farm.daemon().with_stores(StoreSeam.crashing(CrashGate.across(CrashPoint.after_write(1))))
    var failed = dies.order(farm.install("web", "2.0", 2))
    assert_true(_refused_as(failed, Refusal.STORE_FAILED), String(failed))
    _ = farm^  # the host's scratch directory is removed with it: keep it past the last order


# Proves the order's own package and try decide a resend, nothing else: the same package at another try runs, and another package
# at the same try is not answered from the record (the halt is lifted, then the try rules refuse the try the record already holds
# for the other package, `try_conflict`); a `force_rollback` of the absent service stays refused `halted`. Catches a resend test
# that reads only the package or only the try, and a halt lifted for a verb other than `install`.
def test_only_an_install_that_is_not_a_resend_runs_over_the_halt() raises:
    var farm = StdHost.new("halt-absent-resend-keys")
    var daemon = _halted_install(farm)
    var rollback = daemon.order(farm.force_rollback("web", "2.0", 2))
    assert_true(_refused_as(rollback, Refusal.HALTED), String(rollback))
    var other = daemon.order(farm.install("web", "2.1", 1))
    assert_true(_refused_as(other, Refusal.TRY_CONFLICT), String(other))
    assert_equal(daemon.order(farm.install("web", "2.0", 2)), succeeded())
    _ = farm^  # the host's scratch directory is removed with it: keep it past the last order


# Proves a halted install of a service with an uninstall under way (a tombstone in `placed.json`) is not an absent service: the
# install is refused `halted` and the record still holds the halt, which is not lifted for it. Catches a halt lifted over an
# uninstall that is half done.
def test_a_halt_of_a_tombstoned_service_stays() raises:
    var farm = StdHost.new("halt-absent-tombstone")
    var daemon = _halted_install(farm)
    var placer = daemon.ctx.placer()
    var lock = placer.lock()
    var placed = placer.store().load()
    placed.put_tombstone("web", Tombstone())
    placer.store().save(placed, lock)
    _ = lock^
    var held = daemon.order(farm.install("web", "2.0", 2))
    assert_true(_refused_as(held, Refusal.HALTED), String(held))
    var state = farm.record("web").state.copy()
    assert_true(state.is_finished() and state.verdict.kind == VerdictKind.HALT)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
