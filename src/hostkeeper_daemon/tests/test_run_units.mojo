# =============================================================================
# test_run_units.mojo -- what the daemon's start does around the package manager's host: it removes the `policy-rc.d` file a
# killed run left, and starts the run units of apt services that no enablement link starts (packages-native.md, the units of a
# package).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/run_units.rs, whole (9 tests):
# a_run_unit_with_no_install_section_is_started_at_cutover_and_at_every_start,
# a_run_unit_with_an_install_section_is_left_to_systemd_at_start,
# the_start_removes_a_stale_policy_rc_d_of_ours_and_keeps_a_foreign_one,
# a_run_unit_that_cannot_be_started_is_an_alert_and_the_start_goes_on,
# a_current_version_of_another_installer_is_left_alone,
# a_policy_file_that_cannot_be_looked_at_is_an_alert_and_the_start_goes_on,
# a_restart_starts_no_unit_of_a_hooked_service_beside_the_instance_that_serves,
# a_start_after_a_reboot_brings_up_exactly_one_instance_of_a_hooked_service and
# a_hooked_service_with_no_boot_step_still_has_its_unlinked_unit_started.
# Not ported: none. The two tests the Rust runs on Linux alone are ported whole (this package runs on Linux).
#
# The Rust `RestoringLauncher` (a step launcher that answers every step as the rig's does and, at the boot step `restore`, brings
# up the instance its marker names) is `_RestoringLauncher` here, and the `Ports { launcher: .., ..apt.ports() }` it is given to is
# `_RestoringPorts`: the harness's `TestPorts` has the scripted launcher as its one launcher type, and a hook cannot see a boot
# step, so the daemon runs on ports of this file whose every other port is the apt rig's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.announce import Announcement
from hostkeeper_install.fakes_apt import Deb
from hostkeeper_install.repository_policy import POLICY_RC_D, TEXT
from hostkeeper_observe.observer import Observer
from hostkeeper_placed.fakes import FakeUnitControl
from hostkeeper_proto.agent import Order
from hostkeeper_proto.release import Hook, Manifest
from hostkeeper_steps._sys import join, mkdir_p, read_text, symlink, unlink_if_there, write_private
from hostkeeper_steps.fakes import linux_only_here
from hostkeeper_steps.launcher import AdditiveCall, LaunchError, StepCall, StepExit, StepLauncher, ToolCall, ToolExit

from hostkeeper_daemon.boot_types import BootReport, BootStep, Stage
from hostkeeper_daemon.ports import DaemonPorts, Placement
from hostkeeper_daemon.repository_ports import RepositoryPorts, parent_path
from hostkeeper_daemon.run_units import clear_policy_rc_d, start_run_units
from hostkeeper_daemon.start import Started, startup
from hostkeeper_daemon.target import write as write_target
from hostkeeper_daemon.testing_apt import (
    APT_SERVICE,
    HOOK_PROGRAM,
    UNIT,
    StdApt,
    apt_entry,
    hooked_entry,
    hooked_package,
    manifest,
    package,
    unit_calls,
    unlinked_package,
)
from hostkeeper_daemon.testing_assert import alerting, lines, succeeded
from hostkeeper_daemon.testing_launcher import AptHook, ScriptedLauncher
from hostkeeper_daemon.testing_orders import install_order, own_version, with_entry
from hostkeeper_daemon.testing_ports import TestPorts

comptime Ported = TestPorts[AptHook]
"""The ports of the apt rig."""

comptime RESTORE = "restore"
"""The step the hooked service's manifest names as its `boot` step, as tierstore's names `restore`."""


# The start of the daemon on `apt`'s rig, as a restart of the daemon.
def _restart(apt: StdApt) raises -> Started[Ported]:
    return startup(apt.rig.settings(), apt.ports(), own_version())


# Where the rig's host root holds the `policy-rc.d` file.
def _policy_file(apt: StdApt) -> String:
    return join(apt.rig.dir.path, POLICY_RC_D)


# The order to install `version` from `package_version`, pinned to `pin`.
def _install_of(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    return with_entry(install_order(APT_SERVICE, version, pin, order_try), apt_entry(package_version, pin))


def _stage_index(stages: List[Stage], stage: Stage) -> Int:
    for i in range(len(stages)):
        if stages[i] == stage:
            return i
    return -1


def _has_call(calls: List[String], wanted: String) -> Bool:
    for i in range(len(calls)):
        if calls[i] == wanted:
            return True
    return False


def _assert_names(got: List[String], wanted: List[String]) raises:
    assert_equal(len(got), len(wanted), String(len(got)) + " names, not " + String(len(wanted)))
    for i in range(len(wanted)):
        assert_equal(got[i], wanted[i])


def _names(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _start_of(unit: String) -> String:
    return "start " + unit


def _said(log: List[String]) -> String:
    var out = String()
    for i in range(len(log)):
        if i > 0:
            out += "\n"
        out += log[i]
    return out^


# Proves a run unit whose unit file has no `[Install]` section is started by hostkeeper at the cutover of its install (the
# built-in steps), and started again by the start pass of a daemon restart, in the `StartRunUnits` stage before the `boot` steps.
# Catches a unit nothing starts after a reboot because the package enables nothing.
def test_a_run_unit_with_no_install_section_is_started_at_cutover_and_at_every_start() raises:
    var apt = StdApt.new("run-units-unlinked")
    var one = apt.publish(unlinked_package("1.0.0-1"))
    var daemon = apt.daemon()
    assert_equal(daemon.order(_install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    assert_true(_has_call(unit_calls(apt), _start_of(UNIT)), "the cutover starts it")
    _ = daemon^

    apt.rig.placed_log.log().clear()
    var started = _restart(apt)
    _assert_names(unit_calls(apt), _names(_start_of(UNIT)))
    var stages = started.boot_report().stages.copy()
    var at_start = _stage_index(stages, Stage.START_RUN_UNITS)
    var at_boot = _stage_index(stages, Stage.BOOT_STEPS)
    assert_true(at_start >= 0 and at_boot >= 0, "both stages ran")
    assert_true(at_start < at_boot, "the run units start before the boot steps")
    started^.end()


# Proves a run unit whose unit file has an `[Install]` target (so the installer links it for systemd) is not started by the start
# pass. Catches a start pass that restarts what systemd already starts at boot.
def test_a_run_unit_with_an_install_section_is_left_to_systemd_at_start() raises:
    var apt = StdApt.new("run-units-linked")
    var one = apt.publish(package("1.0.0-1"))
    var daemon = apt.daemon()
    assert_equal(daemon.order(_install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    _ = daemon^

    apt.rig.placed_log.log().clear()
    var started = _restart(apt)
    assert_equal(len(unit_calls(apt)), 0)
    assert_true(_stage_index(started.boot_report().stages, Stage.START_RUN_UNITS) >= 0, "the stage ran")
    started^.end()


# Proves the start removes a `policy-rc.d` file that is byte-equal to the one hostkeeper writes (a killed run left it), in the
# `ClearPolicyRcD` stage right after the registration socket, and keeps one an operator wrote. Catches a stale policy file that
# keeps every service from starting after a package-manager run was killed, or a start that deletes the host's own policy.
def test_the_start_removes_a_stale_policy_rc_d_of_ours_and_keeps_a_foreign_one() raises:
    var apt = StdApt.new("run-units-policy")
    var file = _policy_file(apt)
    mkdir_p(parent_path(file))
    write_private(file, String(TEXT).as_bytes())
    var started = _restart(apt)
    assert_false(Bool(_read_or_none(file)), "the stale file is removed")
    var stages = started.boot_report().stages.copy()
    assert_true(len(stages) >= 2, "two stages ran")
    assert_true(stages[0] == Stage.UNLINK_REGISTRATION_SOCKET, "the registration socket first")
    assert_true(stages[1] == Stage.CLEAR_POLICY_RC_D, "the policy file next")
    started^.end()

    _ = unlink_if_there(file)
    write_private(file, String("#!/bin/sh\nexit 0\n").as_bytes())
    var again = _restart(apt)
    assert_equal(read_text(file), "#!/bin/sh\nexit 0\n")
    again^.end()
    _ = apt^


# The text of `path`, none when nothing is there.
def _read_or_none(path: String) -> Optional[String]:
    try:
        return Optional[String](read_text(path))
    except:
        return Optional[String]()


# Proves a run unit that cannot be started is an alert naming the service and the unit, and that the start pass still records its
# stage and goes on. Catches a failed start that stops the daemon's start, or one that no alert reports.
def test_a_run_unit_that_cannot_be_started_is_an_alert_and_the_start_goes_on() raises:
    var apt = StdApt.new("run-units-failing")
    var one = apt.publish(unlinked_package("1.0.0-1"))
    var pair = alerting(apt.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    assert_equal(daemon.order(_install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    apt.rig.units.fail_start(UNIT)
    var report = BootReport()
    start_run_units(daemon.ctx, report)
    assert_equal(len(report.stages), 1)
    assert_true(report.stages[0] == Stage.START_RUN_UNITS, "the stage is recorded")
    var said = _said(lines(log))
    assert_true("service=web unit=" + String(UNIT) + ": it could not be started" in said, said)
    _ = apt^


# Proves the start pass starts nothing of a `current` version staged by another installer than `apt`, even when its tree gives a
# run unit no link. Catches a start pass that starts the units of a `macos-pkg` version (launchd loads them) or of an archive
# version.
def test_a_current_version_of_another_installer_is_left_alone() raises:
    var apt = StdApt.new("run-units-other-installer")
    var service_dir = join(apt.rig.packages_dir, "web")
    var dir = join(service_dir, "1.0.0")
    mkdir_p(join(dir, "tree"))
    var entry = apt_entry("1.0.0-1", "unused")
    entry.installer = "macos-pkg"
    var made = manifest()
    entry.manifest = Optional[Manifest](made^)
    write_target(dir, entry)
    symlink("1.0.0", join(service_dir, "current"))
    var report = BootReport()
    var daemon = apt.daemon()
    start_run_units(daemon.ctx, report)
    assert_equal(len(unit_calls(apt)), 0)


# Proves a `policy-rc.d` that cannot be looked at (its directory is a file) is an alert, and that the stage is still recorded and
# the start goes on. Catches a start that stops at an unreadable policy file, or one whose failure no alert says.
def test_a_policy_file_that_cannot_be_looked_at_is_an_alert_and_the_start_goes_on() raises:
    var apt = StdApt.new("run-units-policy-unreadable")
    var file = _policy_file(apt)
    var sbin = parent_path(file)
    mkdir_p(parent_path(sbin))
    write_private(sbin, String("not a directory").as_bytes())
    var pair = alerting(apt.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var report = BootReport()
    clear_policy_rc_d(daemon.ctx, report)
    assert_equal(len(report.stages), 1)
    assert_true(report.stages[0] == Stage.CLEAR_POLICY_RC_D, "the stage is recorded")
    var said = _said(lines(log))
    assert_true("the stale policy-rc.d could not be removed" in said, said)
    _ = apt^


# The two instances of the hooked service's template, as tierstore runs `tierstore@a` and `tierstore@b`: the hook alternates
# between them, and only one serves at a time.
def _instance(which: Int) -> String:
    if which == 0:
        return "web@a.service"
    return "web@b.service"


# The hooked package at `version` whose one unit file is the template `web@.service`, wanted by `multi-user.target`: the tree has
# no file of either instance's own name.
def _pair_package(version: String) -> Deb:
    return (
        hooked_package(version)
        .without("usr/lib/systemd/system/" + String(UNIT))
        .file(
            "usr/lib/systemd/system/web@.service",
            0o644,
            "[Unit]\nDescription=web %i\n[Service]\nExecStart=/usr/bin/web\n[Install]\nWantedBy=multi-user.target\n",
        )
    )


# Installs `deb` as version 1.0.0 of the service, whose entry has a hook, runs `run` and names `boot` as its boot step; then
# leaves no unit active and forgets every call so far.
def _install_hooked_with(apt: StdApt, var deb: Deb, run: List[String], boot: Optional[String]) raises:
    var pin = apt.publish(deb^)
    var command = _names("/" + String(HOOK_PROGRAM), "update-hook")
    var entry = hooked_entry("1.0.0-1", pin, command)
    var made = entry.manifest.take()
    made.run = run.copy()
    var hook = made.hook.take()
    hook.boot = boot.copy()
    made.hook = Optional[Hook](hook^)
    entry.manifest = Optional[Manifest](made^)
    var order = with_entry(install_order(APT_SERVICE, "1.0.0", pin, 1), entry)
    var daemon = apt.daemon()
    assert_equal(daemon.order(order), succeeded())
    var active = apt.rig.units.active()
    for i in range(len(active)):
        apt.rig.units.stop_unit(active[i])
    apt.rig.placed_log.log().clear()


# Proves a restart of the daemon starts no unit of a service whose hook names a `boot` step, whichever instance of its template
# serves: with `web@b` active the start pass leaves `web@a` stopped, and with `web@a` active it leaves `web@b` stopped, so the
# serving instance is never handed over. Catches a restart of the daemon that starts the idle instance of tierstore's pair, which
# then takes the listening sockets over from the one that serves, at every restart.
def test_a_restart_starts_no_unit_of_a_hooked_service_beside_the_instance_that_serves() raises:
    if linux_only_here("a restart beside the serving instance", "a Mac takes only launchd labels as run entries, and a systemd template instance such as web@a.service has an at sign, which no label holds"):
        return
    for r in range(2):
        var serving = _instance(1 - r)
        var idle = _instance(r)
        var apt = StdApt.new("run-units-hooked-pair-" + String(r))
        _install_hooked_with(
            apt, _pair_package("1.0.0-1"), _names(_instance(0), _instance(1)), Optional[String](String(RESTORE))
        )
        apt.rig.units.set_active(serving)

        var started = _restart(apt)

        assert_equal(len(unit_calls(apt)), 0, idle + " is left stopped")
        _assert_names(apt.rig.units.active(), _names(serving))
        assert_true(_stage_index(started.boot_report().stages, Stage.START_RUN_UNITS) >= 0, "the stage ran")
        started^.end()


# A step launcher that answers every step as `inner` does and, at the boot step `restore`, does what tierstore's `restore` does
# after a reboot: when neither instance is active, it brings up the one its marker names, `web@b`, and otherwise leaves the units
# as they are.
struct _RestoringLauncher(StepLauncher, Copyable, Movable):
    var inner: ScriptedLauncher[AptHook]
    var units: FakeUnitControl

    def __init__(out self, var inner: ScriptedLauncher[AptHook], var units: FakeUnitControl):
        self.inner = inner^
        self.units = units^

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        return self.inner.run(call)

    def stop(self, unit: String) raises LaunchError:
        self.inner.stop(unit)

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        var active = self.units.active()
        var none_active = True
        for i in range(len(active)):
            if active[i] == _instance(0) or active[i] == _instance(1):
                none_active = False
        if call.step == RESTORE and none_active:
            self.units.set_active(_instance(1))
        return self.inner.run_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        return self.inner.run_tool(call)


# The ports of the apt rig, but for the launcher: `_RestoringLauncher` over the rig's own.
struct _RestoringPorts(DaemonPorts, Copyable, Movable):
    comptime Launcher = _RestoringLauncher
    comptime Clock = Ported.Clock
    comptime Files = Ported.Files
    comptime Units = Ported.Units
    comptime Fetch = Ported.Fetch
    comptime Pruner = Ported.Pruner
    comptime Point = Ported.Point
    comptime Manager = Ported.Manager
    comptime Process = Ported.Process
    comptime Health = Ported.Health
    comptime Expected = Ported.Expected

    var ports: Ported
    var launcher: _RestoringLauncher

    def __init__(out self, var ports: Ported, var launcher: _RestoringLauncher):
        self.ports = ports^
        self.launcher = launcher^

    def launcher_port(self) -> Self.Launcher:
        return self.launcher.copy()

    def clock_port(self) -> Self.Clock:
        return self.ports.clock_port()

    def placement_port(self) -> Placement[Self.Files]:
        return self.ports.placement_port()

    def units_port(self) -> Self.Units:
        return self.ports.units_port()

    def packages_port(self) -> Self.Fetch:
        return self.ports.packages_port()

    def prune_port(self) -> Self.Pruner:
        return self.ports.prune_port()

    def lock_point_port(self) -> Self.Point:
        return self.ports.lock_point_port()

    def observer_port(self) -> Observer[Self.Manager, Self.Process, Self.Health, Self.Expected]:
        return self.ports.observer_port()

    def deadman_port(self) -> Optional[UInt64]:
        return self.ports.deadman_port()

    def announcement_port(self) -> Announcement:
        return self.ports.announcement_port()

    def repository_port(self) -> RepositoryPorts:
        return self.ports.repository_port()


# Proves the start after a reboot, when no instance of the hooked service's template is active, ends with exactly one instance up,
# the one the hook's `boot` step brings up: the start pass starts neither instance itself, and the boot step runs and succeeds.
# Catches a start pass that brings both instances up at a boot (the later one takes the sockets over and the earlier one drains),
# or a fix that leaves the hooked service down after a reboot because its boot step no longer runs.
def test_a_start_after_a_reboot_brings_up_exactly_one_instance_of_a_hooked_service() raises:
    if linux_only_here("a start after a reboot", "a Mac takes only launchd labels as run entries, and a systemd template instance such as web@a.service has an at sign, which no label holds"):
        return
    var apt = StdApt.new("run-units-hooked-reboot")
    _install_hooked_with(
        apt, _pair_package("1.0.0-1"), _names(_instance(0), _instance(1)), Optional[String](String(RESTORE))
    )
    var ports = _RestoringPorts(apt.ports(), _RestoringLauncher(apt.rig.launcher.copy(), apt.rig.units.copy()))

    var started = startup(apt.rig.settings(), ports^, own_version())

    assert_equal(len(unit_calls(apt)), 0, "the start pass starts no instance")
    _assert_names(apt.rig.units.active(), _names(_instance(1)))
    var boot = started.boot_report().services.of(APT_SERVICE).boot_step.copy()
    assert_equal(boot, BootStep.succeeded())
    started^.end()


# Proves a service whose hook names no `boot` step still has its run unit that no link starts started at a restart of the daemon:
# nothing else would start it after a reboot. Catches a rule that skips every service with a hook command, and so leaves the
# unlinked unit of a hooked service with no boot step down after a reboot.
def test_a_hooked_service_with_no_boot_step_still_has_its_unlinked_unit_started() raises:
    var apt = StdApt.new("run-units-hooked-no-boot")
    var deb = hooked_package("1.0.0-1").file(
        "usr/lib/systemd/system/" + String(UNIT),
        0o644,
        "[Unit]\nDescription=web\n[Service]\nExecStart=/usr/bin/web\n",
    )
    _install_hooked_with(apt, deb^, _names(UNIT), Optional[String]())

    var started = _restart(apt)

    _assert_names(unit_calls(apt), _names(_start_of(UNIT)))
    started^.end()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
