# =============================================================================
# test_selfupdate_native.mojo -- hostkeeper's own update through its `.deb` (docs/design/packages-native.md, section 10.4): the new
# binary is staged from the version's tree and handed over to, and only once it has started and confirmed itself does it install its
# own package, hold it and record it; the verdict is reported after that `activate`. Its failure and its deferral, the bootstrap
# install adopted at the start, and the refusal of a rollback below an installer the host holds (section 10.6).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/selfupdate_native.rs, all nine tests:
# the_new_binary_installs_its_package_only_after_it_confirmed_itself, a_new_binary_that_never_ran_leaves_the_package_as_it_was,
# a_failed_activate_leaves_the_new_binary_running_and_a_force_rollback_hands_back,
# a_deferred_activate_is_tried_again_until_it_is_done, the_retry_of_an_activate_ends_with_the_daemon,
# a_crash_after_the_confirmation_is_resumed_by_the_next_start, an_install_of_the_version_that_runs_activates_its_package_under_the_order,
# only_the_bootstrap_install_of_the_version_that_runs_is_adopted and
# a_rollback_below_an_installer_the_host_holds_is_refused_before_anything_is_staged.
#
# Not ported: none.
#
# Deviations from the Rust, all of the shape of the language: `adopted` gives a tuple of the rig and the pin; `held` is `_held`
# here (the package is hostkeeper, where `testing_apt.held` is `web`); the retry of an activate takes the daemon's `Ctx`, and "the
# daemon is gone" is the daemon's last handle ended, which sets the stop flag that `Ctx` holds; the cases of the adoption test are
# numbered (`_prepare`), not closures; the park of the retry thread's first sleep is awaited with `Gate.entered`, so that the
# thread, not the test's own try, is the one parked.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_hook import Class, Verdict
from hostkeeper_install.fakes_apt import Inst
from hostkeeper_placed.fakes import Event, UnitCall
from hostkeeper_placed.store import InstalledEntry
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import chmod, lstat, mkdir_p, read_text
from hostkeeper_steps.layout import Settled
from hostkeeper_steps.record import Activated, State

from hostkeeper_daemon.boot_types import AdoptedResult, SelfUpdateResult
from hostkeeper_daemon.own_package_rules import REASON_ACTIVATE_PENDING, OwnActivate
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.rollback_floor import (
    REASON_ROLLBACK_BELOW_INSTALLER,
    installer_floors,
    self_native_floor,
)
from hostkeeper_daemon.selfupdate_start import settle_self_update
from hostkeeper_daemon.start import retry_own_activate, startup
from hostkeeper_daemon.testing_native import (
    DEB_UNIT_NAME,
    NativeRig,
    V1,
    V2,
    V3,
    activate_failed,
    install_hk,
    rollback_hk,
    self_succeeded,
    succeeded_state,
    update_hk,
)
from hostkeeper_daemon.testing_selfupdate import HK, awaiting, binary_text, fell_back, own, refused_before_commit, selfupdate_pv
from hostkeeper_daemon.testing_signal import Ending


def _held(version: String) -> Optional[Inst]:
    """hostkeeper's package as installed and held at `version`."""
    return Optional[Inst](Inst(String(HK), version, "i", True))


def _has(labels: List[String], label: String) -> Bool:
    for i in range(len(labels)):
        if labels[i] == label:
            return True
    return False


def _unit_calls(nr: NativeRig) -> List[String]:
    """The units the daemon asked the service manager to stop or start, in order: `stop <unit>` and `start <unit>`."""
    var out = List[String]()
    var events = nr.rig.placed_log.log().events()
    for i in range(len(events)):
        if events[i].kind != Event.UNIT:
            continue
        if events[i].call.kind == UnitCall.STOP:
            out.append("stop " + events[i].call.unit)
        elif events[i].call.kind == UnitCall.START:
            out.append("start " + events[i].call.unit)
    return out^


def _is(found: Optional[String], expected: String) -> Bool:
    return Bool(found) and found.value() == expected


def _settled(settled: Settled) -> Optional[SelfUpdateResult]:
    return Optional[SelfUpdateResult](SelfUpdateResult(Optional[Settled](settled), String()))


def _succeeded_end() -> Optional[OwnActivate]:
    return Optional[OwnActivate](OwnActivate.ended(Activated.succeeded(Optional[String]())))


def _adopted(name: String) raises -> Tuple[NativeRig, String]:
    """A host set up from hostkeeper's `.deb` of `V1`, whose daemon adopted it at its start, with the `.deb` of `V2` published."""
    var nr = NativeRig.new(name)
    nr.host.set_installed(HK, selfupdate_pv(V1), "i", False)
    var started = nr.start(V1)
    var adopted = started.boot_report().adopted.copy()
    assert_true(Bool(adopted), "the bootstrap install is adopted")
    assert_true(
        adopted.value() == AdoptedResult(Optional[String](selfupdate_pv(V1)), Optional[String]()),
        "the bootstrap install is adopted",
    )
    started^.end()
    var pin = nr.publish(V2)
    return (nr^, pin^)


def _handed_over(nr: NativeRig, pin: String) raises:
    """The hand-over of an update of hostkeeper to `V2` through its `.deb`: the new binary is staged from the version's tree,
    `next` names it, and nothing of the package changes before the new binary runs."""
    var calls = nr.calls()
    var reply = nr.daemon_at(V1).order(install_hk(V2, pin, 1))
    assert_equal(reply, awaiting(False))
    assert_false(_has(nr.labels_since(calls), "apt-get install"), "nothing installed before the new binary ran")
    assert_true(_is(nr.layout().next(), V2))
    assert_equal(
        read_text(nr.layout().version_path(V2)), binary_text(V2), "the binary staged is the package's /usr/bin/hostkeeper"
    )
    assert_true(_is(nr.layout().current(), V1))


# Proves the order of 10.4: an order of hostkeeper's `.deb` stages the new binary from `tree/usr/bin/hostkeeper` and hands over to
# it with the package untouched; only the new binary, once it confirmed itself at its start, runs `apt-get install hostkeeper=<V>`,
# holds the package and records it, switches `current` of the packages directory, and records the update `Succeeded` under the
# order's id; the running daemon's unit is neither stopped nor started. Catches a package installed before the new binary proved it
# starts (the unit would start an unproven binary for ever), or a self-update that restarts its own unit.
def test_the_new_binary_installs_its_package_only_after_it_confirmed_itself() raises:
    var made = _adopted("native-order")
    var nr = made[0].copy()
    var pin = made[1]
    _handed_over(nr, pin)
    assert_true(nr.host.installed(HK) == _held(selfupdate_pv(V1)))
    assert_false(Bool(nr.linked("current")))

    var calls = nr.calls()
    var started = nr.start(V2)
    var report = started.boot_report()
    assert_true(report.self_update == _settled(Settled.CONFIRMED))
    assert_true(report.own_activate == _succeeded_end())
    assert_true(_has(nr.labels_since(calls), "apt-get install"))
    assert_true(nr.host.installed(HK) == _held(selfupdate_pv(V2)))
    var installed = nr.installed()
    assert_true(Bool(installed), "hostkeeper is recorded")
    assert_equal(installed.value().installer, "apt")
    assert_true(_is(installed.value().version, selfupdate_pv(V2)))
    assert_true(_is(nr.linked("current"), V2))
    assert_true(_is(nr.layout().current(), V2))
    var rec = nr.record()
    assert_true(Bool(rec), "the record")
    assert_true(rec.value().state == succeeded_state())
    assert_false(Bool(rec.value().progress.activate))
    assert_true(_is(rec.value().progress.report_order_id, "install-hostkeeper-1.1.0"))
    var calls_of_units = _unit_calls(nr)
    for i in range(len(calls_of_units)):
        assert_true(
            calls_of_units[i] != "stop " + String(DEB_UNIT_NAME) and calls_of_units[i] != "start " + String(DEB_UNIT_NAME),
            "the daemon's unit is not restarted",
        )
    started^.end()
    _ = nr^


# Proves a new binary that never starts changes nothing of the package: the old binary's start falls back (`Failed`,
# `self_update_fallback`, the version bad), runs no `apt-get install`, and the package stays held at the version it was. Catches
# a fallback that touches the package.
def test_a_new_binary_that_never_ran_leaves_the_package_as_it_was() raises:
    var made = _adopted("native-fallback")
    var nr = made[0].copy()
    _handed_over(nr, made[1])
    var calls = nr.calls()
    var started = nr.start(V1)
    assert_true(started.boot_report().self_update == _settled(Settled.FELL_BACK))
    assert_false(Bool(started.boot_report().own_activate))
    assert_false(_has(nr.labels_since(calls), "apt-get install"))
    assert_true(nr.host.installed(HK) == _held(selfupdate_pv(V1)))
    var rec = nr.record()
    assert_true(Bool(rec), "the record")
    var gone = fell_back()
    assert_true(rec.value().state == State.finished(gone[0], gone[1]))
    assert_false(Bool(nr.linked("current")))
    started^.end()
    _ = nr^


# Proves a failed `activate` after the confirmation: the update is `Failed` after the commit with the installer's reason
# (`dpkg_error`), the new binary keeps running and is not rolled back, the record of the package is written whole again so the
# heartbeat reports the drift (the package database still at the old version), and a `force_rollback` hands back to the old version
# from its sealed copy, whose package is still the installed one. Catches a failed activate that rolls the new binary back or hides
# the drift.
def test_a_failed_activate_leaves_the_new_binary_running_and_a_force_rollback_hands_back() raises:
    var nr = NativeRig.new("native-activate-fails")
    var one = nr.publish(V1)
    assert_equal(nr.daemon_at(V1).order(install_hk(V1, one, 1)), self_succeeded())
    var pin = nr.publish(V2)
    assert_equal(nr.daemon_at(V1).order(update_hk(V2, pin, 2)), awaiting(False))
    nr.host.set_noop(True)
    var started = nr.start(V2)
    var own_activate = started.boot_report().own_activate.copy()
    assert_true(Bool(own_activate))
    assert_true(own_activate.value().kind == OwnActivate.ENDED)
    assert_true(own_activate.value().activated.kind == Activated.FAILED)
    assert_true(_is(own_activate.value().activated.reason, "dpkg_error"))
    assert_true(nr.record().value().state == activate_failed("dpkg_error"))
    assert_true(_is(nr.layout().current(), V2))
    assert_true(_is(nr.linked("current"), V1))
    assert_true(nr.host.installed(HK) == _held(selfupdate_pv(V1)))
    var installed = nr.installed()
    assert_true(Bool(installed), "the record of the package")
    assert_false(installed.value().pending, "the drift is reported, not hidden as pending")
    assert_true(_is(installed.value().version, selfupdate_pv(V2)))
    var daemon = started.daemon_handle()
    started^.end()
    nr.host.set_noop(False)

    var calls = nr.calls()
    var reply = daemon.order(rollback_hk(V1, one, 3))
    assert_equal(reply, awaiting(False))
    assert_true(_is(nr.layout().next(), V1))
    var labels = nr.labels_since(calls)
    for i in range(len(labels)):
        assert_false(labels[i].startswith("apt-get"), "the old version is taken from its sealed copy")
    _ = daemon^
    _ = nr^


# Proves an `activate` the package manager defers (its lock held) stays pending: the start's try is `Deferred`
# `package_manager_busy` and the record keeps the `activate` and no verdict; an order for another version is `busy`; an order for
# the version runs the `activate` again and is answered with its verdict; the retry the start leaves running tries every
# `DEFER_SECS` of the daemon's clock until it ends. Catches an activate that is dropped while the package manager is busy, or a
# retry that does not run every `DEFER_SECS`.
def test_a_deferred_activate_is_tried_again_until_it_is_done() raises:
    var made = _adopted("native-activate-busy")
    var nr = made[0].copy()
    var pin = made[1]
    _handed_over(nr, pin)
    nr.host.set_busy("install", 1)
    # The start's own retry sleeps first: it stays parked there while the test looks.
    var parked = nr.rig.clock.park_next_sleep()
    var started = nr.start(V2)
    parked.entered(Ending())
    var own_activate = started.boot_report().own_activate.copy()
    assert_true(Bool(own_activate))
    assert_true(own_activate.value().kind == OwnActivate.DEFERRED)
    assert_equal(own_activate.value().reason, "package_manager_busy")
    var rec = nr.record()
    assert_true(Bool(rec), "the record")
    assert_true(Bool(rec.value().progress.activate))
    assert_equal(rec.value().progress.activate.value().version, V2)
    assert_false(rec.value().state.kind == State.FINISHED)
    assert_true(nr.host.installed(HK) == _held(selfupdate_pv(V1)))

    var daemon = started.daemon_handle()
    var other = nr.publish(V3)
    var busy = daemon.order(update_hk(V3, other, 1)).refusal()
    assert_true(Bool(busy) and busy.value() == Refusal.BUSY)
    nr.host.set_busy("install", 1)
    assert_equal(
        daemon.order(install_hk(V2, pin, 2)),
        Reply.finished(
            Verdict.deferred(Optional[UInt64](UInt64(60))), Optional[String](String(REASON_ACTIVATE_PENDING)), False
        ),
    )
    nr.host.set_busy("install", 2)
    var before = nr.rig.clock.mono_secs()
    retry_own_activate(daemon.ctx)
    assert_equal(nr.rig.clock.mono_secs() - before, UInt64(3 * 60), "two more deferrals, then the try that installs")
    assert_true(nr.record().value().state == succeeded_state())
    assert_true(nr.host.installed(HK) == _held(selfupdate_pv(V2)))
    started^.end()
    parked.release()
    _ = daemon^
    _ = nr^


# Proves the retry the start leaves running ends with the daemon: once the daemon is gone, its next tick does nothing. Catches a
# retry that outlives the daemon and runs the package manager.
def test_the_retry_of_an_activate_ends_with_the_daemon() raises:
    var nr = NativeRig.new("native-retry-gone")
    var ctx = nr.daemon_at(V1).ctx.copy()
    var before = nr.rig.clock.mono_secs()
    retry_own_activate(ctx)
    assert_equal(nr.rig.clock.mono_secs() - before, UInt64(60))
    assert_equal(len(nr.host.calls()), 0)
    _ = nr^


# Proves a crash between the confirmation and the end of the `activate` is resumed: the confirmation alone (the daemon stopped
# before its `activate`) leaves it pending, and the next start of the same binary installs the package and ends the update
# `Succeeded`. Catches a confirmed update whose package is never installed after a crash.
def test_a_crash_after_the_confirmation_is_resumed_by_the_next_start() raises:
    var made = _adopted("native-crash-confirm")
    var nr = made[0].copy()
    _handed_over(nr, made[1])
    var settled = settle_self_update(nr.daemon_at(V2).ctx)
    assert_true(settled == Settled.CONFIRMED)
    assert_true(Bool(nr.record().value().progress.activate))
    assert_true(nr.host.installed(HK) == _held(selfupdate_pv(V1)))
    var started = nr.start(V2)
    assert_true(started.boot_report().self_update == _settled(Settled.NOT_PENDING))
    assert_true(started.boot_report().own_activate == _succeeded_end())
    assert_true(nr.host.installed(HK) == _held(selfupdate_pv(V2)))
    assert_true(nr.record().value().state == succeeded_state())
    started^.end()
    _ = nr^


# Proves an install of the version that runs needs no restart: its package is installed at once, under the order, and the order is
# answered `Succeeded`. Catches an install of the running version that waits for a restart.
def test_an_install_of_the_version_that_runs_activates_its_package_under_the_order() raises:
    var nr = NativeRig.new("native-install-running")
    var pin = nr.publish(V1)
    var reply = nr.daemon_at(V1).order(install_hk(V1, pin, 1))
    assert_equal(reply, self_succeeded())
    assert_true(nr.host.installed(HK) == _held(selfupdate_pv(V1)))
    assert_true(_is(nr.linked("current"), V1))
    assert_false(Bool(nr.layout().next()))
    assert_true(nr.record().value().state == succeeded_state())
    _ = nr^


comptime _OTHER_VERSION = 0
comptime _HALF_CONFIGURED = 1
comptime _NOT_INSTALLED = 2
comptime _HOLD_FAILS = 3


def _prepare(nr: NativeRig, which: Int):
    """What a case does to the host before the start."""
    if which == _OTHER_VERSION:
        nr.host.set_installed(HK, "0.9.0-1", "i", False)
    elif which == _HALF_CONFIGURED:
        nr.host.set_installed(HK, selfupdate_pv(V1), "F", False)
    elif which == _HOLD_FAILS:
        nr.host.set_installed(HK, selfupdate_pv(V1), "i", False)
        nr.host.cannot_run("apt-mark hold")


# Proves the adoption's conditions: nothing is adopted where the package is at another version than the one that runs, not
# installed whole, or where a version of hostkeeper is already in the packages directory; nor on a host that does not announce apt;
# and an adoption whose hold fails records nothing, so the next start tries again. Catches an adoption of a package that is not the
# bootstrap install of the version that runs.
def test_only_the_bootstrap_install_of_the_version_that_runs_is_adopted() raises:
    var names = List[String]()
    names.append("other-version")
    names.append("half-configured")
    names.append("not-installed")
    names.append("hold-fails")
    for which in range(len(names)):
        var nr = NativeRig.new("adopt-" + names[which])
        _prepare(nr, which)
        var started = nr.start(V1)
        var adopted = started.boot_report().adopted.copy()
        assert_true(Bool(adopted), names[which])
        if which == _HOLD_FAILS:
            assert_true(Bool(adopted.value().error), names[which] + ": " + String(adopted.value().error))
        else:
            assert_true(adopted.value() == AdoptedResult(Optional[String](), Optional[String]()), names[which])
        assert_false(Bool(nr.installed()), names[which])
        started^.end()
        _ = nr^

    var nr = NativeRig.new("adopt-no-apt")
    nr.host.set_installed(HK, selfupdate_pv(V1), "i", False)
    mkdir_p(nr.rig.state)
    chmod(nr.rig.state, 0o700)
    var started = startup(nr.rig.settings(), nr.rig.ports(), own(V1))
    var adopted = started.boot_report().adopted.copy()
    assert_true(Bool(adopted))
    assert_true(adopted.value() == AdoptedResult(Optional[String](), Optional[String]()))
    started^.end()
    var inst = nr.host.installed(HK)
    assert_true(Bool(inst))
    assert_false(inst.value().held)
    _ = nr^


# Proves the compiled table guards a rollback of hostkeeper before anything is staged: on a host where hostkeeper runs from its
# `.deb`, a `force_rollback` to a release before the first that updates itself through it is `Failed`, `release`,
# `rollback_below_installer`, with no tool run, nothing fetched, nothing in the binary directory and no step record; on a host where
# a service is installed by apt, the same for a release before apt's row; a rollback to the row's own release goes on to its stage.
# Catches a rollback below an installer's first release that is staged before it is refused.
def test_a_rollback_below_an_installer_the_host_holds_is_refused_before_anything_is_staged() raises:
    var holders = List[String]()
    var floors = List[HostkeeperVersion]()
    holders.append("hostkeeper")
    floors.append(self_native_floor())
    holders.append("web")
    floors.append(installer_floors()[0].floor)
    for i in range(len(holders)):
        var holder = holders[i]
        var floor = floors[i]
        var nr = NativeRig.new("native-floor-" + holder)
        var record = nr.rig.placed_record()
        record.put_installed(holder, InstalledEntry(Installer.APT.as_str()))
        nr.rig.save_placed(record)
        var daemon = nr.daemon_at(V1)
        var below = String(HostkeeperVersion(floor.major, floor.minor, floor.patch - 1))
        var pin = nr.publish(below)
        assert_equal(
            daemon.order(rollback_hk(below, pin, 1)),
            refused_before_commit(Class.RELEASE, REASON_ROLLBACK_BELOW_INSTALLER),
            holder,
        )
        assert_equal(len(nr.host.calls()), 0, holder + ": no tool ran")
        assert_false(Bool(lstat(nr.version_dir(below))), holder + ": nothing staged")
        assert_false(Bool(nr.layout().next()), holder)
        assert_false(Bool(nr.record()), holder + ": no step record")

        var at = String(floor)
        var at_pin = nr.publish(at)
        var reply = daemon.order(install_hk(at, at_pin, 2))
        assert_false(
            reply == refused_before_commit(Class.RELEASE, REASON_ROLLBACK_BELOW_INSTALLER),
            holder + ": the row's own release goes on",
        )
        assert_true(_has(nr.host.labels(), "apt-get update"), holder + ": its stage began")
        _ = daemon^
        _ = nr^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
