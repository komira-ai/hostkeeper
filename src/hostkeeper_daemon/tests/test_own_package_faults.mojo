# =============================================================================
# test_own_package_faults.mojo -- the failure and boundary cases of hostkeeper's own package that its main flow does not meet.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/own_package_faults.rs (docs/design/packages-native.md, sections 10.4 and 10.6), whole:
# an_activate_that_finds_drift_repairs_it_and_says_so,
# an_activate_that_fails_in_the_environment_is_failed_of_that_class,
# a_pending_activate_whose_version_cannot_be_read_ends_failed,
# an_activate_whose_end_cannot_be_written_leaves_the_record_waiting,
# the_retry_and_an_order_never_run_at_once,
# a_settlement_that_cannot_read_the_version_waits,
# a_service_recorded_with_apt_and_no_native_version_is_not_switched,
# the_new_binary_is_the_package_s_own_path_in_the_version_s_tree,
# an_order_of_hostkeeper_with_placed_json_unreadable_is_refused_before_staging,
# a_failure_of_the_host_s_files_in_the_activate_is_tried_again,
# a_failed_activate_whose_record_cannot_be_written_again_says_so and
# an_adoption_the_host_refuses_records_nothing.
# Not ported: none.
#
# The Rust `daemon.activate_own_package()` and `daemon.settle_self_update()` are the functions `activate_own_package(ctx)` and
# `settle_self_update(ctx)` of `selfupdate_start`; the Rust `daemon.ctx().locks` is the field `daemon.ctx.locks`. The Rust
# `held(&pv(V2))` of `support_apt`, which names the package `web`, is the `Inst` of hostkeeper's package written out here. The
# write counts the two `FaultFs` cases name (the 9th write of an `activate`, the 5th of a failed one and the 1st of an adoption)
# are the Rust's: they hold when the Mojo `activate` writes as often as the Rust one does.
# =============================================================================

from hostkeeper_install.fakes_apt import Inst
from hostkeeper_placed.fakes import FaultFs, Log
from hostkeeper_placed.store import InstalledEntry
from hostkeeper_proto.release import Location, Target
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import join, mkdir_p, unlink
from hostkeeper_steps.layout import Settled
from hostkeeper_steps.record import (
    Activated,
    AwaitingRestart,
    CrashPoint,
    PendingActivate,
    Record,
    State,
)
from hostkeeper_hook import Class, Phase, Step, Verdict
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.locks import Holder
from hostkeeper_daemon.own_package_rules import (
    OwnActivate,
    REASON_ACTIVATE_PENDING,
    REASON_RELEASE_UNREADABLE,
)
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.selfupdate_consts import release_binary
from hostkeeper_daemon.selfupdate_start import activate_own_package, settle_self_update
from hostkeeper_daemon.start import startup
from hostkeeper_daemon.testing_apt import APT_SERVICE, StdApt, apt_entry, open_up, package
from hostkeeper_daemon.testing_assert import alerting, lines, name
from hostkeeper_daemon.testing_native import NativeRig, V1, V2, activate_failed, install_hk
from hostkeeper_daemon.testing_orders import d, install_order, update_order, with_entry
from hostkeeper_daemon.testing_seams import crash_at
from hostkeeper_daemon.testing_selfupdate import HK, awaiting, own, put_record, record_of, selfupdate_pv


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _held(package: String, version: String) -> Inst:
    """The package as installed and held at `version`."""
    return Inst(package, version, "i", True)


def _installed_is(got: Optional[Inst], want: Inst) -> Bool:
    return Bool(got) and got.value() == want


def _record(nr: NativeRig) raises -> Record:
    """hostkeeper's step record, which must be there."""
    var found = nr.record()
    if not found:
        raise Error("no step record of hostkeeper")
    return found.take()


def _has_line(log: List[String], first: String, second: String) -> Bool:
    """Whether a line holds both texts."""
    for i in range(len(log)):
        if log[i].find(first).or_else(-1) >= 0 and log[i].find(second).or_else(-1) >= 0:
            return True
    return False


def _joined(log: List[String]) -> String:
    var out = String()
    for i in range(len(log)):
        out += log[i] + "\n"
    return out^


def _confirmed(label: String) raises -> NativeRig:
    """A host that runs `V2` after its hand-over from `V1`, adopted, whose new binary confirmed itself and has its package still
    to activate."""
    var nr = NativeRig.new(label)
    nr.host.set_installed(HK, selfupdate_pv(V1), "i", False)
    var started = nr.start(V1)
    started^.end()
    var pin = nr.publish(V2)
    assert_equal(nr.daemon_at(V1).order(install_hk(V2, pin, 1)), awaiting(False))
    assert_true(settle_self_update(nr.daemon_at(V2).ctx) == Settled.CONFIRMED)
    assert_true(Bool(_record(nr).progress.activate))
    return nr^


def _pending_record(nr: NativeRig, version: String) raises:
    """hostkeeper's step record of an update to `version` whose `activate` waits."""
    var rec = record_of(HK, State.done(Optional[Int32](Int32(0)), Optional[String]()))
    rec.target_version = version
    rec.step = Step.CLEANUP
    rec.progress.activate = Optional[PendingActivate](PendingActivate(version, False, Optional[String]()))
    put_record(nr.rig, HK, rec)


def _failing_at(nr: NativeRig, n: Int) -> FaultFs:
    """A filesystem over the host's root whose `n`-th write and every later one fail."""
    return FaultFs.failing_at(nr.root(), UInt64(n), Log())


# Proves an `activate` that finds the package at a version hostkeeper did not set installs the one it should over it, and the
# update is `Succeeded` with the reason `drift_repaired`. Catches a drifted package left in place, or a repair that is not said.
def test_an_activate_that_finds_drift_repairs_it_and_says_so() raises:
    var nr = _confirmed("own-drift")
    nr.host.set_installed(HK, "0.9.0-1", "i", True)
    var daemon = nr.daemon_at(V2)
    var ended = activate_own_package(daemon.ctx)
    assert_true(Bool(ended))
    assert_equal(
        ended.value(),
        OwnActivate.ended(Activated.succeeded(Optional[String](String("drift_repaired")))),
    )
    assert_true(_installed_is(nr.host.installed(HK), _held(HK, selfupdate_pv(V2))))
    assert_true(
        _record(nr).state
        == State.finished(Verdict.succeeded(False), Optional[String](String("drift_repaired")))
    )


# Proves an `activate` that fails in the host's environment (dpkg interrupted) ends the update `Failed` after the commit, of class
# environment, with its reason. Catches a failure of the host blamed on the release, or an update left waiting for ever.
def test_an_activate_that_fails_in_the_environment_is_failed_of_that_class() raises:
    var nr = _confirmed("own-interrupted")
    nr.host.set_interrupted(True)
    var daemon = nr.daemon_at(V2)
    var ended = activate_own_package(daemon.ctx)
    assert_true(Bool(ended))
    assert_equal(
        ended.value(),
        OwnActivate.ended(Activated.failed(Class.ENVIRONMENT, String("dpkg_interrupted"))),
    )
    assert_true(
        _record(nr).state
        == State.finished(
            Verdict.failed(Phase.AFTER_COMMIT, Class.ENVIRONMENT), Optional[String](String("dpkg_interrupted"))
        )
    )


def _unreadable_case(label: String, version: String) raises:
    var nr = NativeRig.new("own-unreadable-" + label)
    _pending_record(nr, version)
    var target = join(nr.version_dir(V2), "target.json")
    if label == "bad-target":
        mkdir_p(nr.version_dir(V2))
        _put(target, "{")
    elif label == "no-steps":
        mkdir_p(nr.version_dir(V2))
        _put(target, '{"installer":"oci-image"}')
    var pair = alerting(nr.daemon_at(V2))
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var ended = activate_own_package(daemon.ctx)
    assert_true(Bool(ended), label)
    assert_equal(
        ended.value(),
        OwnActivate.ended(Activated.failed(Class.RELEASE, String(REASON_RELEASE_UNREADABLE))),
        label,
    )
    var rec = _record(nr)
    assert_false(Bool(rec.progress.activate), label)
    assert_true(
        rec.state
        == State.finished(
            Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE), Optional[String](String(REASON_RELEASE_UNREADABLE))
        ),
        label,
    )
    assert_true(_has_line(lines(log), "alert=own_package", version), label + ": " + _joined(lines(log)))
    assert_equal(len(nr.host.calls()), 0, label + ": no tool ran")


# Proves a pending `activate` whose version cannot be read ends instead of being tried for ever: a version that is not a version,
# a version directory gone (its `target.json` cannot be read), a `target.json` that does not read, and one of an installer this
# daemon has no steps of each end the update `Failed` after the commit, of class release, `release_unreadable`, with an alert
# naming the version, no tool run, and the record no longer waiting, so that the next order of hostkeeper runs. Catches an
# `activate` that is tried every minute for a version that can never be read.
def test_a_pending_activate_whose_version_cannot_be_read_ends_failed() raises:
    _unreadable_case("not-a-version", "1.1.0 x")
    _unreadable_case("gone", V2)
    _unreadable_case("bad-target", V2)
    _unreadable_case("no-steps", V2)


# Proves an `activate` whose end cannot be written leaves the record waiting and says so: the alert names it, and the order for the
# version is answered `Deferred` `activate_pending`, since the record holds no verdict to answer with. Catches an end that is lost
# without a word, or a reply that claims a verdict the record does not hold.
def test_an_activate_whose_end_cannot_be_written_leaves_the_record_waiting() raises:
    var nr = _confirmed("own-unwritten")
    var seam = crash_at(CrashPoint.before_write(UInt64(1)))
    var pair = alerting(nr.daemon_at(V2).with_stores(seam^))
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var pin = nr.publish(V2)
    assert_equal(
        daemon.order(install_hk(V2, pin, 2)),
        Reply.finished(
            Verdict.deferred(Optional[UInt64](UInt64(60))), Optional[String](String(REASON_ACTIVATE_PENDING)), False
        ),
    )
    assert_true(Bool(_record(nr).progress.activate))
    assert_true(
        _has_line(lines(log), "the end of the activate was not recorded", ""),
        _joined(lines(log)),
    )


# Proves the service's lock keeps an order and the retry apart: while an order holds it the retry runs nothing and defers `busy`;
# while the retry holds it an order is `busy`, naming it. Catches a retry that runs beside an order, or an order that waits on the
# retry.
def test_the_retry_and_an_order_never_run_at_once() raises:
    var nr = _confirmed("own-locked")
    var daemon = nr.daemon_at(V2)
    var hold = daemon.ctx.locks.take_for(name(HK), Holder.clear_halt())
    var ended = activate_own_package(daemon.ctx)
    assert_true(Bool(ended))
    assert_true(ended.value().kind == OwnActivate.DEFERRED and ended.value().reason == "busy", String(ended.value()))
    hold^.release()
    assert_true(_installed_is(nr.host.installed(HK), _held(HK, selfupdate_pv(V1))))

    var retry = daemon.ctx.locks.take_for(name(HK), Holder.own_activate())
    var reply = daemon.order(update_order(HK, V2, d(), 2))
    assert_true(reply.refusal() == Optional(Refusal.BUSY), String(reply))
    assert_true(reply.detail.find("the activate of its own package").or_else(-1) >= 0, reply.detail)
    retry^.release()


# Proves a settlement that cannot read the confirmed version's `target.json` is an error, with the record still waiting for the
# restart: the start alerts and the next start settles again. Catches a settlement that drops the wait it could not finish.
def test_a_settlement_that_cannot_read_the_version_waits() raises:
    var nr = _confirmed("own-settle-unreadable")
    var rec = _record(nr)
    rec.progress.activate = Optional[PendingActivate]()
    rec.progress.awaiting_restart = Optional[AwaitingRestart](
        AwaitingRestart(String(V2), False, Optional[String](), Optional[String](String(V2)), Optional[UInt32](UInt32(1)))
    )
    put_record(nr.rig, HK, rec)
    var target = join(nr.version_dir(V2), "target.json")
    open_up(nr.version_dir(V2))
    unlink(target)
    _put(target, "{")
    var raised = False
    try:
        _ = settle_self_update(nr.daemon_at(V2).ctx)
    except:
        raised = True
    assert_true(raised, "the settlement is an error")
    assert_true(Bool(_record(nr).progress.awaiting_restart))


def _damaged_case(current: Bool) raises:
    var tag = "own-damaged-" + String("true" if current else "false")
    var apt = StdApt.new(tag)
    var pin = apt.publish(package("2.0.0"))
    var entry = apt_entry(selfupdate_pv("2.0.0"), pin)
    var dir: String
    if current:
        dir = apt.rig.running(APT_SERVICE, "1.0.0")
    else:
        dir = apt.rig.stage(APT_SERVICE, "2.0.0")
    unlink(join(dir, "target.json"))
    var record = apt.rig.placed_record()
    record.put_installed(APT_SERVICE, InstalledEntry(Installer.APT.as_str()))
    apt.rig.save_placed(record)
    var daemon = apt.daemon()
    var order = update_order(APT_SERVICE, "2.0.0", pin, 1) if current else install_order(APT_SERVICE, "2.0.0", pin, 1)
    var reply = daemon.order(with_entry(order^, entry))
    var refused = Refusal.RELEASE_UNREADABLE if current else Refusal.ARTIFACT_CHANGED
    assert_true(reply.refusal() == Optional(refused), tag + ": " + String(reply))
    assert_equal(len(apt.host.calls()), 0, tag + ": nothing fetched, installed or purged")
    var installer = apt.rig.placed_record().installer_of(APT_SERVICE)
    assert_true(Bool(installer) and installer.value() == "apt", tag)


# Proves a service whose `placed.json` names apt while its packages directory holds no version the installer staged (a version
# directory with no `target.json`) is not ordered through: an `update` of it, whose `current` holds no `target.json`, is refused
# `release_unreadable`, and an `install` of it over a version directory with no seal is refused `artifact_changed`, with nothing
# fetched, installed or purged and the record as it was. Catches an order that switches a service the host cannot account for.
def test_a_service_recorded_with_apt_and_no_native_version_is_not_switched() raises:
    _damaged_case(True)
    _damaged_case(False)


def _of(installer: String) -> Target:
    return Target(installer, List[Location](), String(), UInt64(0), None, None, None, None)


# Proves where the new binary of each kind of version is: `tree/usr/bin/hostkeeper` of a `.deb`, `tree/usr/local/bin/hostkeeper` of
# a `.pkg`. Catches a self-update that stages the binary from the wrong path of a version's tree.
def test_the_new_binary_is_the_package_s_own_path_in_the_version_s_tree() raises:
    assert_equal(release_binary(_of("apt")), "tree/usr/bin/hostkeeper")
    assert_equal(release_binary(_of("macos-pkg")), "tree/usr/local/bin/hostkeeper")


# Proves an order of hostkeeper on a host whose `placed.json` cannot be read is refused `store_failed` before anything is staged:
# the rollback table cannot be judged without it. Catches an update of hostkeeper that stages a version it may not be able to put
# back.
def test_an_order_of_hostkeeper_with_placed_json_unreadable_is_refused_before_staging() raises:
    var nr = NativeRig.new("own-placed-unreadable")
    _put(nr.rig.placed_record_path(), "{")
    var pin = nr.publish(V2)
    var reply = nr.daemon_at(V1).order(install_hk(V2, pin, 1))
    assert_true(reply.refusal() == Optional(Refusal.STORE_FAILED), String(reply))
    assert_equal(len(nr.host.calls()), 0)
    assert_false(nr.rig.there(nr.version_dir(V2)))


# Proves a failure of the host's files during the `activate` is tried again, not ended, with nothing recorded as done: the switch of
# `current` after the package was installed (the 9th write of an `activate`: the record's two saves come first, four writes each)
# defers `io_error`, the record still waiting. Catches a failed write of the host's files that ends the update for good.
def test_a_failure_of_the_host_s_files_in_the_activate_is_tried_again() raises:
    var nr = _confirmed("own-io-current")
    var daemon = nr.daemon_with_fs(V2, _failing_at(nr, 9))
    var ended = activate_own_package(daemon.ctx)
    assert_true(Bool(ended))
    assert_true(ended.value().kind == OwnActivate.DEFERRED and ended.value().reason == "io_error", String(ended.value()))
    assert_true(Bool(_record(nr).progress.activate))
    assert_false(Bool(nr.linked("current")))


# Proves a failed `activate` whose record cannot be written whole again is still ended `Failed`, with an alert that the drift's
# record was not written: the 5th write, the second save, is the one that fails. Catches a failed activate that is not ended because
# its record could not be written, or that fails without saying so.
def test_a_failed_activate_whose_record_cannot_be_written_again_says_so() raises:
    var nr = _confirmed("own-unpend-fails")
    nr.host.set_noop(True)
    var pair = alerting(nr.daemon_with_fs(V2, _failing_at(nr, 5)))
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var ended = activate_own_package(daemon.ctx)
    assert_true(Bool(ended))
    assert_true(
        ended.value().kind == OwnActivate.ENDED
        and ended.value().activated.kind == Activated.FAILED
        and ended.value().activated.reason.value() == "dpkg_error",
        String(ended.value()),
    )
    assert_true(_has_line(lines(log), "the record of the failed activate", ""), _joined(lines(log)))
    assert_true(_record(nr).state == activate_failed("dpkg_error"))


# Proves an adoption the host refuses is no adoption: an installer lock that cannot be taken, and a record that cannot be written,
# each make the start's adoption an error that names it, and nothing is recorded. Catches an adoption that is recorded though the
# host refused it.
def test_an_adoption_the_host_refuses_records_nothing() raises:
    var nr = NativeRig.new("own-adopt-lock")
    nr.host.set_installed(HK, selfupdate_pv(V1), "i", False)
    mkdir_p(join(nr.rig.dir.path, "installer.lock"))
    var started = nr.start(V1)
    var adopted = started.boot_report().adopted.copy()
    started^.end()
    assert_true(Bool(adopted) and Bool(adopted.value().error), "the adoption is an error")
    var why = adopted.value().error.value()
    assert_true(why.find("the installer lock").or_else(-1) >= 0, why)
    assert_false(Bool(nr.installed()))

    var written = NativeRig.new("own-adopt-write")
    written.host.set_installed(HK, selfupdate_pv(V1), "i", False)
    mkdir_p(written.rig.state)
    var second = startup(written.rig.settings(), written.ports_with_fs(_failing_at(written, 1)), own(V1))
    var report = second.boot_report()
    second^.end()
    assert_true(Bool(report.adopted) and Bool(report.adopted.value().error), "the adoption is an error")
    assert_false(Bool(written.installed()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
