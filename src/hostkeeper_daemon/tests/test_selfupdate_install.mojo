# =============================================================================
# test_selfupdate_install.mojo -- hostkeeper's own update on a host the deb or the pkg bootstrapped, through the daemon: no package
# of hostkeeper is installed there, so an `update` of it is refused and the coordinator orders an `install`, which the daemon runs
# as the self-update.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/selfupdate_install.rs, all four tests:
# an_install_of_hostkeeper_on_a_bootstrapped_host_runs_the_self_update,
# an_install_of_the_running_version_succeeds_without_a_restart,
# hostkeeper_takes_an_install_only_without_its_package_and_an_update_only_with_it and
# a_failed_first_install_of_hostkeeper_stops_no_unit_and_keeps_the_debs_enable_link.
#
# Not ported: none.
#
# Deviations from the Rust, all of the shape of the language: the daemon's `settle_self_update` and `activate_own_package` are the
# free functions of `selfupdate_start`; `ctx().restart()` is the field `ctx.restart`; a missing link is `_link_of` giving none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Step, Verdict, VerdictKind
from hostkeeper_placed.fakes import Event, UnitCall
from hostkeeper_proto.release import Target
from hostkeeper_steps._sys import join, readlink
from hostkeeper_steps.layout import Settled
from hostkeeper_steps.record import Activated, State

from hostkeeper_daemon.own_package_rules import OwnActivate
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.selfupdate_start import activate_own_package, settle_self_update
from hostkeeper_daemon.testing_orders import d, install_order, with_entry
from hostkeeper_daemon.testing_selfupdate import (
    DEB_UNIT,
    DEB_WANTS,
    HK,
    NEW,
    OLD,
    SelfRig,
    awaiting,
    refused_before_commit,
    selfupdate_pv,
)


# The version the packages directory's `current` of hostkeeper names, if any.
def _installed(s: SelfRig) -> Optional[String]:
    try:
        return Optional[String](readlink(join(join(s.rig.packages_dir, HK), "current")))
    except:
        return Optional[String]()


def _succeeded(resent: Bool) -> Reply:
    return Reply.finished(Verdict.succeeded(False), Optional[String](), resent)


def _is_version(found: Optional[String], expected: String) -> Bool:
    return Bool(found) and found.value() == expected


def _has_label(s: SelfRig, label: String) -> Bool:
    var labels = s.host.labels()
    for i in range(len(labels)):
        if labels[i] == label:
            return True
    return False


# Proves a bootstrapped host's install of hostkeeper does not install the package before its new binary runs, and the old binary
# does not write the install's success: the install of NEW runs the release's steps (built in: the package has no hook), installs
# nothing (`current` of the packages directory names none, the package manager was run for no `apt-get install`), stages the new
# binary and links `next` at it, leaving `current` on the old binary, and is answered `Deferred` `awaiting_restart` with the daemon
# asked to exit and the record waiting; a resend is answered the same and runs nothing. The binary of NEW finishes the switch and
# confirms it at its start, then installs the package (`current` of the packages directory names NEW), and a resend is then
# answered `Succeeded` from the record. Catches a bootstrapped host whose install of hostkeeper installs the package before its new
# binary runs (the coordinator would then read the host at the new version while the old one runs), and an install whose success
# the old binary writes.
def test_an_install_of_hostkeeper_on_a_bootstrapped_host_runs_the_self_update() raises:
    var s = SelfRig.bootstrapped("su-install-bootstrapped")
    assert_false(Bool(_installed(s)))
    var daemon = s.daemon()
    var order = s.install_order(NEW, 1)

    assert_equal(daemon.order(order), awaiting(False))
    assert_true(daemon.ctx.restart.requested())
    assert_equal(len(s.hk_steps()), 0, "the package's steps are built in")
    assert_false(Bool(_installed(s)), "no package is installed before the new binary runs")
    assert_false(Bool(s.host.installed(HK)))
    assert_false(_has_label(s, "apt-get install"))
    assert_true(_is_version(s.current(), OLD))
    assert_true(_is_version(s.layout().next(), NEW))
    var rec = s.rig.record(HK)
    assert_true(rec.step == Step.CLEANUP)
    assert_true(rec.state.kind == State.DONE, String(rec.state.kind))
    assert_true(Bool(rec.progress.awaiting_restart))
    assert_equal(rec.progress.awaiting_restart.value().version, NEW)
    var ran = s.tool_runs()
    assert_equal(daemon.order(order), awaiting(True))
    assert_equal(s.tool_runs(), ran, "a resend runs nothing")

    var new = s.daemon_at(NEW)
    assert_true(settle_self_update(new.ctx) == Settled.CONFIRMED)
    assert_true(_is_version(s.current(), NEW))
    assert_false(Bool(s.layout().next()))
    var activated = activate_own_package(new.ctx)
    assert_true(Bool(activated))
    assert_true(activated.value() == OwnActivate.ended(Activated.succeeded(Optional[String]())))
    assert_true(_is_version(_installed(s), NEW))
    var inst = s.host.installed(HK)
    assert_true(Bool(inst))
    assert_equal(inst.value().version, selfupdate_pv(NEW))
    assert_equal(new.order(order), _succeeded(True))
    _ = s^


# Proves an install of the release that already runs neither restarts the daemon nor goes unrecorded: the daemon of OLD with no
# package of hostkeeper is ordered the install of OLD; the steps run, the package is installed, the binary directory is left as it
# is (nothing staged, no `next` linked), and the install is `Succeeded` at once, with no restart. Catches an install of the release
# that already runs that restarts the daemon or is never recorded (its success held back for a binary that already runs).
def test_an_install_of_the_running_version_succeeds_without_a_restart() raises:
    var s = SelfRig.bootstrapped("su-install-running")
    _ = s.release(OLD)
    var daemon = s.daemon()

    assert_equal(daemon.order(s.install_order(OLD, 1)), _succeeded(False))
    assert_false(daemon.ctx.restart.requested())
    assert_true(_is_version(_installed(s), OLD))
    assert_true(_is_version(s.current(), OLD))
    assert_false(Bool(s.layout().next()))
    var rec = s.rig.record(HK)
    assert_true(rec.state.kind == State.FINISHED, String(rec.state.kind))
    assert_true(rec.state.verdict.kind == VerdictKind.SUCCEEDED)
    _ = s^


# Proves the order the coordinator must give each kind of host: a bootstrapped host refuses an `update` of hostkeeper
# (`not_installed`, nothing run), which is why it is ordered an install; a host whose package of hostkeeper is installed refuses
# an `install` (`already_installed`, nothing run), which is why it is ordered an update. Catches the order the coordinator must give
# each kind of host going wrong.
def test_hostkeeper_takes_an_install_only_without_its_package_and_an_update_only_with_it() raises:
    var s = SelfRig.bootstrapped("su-install-refusals-bootstrapped")
    var reply = s.daemon().order(s.order(NEW, 1))
    var refusal = reply.refusal()
    assert_true(Bool(refusal) and refusal.value() == Refusal.NOT_INSTALLED, String(reply))
    assert_equal(len(s.hk_steps()), 0)
    assert_equal(s.tool_runs(), 0, "nothing was staged")

    s = SelfRig.new("su-install-refusals-installed")
    reply = s.daemon().order(s.install_order(NEW, 1))
    refusal = reply.refusal()
    assert_true(Bool(refusal) and refusal.value() == Refusal.ALREADY_INSTALLED, String(reply))
    assert_equal(len(s.hk_steps()), 0)
    assert_equal(s.tool_runs(), 0, "nothing was staged")
    assert_true(_is_version(s.current(), OLD))
    _ = s^


# Proves a failed first install of hostkeeper stops no unit and keeps the deb's enable link: on a host the deb enabled, an install
# whose entry pins a package the repository does not hold is `Failed` before the commit, with nothing installed and no unit
# stopped; the deb's `WantedBy=` link still points where the deb made it, no unit link of the package is placed, `placed.json`
# lists nothing, and the binary directory stays on the running binary, with no restart asked. Catches a failed first install that
# stops the daemon's own unit (systemd does not start a unit again after a stop, so the host would be left with no daemon) or takes
# the deb's enable link with it.
def test_a_failed_first_install_of_hostkeeper_stops_no_unit_and_keeps_the_debs_enable_link() raises:
    var s = SelfRig.deb("su-install-unpinned")
    var daemon = s.daemon()
    s.rig.placed_log.log().clear()

    var unpinned: Target = s.entry_of(HK, NEW)
    unpinned.digest = d()
    var order = with_entry(install_order(HK, NEW, d(), 1), unpinned)
    var reply = daemon.order(order)
    assert_equal(reply, refused_before_commit(Class.RELEASE, "package_digest_mismatch"))
    assert_equal(len(s.hk_steps()), 0)
    var events = s.rig.placed_log.log().events()
    var stops = 0
    for i in range(len(events)):
        if events[i].kind == Event.UNIT and events[i].call.kind == UnitCall.STOP:
            stops += 1
    assert_equal(stops, 0)
    var wants = Optional[String]()
    try:
        wants = Optional[String](readlink(s.rig.host_path(DEB_WANTS)))
    except:
        pass
    assert_true(_is_version(wants, DEB_UNIT))
    assert_false(s.rig.there("/units/hostkeeper.service"))
    assert_false(Bool(s.rig.placed_record().installer_of(HK)))
    assert_false(Bool(s.host.installed(HK)))
    assert_false(Bool(_installed(s)))
    assert_true(_is_version(s.current(), OLD))
    assert_false(Bool(s.layout().next()))
    assert_false(daemon.ctx.restart.requested())
    _ = s^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
