# =============================================================================
# adapters.mojo -- the host's adapters, chosen by its platform (design section 5.9: only what is behind these ports differs
# between hosts).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/adapters.rs for the Linux and OpenRC hosts:
#
#   - Linux: steps as transient systemd units (`SystemdLauncher`), the unit control over `systemctl` (`Systemctl`, each command a
#     child process through `RunnerLauncher`), the observer over `systemctl` and `/proc`, and the units under `/etc/systemd/system`;
#   - macOS: steps as launchd jobs (`LaunchdLauncher`), the unit control and the observer over `launchctl` (`LaunchdUnitControl`,
#     `LaunchdServiceManager`), process identity from `ps` and `proc_pidpath` (`LaunchdProcessProbe`), and the plists under
#     `/Library/LaunchDaemons`; the daemon's own job is `dev.hostkeeper.hostkeeper`;
#   - OpenRC (an Alpine host): steps as child process groups of the daemon (`OpenrcLauncher`), the unit control over `rc-service`
#     (`RcService`, each command a child process through `RunnerLauncher`), the observer over `rc-service <service> status`,
#     supervise-daemon's child pid (`OpenrcServiceManager`) and `/proc`, and the unit directory `/etc/init.d`.
#
# Each set also names the unit the daemon itself runs as (`hostkeeper.service`, or the OpenRC service `hostkeeper`), which the
# observer watches as the service `hostkeeper`. The host's clock is chosen here too (`host_clock`): the kernel's monotonic clock
# under the boot id of the system the daemon runs on.
#
# `linux_adapters` takes the launcher its unit control runs `systemctl` through, and `openrc_adapters` the launcher of its
# `rc-service` and the runner of its observer's, so their commands are measured against fakes; `host_systemctl` and
# `host_rc_service` are the host's.
#
# Deviations from the Rust:
#   * Rust's `Adapters` holds trait objects; here `Adapters` has a type parameter for each port, and there is no `for_platform`
#     (three platforms are three types): the caller checks the platform with `platform.check_supported` and calls
#     `linux_adapters` or `openrc_adapters`, which is what `ports_systemd` and `ports_openrc` do.
#   * The macOS set is `mac_adapters` (the Rust `Adapters::macos`), generic over the `Launchctl` of the steps and the unit control,
#     the `Launchctl` of the observer's `print`, the runner of `ps` and `sysctl`, and the pace of the steps, so it is measured
#     against fakes; `host_mac_adapters` (the Rust `host_macos`) is the host's. A build for another platform refuses to start on
#     a Mac: `platform.check_supported`.
#   * `host_claims` and `host_managed` are `hostkeeper_daemon_mac.mac.host_mac_claims()` and `host_managed()`: the platform is a type
#     here, so a Linux host has no such function (the Rust's `None` for it) and the Mac's give the enroller its claims and the managed
#     preferences' file; the daemon has no enroller to take them yet.
#   * Not ported: the `own_job` field (the check of the daemon's own launchd job, `crate::own_job`). `unload_wait` is the two arguments of `LaunchdUnitControl`: the host's clock and
#     `settings.launchd_unload_secs`.
#   * A deadline is milliseconds (`UInt64`), as every command runner of the packages is given it.
#   * `RunnerLauncher`'s accessor is `deadline_ms()` over a private field.
# =============================================================================

from hostkeeper_observe.command import ProcessRunner
from hostkeeper_observe.ports import CommandOutput, CommandRunner, ProcessProbe, ServiceManager
from hostkeeper_observe.proc import ProcProbe
from hostkeeper_observe.systemd import SystemdManager
from hostkeeper_openrc.launcher import OpenrcLauncher
from hostkeeper_openrc.manager import OpenrcServiceManager
from hostkeeper_launchd.bootid import SysctlBootId
from hostkeeper_launchd.label import Label
from hostkeeper_launchd.launcher import LAUNCHCTL_DEADLINE_MS, LaunchdLauncher, Pace, STEP_JOBS_DIR, SystemPace
from hostkeeper_launchd.launchctl import Launchctl, LaunchctlProcess
from hostkeeper_launchd.manager import LaunchdServiceManager
from hostkeeper_launchd.procid import LaunchdProcessProbe, MacPidInfo, StdFileIdentity
from hostkeeper_launchd.unit_control import LaunchdUnitControl
from hostkeeper_openrc.rc_service import RcService
from hostkeeper_placed.unit_control import CommandLauncher, LaunchError as PlacedLaunchError, Systemctl, UnitControl
from hostkeeper_steps.clock import ProcBootId, SystemClock
from hostkeeper_steps.launcher import StepLauncher
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.step_log import NoLog

from hostkeeper_daemon.hook_log import StderrLog
from hostkeeper_daemon.observer import SHOW_DEADLINE_MS, SHOW_OUTPUT_CAP, proc_probe, systemd_manager
from hostkeeper_daemon.platform import HostPlatform, PlatformKind
from hostkeeper_daemon.systemd_launcher import SystemdLauncher
from hostkeeper_daemon.systemd_spawn import SystemdRunProcess

comptime MAIN_UNIT = "hostkeeper.service"
"""The daemon's own unit on Linux."""
comptime OPENRC_SERVICE = "hostkeeper"
"""The OpenRC service the daemon runs as: the init script `/etc/init.d/hostkeeper` of its Alpine package."""
comptime LAUNCHCTL_DEADLINE: UInt64 = LAUNCHCTL_DEADLINE_MS
"""How long one `launchctl` command of the Mac's unit control may run: `bootout` waits for the job's process to end, up to launchd's
exit timeout (the Rust `LAUNCHCTL_DEADLINE`, 60 s). It can also exit while launchd still holds the job, which the unit control's
stop then waits out on its own (`--launchd-unload-secs`)."""
comptime PRINT_DEADLINE_MS: UInt64 = 5_000
"""How long one `launchctl print` of the observer's service manager (and `launchctl print-disabled`) may run (the Rust
`PRINT_DEADLINE`)."""
comptime SYSTEMCTL_DEADLINE_MS: UInt64 = 300_000
"""How long one `systemctl` command of the Linux unit control may run: `stop` and `start` wait for their job, which systemd ends
by default within 90 s (`DefaultTimeoutStartSec=`, `DefaultTimeoutStopSec=`) and a unit may set longer. A command still running
then is killed; the job it queued goes on in systemd."""
comptime SYSTEMCTL_OUTPUT_CAP: Int = 4 * 1024
"""How much of a `systemctl` command's standard output the Linux unit control reads: it judges the exit alone."""
comptime RC_SERVICE_DEADLINE_MS: UInt64 = 300_000
"""How long one `rc-service` command of the OpenRC unit control may run: `stop` waits for supervise-daemon, whose stop sends
`SIGTERM` and, five seconds later, `SIGKILL`, and `start` for whatever the service's script waits for after its start (a
`start_post`, or supervise-daemon's wait for a readiness notice). A command still running then is killed; what it asked of OpenRC
goes on."""


struct RunnerLauncher[R: CommandRunner](CommandLauncher, Copyable, Movable):
    """A `CommandLauncher` over a `CommandRunner`: each command a child process the runner waits for at most its deadline. Exit 0
    is success; another exit code is `LaunchError.exit` with that code, and an end by a signal or a run that failed (the program
    not started, the deadline passed) is `LaunchError.failed` saying which. The child runs as the daemon does, as root, with its
    environment less the variables systemd set for the daemon's own process (`hostkeeper_observe.command`)."""

    var runner: Self.R
    """Runs each command."""
    var _deadline_ms: UInt64

    def __init__(out self, var runner: Self.R, deadline_ms: UInt64):
        """Runs each command through `runner`, waiting at most `deadline_ms` milliseconds for it."""
        self.runner = runner^
        self._deadline_ms = deadline_ms

    def deadline_ms(self) -> UInt64:
        """How long each command may run, in milliseconds."""
        return self._deadline_ms

    def run(self, argv: List[String]) raises PlacedLaunchError:
        var output: CommandOutput
        try:
            output = self.runner.run(argv, self._deadline_ms)
        except e:
            raise PlacedLaunchError.failed(String(e))
        if output.exit_code:
            var code = Int(output.exit_code.value())
            if code == 0:
                return
            raise PlacedLaunchError.exit(code)
        raise PlacedLaunchError.failed("ended by a signal")


def host_systemctl() -> RunnerLauncher[ProcessRunner]:
    """The host's launcher of the Linux unit control: `systemctl` as a child process, its output read to `SYSTEMCTL_OUTPUT_CAP`,
    each command bounded by `SYSTEMCTL_DEADLINE_MS`."""
    return RunnerLauncher[ProcessRunner](ProcessRunner(SYSTEMCTL_OUTPUT_CAP), SYSTEMCTL_DEADLINE_MS)


def host_rc_service() -> RunnerLauncher[ProcessRunner]:
    """The host's launcher of the OpenRC unit control: `rc-service` as a child process, its output read to
    `SYSTEMCTL_OUTPUT_CAP`, each command bounded by `RC_SERVICE_DEADLINE_MS`."""
    return RunnerLauncher[ProcessRunner](ProcessRunner(SYSTEMCTL_OUTPUT_CAP), RC_SERVICE_DEADLINE_MS)


struct Adapters[L: StepLauncher, U: UnitControl, M: ServiceManager, P: ProcessProbe](Copyable, Movable):
    """What differs between the platforms, as ports."""

    var kind: PlatformKind
    """The platform these are for."""
    var launcher: Self.L
    """Runs each hook step."""
    var units: Self.U
    """Stops, starts and asks after a service's units."""
    var unit_dir: String
    """Where the units of a service are linked."""
    var manager: Self.M
    """The observer's service manager."""
    var process: Self.P
    """The observer's process probe."""
    var own_unit: String
    """The unit the daemon itself runs as, which the observer watches as the service `hostkeeper` (`observer.OwnService`):
    `MAIN_UNIT` on Linux, `OPENRC_SERVICE` under OpenRC."""

    def __init__(
        out self,
        kind: PlatformKind,
        var launcher: Self.L,
        var units: Self.U,
        unit_dir: String,
        var manager: Self.M,
        var process: Self.P,
        own_unit: String,
    ):
        self.kind = kind
        self.launcher = launcher^
        self.units = units^
        self.unit_dir = unit_dir.copy()
        self.manager = manager^
        self.process = process^
        self.own_unit = own_unit.copy()


comptime LinuxAdapters[CL: CommandLauncher] = Adapters[
    SystemdLauncher[SystemdRunProcess, StderrLog], Systemctl[CL], SystemdManager[ProcessRunner], ProcProbe
]
"""The Linux set, whose unit control runs `systemctl` through a launcher of type `CL`."""


def linux_adapters[CL: CommandLauncher](platform: HostPlatform, var systemctl: CL) -> LinuxAdapters[CL]:
    """The Linux set, the units under `platform`'s unit directory, the unit control running each of its `systemctl` commands
    through `systemctl`."""
    return LinuxAdapters[CL](
        PlatformKind.LINUX,
        SystemdLauncher[SystemdRunProcess, NoLog].system().with_log(StderrLog()),
        Systemctl[CL](systemctl),
        platform.unit_dir,
        systemd_manager(),
        proc_probe(),
        String(MAIN_UNIT),
    )


def openrc_adapters[
    S: StepLauncher, CL: CommandLauncher, R: CommandRunner
](
    platform: HostPlatform, var launcher: S, var rc_service: CL, var status: R, run_dir: String
) -> Adapters[S, RcService[CL], OpenrcServiceManager[R], ProcProbe]:
    """The OpenRC set over the ports given: `launcher` runs the steps, `rc_service` the unit control's commands (with
    `RC_SERVICE_DEADLINE_MS` on a host), `status` the observer's `rc-service <service> status` (each for at most the observer's
    deadline), whose init scripts are in the unit directory of `platform` and whose child pids are under `run_dir`
    (`OPENRC_RUN_DIR` on a host). The process probe is the Linux one, over `/proc`."""
    return Adapters[S, RcService[CL], OpenrcServiceManager[R], ProcProbe](
        PlatformKind.OPENRC,
        launcher^,
        RcService[CL](rc_service),
        platform.unit_dir,
        OpenrcServiceManager[R](status^, SHOW_DEADLINE_MS, platform.unit_dir, run_dir),
        proc_probe(),
        String(OPENRC_SERVICE),
    )


def host_openrc_launcher() -> OpenrcLauncher[SystemClock[ProcBootId], StderrLog]:
    """The launcher of an OpenRC host: the steps as process groups of the daemon, the hook's log to the daemon's standard error."""
    return OpenrcLauncher[SystemClock[ProcBootId], NoLog].system().with_log(StderrLog())


def host_boot_id() -> ProcBootId:
    """The boot id of Linux: the kernel's `boot_id` file."""
    return ProcBootId.host()


def host_clock() -> SystemClock[ProcBootId]:
    """The host's clock: the kernel's monotonic clock, under the boot id of the system the daemon runs on (`host_boot_id`)."""
    return SystemClock[ProcBootId](host_boot_id())


comptime MacClock[R: CommandRunner] = SystemClock[SysctlBootId[R]]
"""The Mac's clock: the kernel's monotonic clock under the boot session UUID `sysctl` reads through a runner of type `R`."""

comptime MacAdapters[L: Launchctl, P: Pace, R: CommandRunner] = Adapters[
    LaunchdLauncher[L, P, StderrLog],
    LaunchdUnitControl[L, SystemClock[SysctlBootId[R]]],
    LaunchdServiceManager[L],
    LaunchdProcessProbe[MacPidInfo[R], StdFileIdentity],
]
"""The macOS set, over a `launchctl` of type `L`, a pace of type `P` and a runner (of `ps` and `sysctl`) of type `R`."""


def mac_adapters[
    L: Launchctl, P: Pace, R: CommandRunner
](
    platform: HostPlatform,
    var launcher: LaunchdLauncher[L, P, StderrLog],
    unit_launchctl: L,
    unit_clock: SystemClock[SysctlBootId[R]],
    unload_secs: UInt64,
    print_launchctl: L,
    pids: R,
) raises IoError -> MacAdapters[L, P, R]:
    """The macOS set over the ports given: `launcher` runs the steps, `unit_launchctl` the unit control's commands (with
    `LAUNCHCTL_DEADLINE` on a host), whose stop waits for launchd to unload a job on `unit_clock` for at most `unload_secs`, and
    `print_launchctl` the observer's service manager's `print` (with `PRINT_DEADLINE_MS` on a host); `pids` runs `ps` for the
    process probe. The plists are under `platform`'s unit directory. `IoError` when that directory cannot be read, or a link in
    it has a name that is no label."""
    return MacAdapters[L, P, R](
        PlatformKind.MACOS,
        launcher^,
        LaunchdUnitControl[L, SystemClock[SysctlBootId[R]]](unit_launchctl, platform.unit_dir, unit_clock, unload_secs),
        platform.unit_dir,
        LaunchdServiceManager[L](print_launchctl),
        LaunchdProcessProbe[MacPidInfo[R], StdFileIdentity](MacPidInfo[R](pids), StdFileIdentity()),
        Label.daemon().as_str(),
    )


def host_mac_launcher() -> LaunchdLauncher[LaunchctlProcess, SystemPace, StderrLog]:
    """The launcher of a Mac: the steps as transient launchd jobs, the hook's log to the daemon's standard error."""
    return LaunchdLauncher[LaunchctlProcess, SystemPace, StderrLog](
        LaunchctlProcess.system(LAUNCHCTL_DEADLINE), SystemPace(), String(STEP_JOBS_DIR), StderrLog()
    )


def host_mac_clock() -> SystemClock[SysctlBootId[ProcessRunner]]:
    """The host's clock on a Mac: the kernel's monotonic clock under the boot session UUID `sysctl` reads."""
    return SystemClock[SysctlBootId[ProcessRunner]](SysctlBootId[ProcessRunner](ProcessRunner(SYSTEMCTL_OUTPUT_CAP)))
