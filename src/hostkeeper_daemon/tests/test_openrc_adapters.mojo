# =============================================================================
# test_openrc_adapters.mojo -- the OpenRC adapters (`openrc_adapters`): the unit control's `rc-service` commands through the
# launcher it is given, each one child process of a `RunnerLauncher` over the fake command runner, and the observer's
# `rc-service <service> status` through the runner it is given, so that every argument vector, its deadline and how each end is
# read are seen without OpenRC.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/openrc_adapters.rs, all five tests:
# the_openrc_unit_control_runs_rc_service_for_each_call, an_rc_service_that_fails_is_an_error_naming_the_command,
# the_openrc_observer_reads_the_status_and_the_supervised_child,
# the_host_openrc_set_is_chosen_for_the_platform_and_waits_minutes and
# an_openrc_host_keeps_its_files_as_linux_with_no_console.
#
# Not ported: none whole; three assertions have nothing to look at in this build. `adapters.own_job.is_none()` (the launchd job
# of a Mac, step H29), `host_managed(PlatformKind::Openrc, ..).is_none()` (the Mac's managed preferences are `hostkeeper_daemon_mac.mac.host_managed()` and there is no such function for a Linux host) and
# the `managed_config` field of `HostFiles` are the Mac's and do not exist here; and `Adapters::for_platform` does not exist
# (three platforms are three types: the caller picks `openrc_adapters`, as `ports_openrc` does), so the host test builds the set
# `openrc_adapters` gives over the host's `rc-service` launcher and checks its kind and the daemon's own unit.
#
# Deviations from the Rust, all of the shape of the language: a deadline is milliseconds (the 7 s of the Rust `DEADLINE` is 7000)
# and the fake clock of the step launcher is `hostkeeper_steps.fakes.FakeClock`. An argument vector is compared as its words
# joined by a space.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config._text import same_optional
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.ports import ActiveState, CommandOutput, UnitState
from hostkeeper_observe.proc import ProcProbe
from hostkeeper_openrc.launcher import OpenrcLauncher, Runs
from hostkeeper_openrc.manager import OpenrcServiceManager
from hostkeeper_openrc.rc_service import RcService
from hostkeeper_placed.unit_control import UnitControl, UnitControlError
from hostkeeper_steps._sys import mkdir_p, write_private
from hostkeeper_steps.fakes import FakeClock
from hostkeeper_steps.step_log import NoLog

from hostkeeper_daemon.adapters import (
    Adapters,
    OPENRC_SERVICE,
    RC_SERVICE_DEADLINE_MS,
    RunnerLauncher,
    host_rc_service,
    openrc_adapters,
)
from hostkeeper_daemon.defaults import PKI_DIR
from hostkeeper_daemon.host_files import HostFiles
from hostkeeper_daemon.observer import SHOW_DEADLINE_MS
from hostkeeper_daemon.platform import HostPlatform, PlatformKind
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime DEADLINE_MS: UInt64 = 7000
"""How long each command of the unit control under test may run."""

comptime OpenrcSet = Adapters[
    OpenrcLauncher[FakeClock, NoLog],
    RcService[RunnerLauncher[FakeCommandRunner]],
    OpenrcServiceManager[FakeCommandRunner],
    ProcProbe,
]
"""The OpenRC set over the fake runners."""


# An end of a command with exit code `code` (none: a signal) and nothing printed.
def _exit(code: Optional[Int32]) -> CommandOutput:
    return CommandOutput(code, List[UInt8](), False)


# The OpenRC adapters of `platform`, the unit control over `rc`, each command bounded by `DEADLINE_MS`, the observer over `status`,
# the child pids under `run_dir`.
def _openrc(platform: HostPlatform, rc: FakeCommandRunner, status: FakeCommandRunner, run_dir: String) -> OpenrcSet:
    return openrc_adapters(
        platform,
        OpenrcLauncher[FakeClock, NoLog](run_dir + "/steps", "/proc", FakeClock(), NoLog(), UInt64(0), Runs()),
        RunnerLauncher[FakeCommandRunner](rc.copy(), DEADLINE_MS),
        status.copy(),
        run_dir,
    )


# Every command `runner` was asked to run, its words joined by a space, each checked to have the deadline `deadline_ms`.
def _assert_commands(runner: FakeCommandRunner, deadline_ms: UInt64, wanted: List[String]) raises:
    var calls = runner.calls()
    assert_equal(len(calls), len(wanted))
    for i in range(len(wanted)):
        assert_equal(Int(calls[i].deadline_ms), Int(deadline_ms), "the deadline of command " + String(i))
        assert_equal(String(" ").join(calls[i].argv), wanted[i])


def _reload[U: UnitControl](units: U) -> Optional[UnitControlError]:
    try:
        units.daemon_reload()
    except e:
        return Optional[UnitControlError](e^)
    return None


def _stop[U: UnitControl](units: U, unit: String) -> Optional[UnitControlError]:
    try:
        units.stop_unit(unit)
    except e:
        return Optional[UnitControlError](e^)
    return None


def _start[U: UnitControl](units: U, unit: String) -> Optional[UnitControlError]:
    try:
        units.start_unit(unit)
    except e:
        return Optional[UnitControlError](e^)
    return None


# `got` is the failure of `action` for `why`.
def _failed(got: Optional[UnitControlError], action: String, why: String) raises:
    assert_true(Bool(got), "the call failed: " + action)
    assert_equal(got.value(), UnitControlError(action, why))


# Proves an OpenRC set is OpenRC's and not another platform's (systemd's `systemctl` would fail on every call, and the observer
# would watch `hostkeeper.service`): the kind, the unit directory `/etc/init.d`, the daemon's own service `hostkeeper`;
# `daemon_reload` runs nothing, `stop_unit`, `start_unit` and `is_active` each run the one `rc-service` command that does it,
# within the launcher's deadline, and the observer's runner is not asked.
def test_the_openrc_unit_control_runs_rc_service_for_each_call() raises:
    var scratch = Scratch.new("openrc-adapters-units")
    var rc = FakeCommandRunner()
    for _ in range(3):
        rc.then(_exit(Optional[Int32](Int32(0))))
    var status = FakeCommandRunner()
    var adapters = _openrc(HostPlatform.openrc(), rc, status, scratch.path)
    assert_true(adapters.kind == PlatformKind.OPENRC)
    assert_equal(adapters.unit_dir, "/etc/init.d")
    assert_equal(adapters.own_unit, "hostkeeper")
    assert_equal(String(OPENRC_SERVICE), "hostkeeper")
    ref units = adapters.units

    assert_false(Bool(_reload(units)))
    assert_false(Bool(_stop(units, "web-a")))
    assert_false(Bool(_start(units, "web-b")))
    assert_true(units.is_active("web-b"))
    var wanted = List[String]()
    wanted.append("/sbin/rc-service web-a stop")
    wanted.append("/sbin/rc-service web-b start")
    wanted.append("/sbin/rc-service web-b status")
    _assert_commands(rc, DEADLINE_MS, wanted)
    assert_equal(len(status.calls()), 0)
    _ = scratch^


# Proves a failed `rc-service` is an error naming the command and why: an exit that is not 0 and an end by a signal; and `status`
# reads an exit 3 (a stopped service) as not active. Catches a failed `rc-service` read as done.
def test_an_rc_service_that_fails_is_an_error_naming_the_command() raises:
    var scratch = Scratch.new("openrc-adapters-fail")
    var rc = FakeCommandRunner()
    rc.then(_exit(Optional[Int32](Int32(1))))
    rc.then(_exit(Optional[Int32]()))
    rc.then(_exit(Optional[Int32](Int32(3))))
    var units = _openrc(HostPlatform.openrc(), rc, FakeCommandRunner(), scratch.path).units.copy()
    _failed(_stop(units, "web-a"), "/sbin/rc-service web-a stop", "exit status 1")
    _failed(_start(units, "web-a"), "/sbin/rc-service web-a start", "ended by a signal")
    # `rc-service status` exits 3 for a stopped service.
    assert_false(units.is_active("web-a"))
    _ = scratch^


# Proves the observer asks OpenRC through its own runner and looks for init scripts in the platform's unit directory: a service
# with a script there is asked `rc-service <service> status` through the observer's runner within the observer's deadline, and its
# main process is the child supervise-daemon runs; one without a script is not found, and nothing is run. Catches an observer that
# asks OpenRC through the unit control's launcher (bounded by minutes) or looks for init scripts elsewhere.
def test_the_openrc_observer_reads_the_status_and_the_supervised_child() raises:
    var scratch = Scratch.new("openrc-adapters-observer")
    var init = scratch.join("init.d")
    mkdir_p(init)
    write_private(init + "/hostkeeper", String("#!/sbin/openrc-run\n").as_bytes())
    var options = scratch.join("options/hostkeeper")
    mkdir_p(options)
    write_private(options + "/child_pid", String("4242\n").as_bytes())
    var platform = HostPlatform.openrc()
    platform.unit_dir = init
    var rc = FakeCommandRunner()
    var status = FakeCommandRunner()
    status.then(_exit(Optional[Int32](Int32(0))))
    var adapters = _openrc(platform, rc, status, scratch.path)

    assert_equal(
        adapters.manager.unit_state("hostkeeper"),
        UnitState(ActiveState.ACTIVE, "started", Optional[UInt32](UInt32(4242)), None),
    )
    assert_equal(
        adapters.manager.unit_state("web"),
        UnitState(ActiveState.NOT_FOUND, "no init script", Optional[UInt32](), None),
    )
    var wanted = List[String]()
    wanted.append("/sbin/rc-service hostkeeper status")
    _assert_commands(status, SHOW_DEADLINE_MS, wanted)
    assert_equal(len(rc.calls()), 0)
    _ = scratch^


# Proves the host's `rc-service` launcher waits `RC_SERVICE_DEADLINE_MS`, minutes, and the OpenRC set over it is OpenRC's. Catches
# a host launcher bounded tighter than an OpenRC start that waits for the daemon's readiness, or a stop that waits for
# supervise-daemon's kill.
def test_the_host_openrc_set_is_chosen_for_the_platform_and_waits_minutes() raises:
    assert_equal(Int(host_rc_service().deadline_ms()), Int(RC_SERVICE_DEADLINE_MS))
    assert_true(RC_SERVICE_DEADLINE_MS > UInt64(2 * 90 * 1000))
    var scratch = Scratch.new("openrc-adapters-host")
    var adapters = openrc_adapters(
        HostPlatform.openrc(),
        OpenrcLauncher[FakeClock, NoLog](scratch.join("steps"), "/proc", FakeClock(), NoLog(), UInt64(0), Runs()),
        host_rc_service(),
        FakeCommandRunner(),
        scratch.path,
    )
    assert_true(adapters.kind == PlatformKind.OPENRC)
    assert_equal(adapters.own_unit, "hostkeeper")
    _ = scratch^


# Proves an OpenRC host keeps its files as Linux does, with no console (busybox's getty reads no issue directory and has no
# `--reload`): no console, the Linux host's repositories directory and the pki directory `PKI_DIR`. Catches an OpenRC host
# configured as another platform.
def test_an_openrc_host_keeps_its_files_as_linux_with_no_console() raises:
    var linux = HostFiles.for_platform(PlatformKind.LINUX)
    var rc = HostFiles.for_platform(PlatformKind.OPENRC)
    assert_false(Bool(rc.console))
    assert_true(same_optional(rc.repositories, linux.repositories))
    assert_equal(rc.pki, linux.pki)
    assert_equal(rc.pki, String(PKI_DIR))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
