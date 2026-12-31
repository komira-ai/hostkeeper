# =============================================================================
# test_macos_jobs.mojo -- the launchd jobs `activate` of the `macos-pkg` installer enables and disables: the labels of the
# order's `run` are enabled, the labels the replaced version's `run` named that the order's does not are disabled, and a job no
# `run` named is never touched.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/macos_pkg/jobs.rs (under the same names).
#
# Deviations from the Rust: the launchctl calls are compared as lists of argument lists; the fake Mac's `Fault.output` takes the
# stderr text, where the Rust's `ToolOutput::exit` takes it as its one text.
#
# Not ported: nothing.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_launchd.label import Label

from hostkeeper_install.fakes_mac import Fault, FakePkg, IDENTIFIER, SERVICE
from hostkeeper_install.fakes_mac_rig import BOTH, Rig, home, installed, replaces, v1, v2
from hostkeeper_install.macos_activate import Replaced
from hostkeeper_install.outcome import Failure, Reason
from hostkeeper_install.tools import Tool


def _own_shape(version: String) -> FakePkg:
    """A version of the service that ships the plist of the job `svc` and names no `run`: the shape of hostkeeper's own
    package."""
    return FakePkg.standard(SERVICE, IDENTIFIER, version)


def _override_disabled(rig: Rig, label: String) raises:
    """Sets a `disable` override on `label`, as an earlier release's `activate` left it."""
    _ = rig.mac.run(Tool.LAUNCHCTL, ["disable", "system/" + label], 1)
    rig.mac.clear_calls()


def _enable_failure(rig: Rig, label: Label) raises -> Failure:
    """The failure `enable` ends with; raises when it succeeds."""
    try:
        rig.pkg().enable(label, 5)
    except e:
        return e.copy()
    raise Error("taken: enable succeeded")


# Proves an update over a kept version whose manifest named no `run`, both versions shipping the job's plist, runs no `launchctl
# disable` and leaves the job's override as it was. Catches an `activate` that disables every plist of the kept tree instead of
# the labels the kept version ran, which leaves a job disabled after a reboot.
def test_an_update_disables_no_job_the_previous_version_did_not_run() raises:
    var rig = Rig("jobs-own-shape")
    rig.mac.add(_own_shape("1.0"))
    var order1 = rig.order_run("1.0", List[String]())
    var dir1 = rig.stage(order1, "svc-1.0")
    _ = rig.activate(order1, dir1, None)
    _override_disabled(rig, SERVICE)
    rig.mac.add(_own_shape("2.0"))
    var order2 = rig.order_run("2.0", List[String]())
    var dir2 = rig.stage(order2, "svc-2.0")
    _ = rig.activate(order2, dir2, replaces(dir1, order1))
    assert_equal(len(rig.mac.calls_of(Tool.LAUNCHCTL)), 0)
    assert_false(rig.mac.enabled(SERVICE).value(), "the override stays")
    assert_equal(rig.read_at(home("VERSION")), "2.0")


# Proves a rollback of the same shape disables nothing either. Catches a rollback that disables the job of the version it rolls
# back from although that version's manifest ran none.
def test_a_rollback_disables_no_job_the_rolled_back_from_version_did_not_run() raises:
    var rig = Rig("jobs-own-shape-rollback")
    rig.mac.add(_own_shape("1.0"))
    var order1 = rig.order_run("1.0", List[String]())
    var dir1 = rig.stage(order1, "svc-1.0")
    _ = rig.activate(order1, dir1, None)
    rig.mac.add(_own_shape("2.0"))
    var order2 = rig.order_run("2.0", List[String]())
    var dir2 = rig.stage(order2, "svc-2.0")
    _ = rig.activate(order2, dir2, replaces(dir1, order1))
    rig.mac.clear_calls()
    _ = rig.activate(order1, dir1, replaces(dir2, order2))
    assert_equal(len(rig.mac.calls_of(Tool.LAUNCHCTL)), 0)
    assert_equal(rig.read_at(home("VERSION")), "1.0")


# Proves a label the previous version ran and the new one does not is never disabled while the new version still ships its
# plist: only `svc` is enabled, `svc.worker` keeps the override the previous activate gave it. Catches a job disabled because a
# `run` list left it out although its plist is still installed, the shape of the daemon's own job, which its manifest never runs.
def test_a_label_whose_plist_the_new_version_still_ships_is_never_disabled() raises:
    var rig = Rig("jobs-still-shipped")
    rig.mac.add(v1())
    var order1 = rig.order_run("1.0", BOTH())
    var dir1 = rig.stage(order1, "svc-1.0")
    _ = rig.activate(order1, dir1, None)
    rig.mac.add(v2().label("svc.worker"))
    var order2 = rig.order("2.0")
    var dir2 = rig.stage(order2, "svc-2.0")
    rig.mac.clear_calls()
    _ = rig.activate(order2, dir2, replaces(dir1, order1))
    assert_true(rig.exists("/Library/LaunchDaemons/svc.worker.plist"))
    assert_true(rig.mac.calls_of(Tool.LAUNCHCTL) == [["enable", "system/svc"]])
    assert_true(rig.mac.enabled("svc.worker").value())


# Proves a rollback disables the labels the version rolled back from ran and the previous version does not. Catches a rollback
# that leaves enabled the job only the rolled-back-from version ran.
def test_a_rollback_disables_what_the_rolled_back_from_version_ran_and_the_previous_does_not() raises:
    var rig = Rig("jobs-rollback")
    rig.mac.add(_own_shape("1.0"))
    var order1 = rig.order("1.0")
    var dir1 = rig.stage(order1, "svc-1.0")
    _ = rig.activate(order1, dir1, None)
    rig.mac.add(_own_shape("2.0").label("svc.worker"))
    var order2 = rig.order_run("2.0", BOTH())
    var dir2 = rig.stage(order2, "svc-2.0")
    _ = rig.activate(order2, dir2, replaces(dir1, order1))
    assert_true(rig.mac.enabled("svc.worker").value())
    rig.mac.clear_calls()
    _ = rig.activate(order1, dir1, replaces(dir2, order2))
    assert_true(rig.mac.calls_of(Tool.LAUNCHCTL) == [["enable", "system/svc"], ["disable", "system/svc.worker"]])
    assert_false(rig.mac.enabled("svc.worker").value())


# Proves an `activate` with nothing replaced disables nothing, though the host already holds a version whose run named a label
# this one's does not. Catches an `activate` with no `from` that disables a label it was never told the previous version ran.
def test_an_activate_with_nothing_replaced_disables_nothing() raises:
    var i = installed("jobs-no-from")
    var next = i.stage_v2()
    _ = i.rig.activate(next.order, next.dir, replaces(i.dir1, i.order1))
    i.rig.mac.clear_calls()
    _ = i.rig.activate(next.order, next.dir, None)
    assert_true(i.rig.mac.calls_of(Tool.LAUNCHCTL) == [["enable", "system/svc"]])


# Proves a label the replaced version's `run` names twice is disabled once. Catches a label listed twice being disabled twice.
def test_a_label_the_previous_run_names_twice_is_disabled_once() raises:
    var i = installed("jobs-twice")
    var next = i.stage_v2()
    var ran = List[Label]()
    ran.append(Label.parse("svc.worker"))
    ran.append(Label.parse("svc.worker"))
    i.rig.mac.clear_calls()
    _ = i.rig.activate(next.order, next.dir, Optional[Replaced](Replaced(i.dir1, ran^)))
    assert_true(i.rig.mac.calls_of(Tool.LAUNCHCTL) == [["enable", "system/svc"], ["disable", "system/svc.worker"]])


# Proves `enable` runs `launchctl enable system/<label>` alone, and that a `launchctl` that fails or cannot run is
# `installer_error` or `io_error` as in an `activate`. Catches an `enable` that runs other verbs or reports a launchctl failure
# as a success.
def test_enable_runs_launchctl_enable_for_the_label_and_reports_a_failure() raises:
    var rig = Rig("jobs-enable")
    var label = Label.parse("svc.worker")
    rig.pkg().enable(label, 5)
    assert_true(rig.mac.calls_of(Tool.LAUNCHCTL) == [["enable", "system/svc.worker"]])
    assert_true(rig.mac.enabled("svc.worker").value())
    rig.mac.fault(Tool.LAUNCHCTL, ["enable"], Fault.output(1, "", "no such service"))
    assert_true(_enable_failure(rig, label).reason() == Reason.INSTALLER_ERROR)
    var spawn = Rig("jobs-enable-spawn")
    spawn.mac.fault(Tool.LAUNCHCTL, ["enable"], Fault.spawn())
    assert_true(_enable_failure(spawn, label).reason() == Reason.IO_ERROR)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
