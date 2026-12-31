# =============================================================================
# ports_launchd.mojo -- the ports of a Mac under launchd.
# =============================================================================
#
# What `Adapters::for_platform` (adapters.rs, its macOS arm `host_macos`) and `cli::host_ports` (cli.rs lines 830 to 965) make for
# the macOS platform, as the bundle of ports the daemon runs on: each step a transient launchd job (`LaunchdLauncher`), `launchctl`
# for the unit control, and the observer over `launchctl print`, `ps` and `proc_pidpath`. Everything else is as `ports_openrc`: the
# real filesystem, no package source, the host's prune, the announcement and the repository installer's ports. The daemon's own
# unit is the launchd job `dev.hostkeeper.hostkeeper`, whose plist is under `/Library/LaunchDaemons`. The clock is the kernel's
# monotonic clock under the boot session UUID `sysctl` reads.
#
# Deviations from the Rust:
#   * `LaunchdPorts` is generic over the `Launchctl` of the steps and the unit control (`L`), the `Launchctl` of the observer (one
#     type with `L`, so a test passes two scripted runs of the same fake), the runner of `ps` and `sysctl` (`R`) and the pace of
#     the steps (`P`), `LaunchctlProcess`, `ProcessRunner` and `SystemPace` by default.
#   * `host_on` takes the platform, which `HostPlatform.macos()` is on a Mac. It raises `StartError.io(...)` naming the unit
#     directory when the unit control cannot read it (as `host_macos` maps it).
#   * The coordinator mirror and the package fetcher (with the Mac's `.pkg` store and CA bundle) are not built (step H18):
#     `Fetch` is `NoPackages`. The check of the daemon's own launchd job (`own_job`) is not ported.
# =============================================================================

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_install.announce import Announcement
from hostkeeper_launchd.bootid import SysctlBootId
from hostkeeper_launchd.launcher import LaunchdLauncher, Pace, SystemPace
from hostkeeper_launchd.launchctl import Launchctl, LaunchctlProcess
from hostkeeper_launchd.manager import LaunchdServiceManager
from hostkeeper_launchd.procid import LaunchdProcessProbe, MacPidInfo, StdFileIdentity
from hostkeeper_launchd.unit_control import LaunchdUnitControl
from hostkeeper_observe.command import ProcessRunner
from hostkeeper_observe.health import HttpHealthClient, TcpConnect
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import CommandRunner
from hostkeeper_placed.fs import RealFs
from hostkeeper_placed.roots import Roots, STATE_DIR
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.clock import SystemClock

from hostkeeper_daemon.adapters import (
    LAUNCHCTL_DEADLINE,
    MacAdapters,
    PRINT_DEADLINE_MS,
    SYSTEMCTL_OUTPUT_CAP,
    host_mac_clock,
    host_mac_launcher,
    mac_adapters,
)
from hostkeeper_daemon.defaults import DEADMAN_POLL_SECS
from hostkeeper_daemon.hook_log import StderrLog
from hostkeeper_daemon.observer import OwnService, SealedExe, observer_with
from hostkeeper_daemon.packages import NoPackages
from hostkeeper_daemon.platform import HostPlatform
from hostkeeper_daemon.ports import DaemonPorts, HostParts, Placement
from hostkeeper_daemon.prune import LayoutPrune, NoLockPoint
from hostkeeper_daemon.repository_ports import RepositoryPorts
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.settings import Settings
from hostkeeper_daemon.start_error import StartError


struct LaunchdPorts[
    L: Launchctl = LaunchctlProcess, R: CommandRunner = ProcessRunner, P: Pace = SystemPace
](DaemonPorts, Copyable, Movable):
    """The ports of a Mac under launchd."""

    comptime Launcher = LaunchdLauncher[Self.L, Self.P, StderrLog]
    comptime Clock = SystemClock[SysctlBootId[Self.R]]
    comptime Files = RealFs
    comptime Units = LaunchdUnitControl[Self.L, Self.Clock]
    comptime Fetch = NoPackages
    comptime Pruner = LayoutPrune
    comptime Point = NoLockPoint
    comptime Manager = LaunchdServiceManager[Self.L]
    comptime Process = LaunchdProcessProbe[MacPidInfo[Self.R], StdFileIdentity]
    comptime Health = HttpHealthClient[TcpConnect]
    comptime Expected = SealedExe

    var launcher: Self.Launcher
    """Runs each step as a transient launchd job."""
    var clock: Self.Clock
    """The kernel's monotonic clock under the boot session UUID."""
    var fs: RealFs
    """The filesystem, under `/`."""
    var roots: Roots
    """The state directory, the plist directory and the packages directory."""
    var units: Self.Units
    """The unit control: `launchctl` through the runner."""
    var packages: NoPackages
    """The package source: none."""
    var prune: LayoutPrune
    """The prune after a confirmed switch."""
    var lock_point: NoLockPoint
    """The point of a force between its switch and its prune: none."""
    var observer: Observer[Self.Manager, Self.Process, Self.Health, Self.Expected]
    """Looks at how each installed service runs."""
    var poll_secs: Optional[UInt64]
    """How often each service's dead-man looks at its running step."""
    var announcement: Announcement
    """The installers the daemon announces."""
    var repository: RepositoryPorts
    """What the repository installer works with."""

    def __init__(
        out self,
        var launcher: Self.Launcher,
        var clock: Self.Clock,
        var fs: RealFs,
        var roots: Roots,
        var units: Self.Units,
        var observer: Observer[Self.Manager, Self.Process, Self.Health, Self.Expected],
        poll_secs: Optional[UInt64],
        var announcement: Announcement,
        var repository: RepositoryPorts,
    ):
        self.launcher = launcher^
        self.clock = clock^
        self.fs = fs^
        self.roots = roots^
        self.units = units^
        self.packages = NoPackages()
        self.prune = LayoutPrune()
        self.lock_point = NoLockPoint()
        self.observer = observer^
        self.poll_secs = poll_secs
        self.announcement = announcement^
        self.repository = repository^

    @staticmethod
    def host_on(
        platform: HostPlatform,
        settings: Settings,
        own_version: HostkeeperVersion,
        parts: HostParts,
        var launcher: Self.Launcher,
        unit_launchctl: Self.L,
        var clock: Self.Clock,
        print_launchctl: Self.L,
        pids: Self.R,
    ) raises StartError -> Self:
        """The ports of the Mac `platform` names, for the daemon of version `own_version` run with `settings`: the unit control
        runs its `launchctl` commands through `unit_launchctl` and, on `clock`, waits for launchd to unload a job for at most
        `settings.launchd_unload_secs`; the observer asks `launchctl print` through `print_launchctl` and `ps` through `pids`;
        the dead-man looks at a step every `DEADMAN_POLL_SECS`; the observer watches the daemon's own job as the service
        `hostkeeper`, its binary in the binary directory of `settings.state_dir`. `StartError.io(...)` naming the plist directory when
        the unit control cannot read it."""
        var adapters: MacAdapters[Self.L, Self.P, Self.R]
        try:
            adapters = mac_adapters[Self.L, Self.P, Self.R](
                platform,
                launcher^,
                unit_launchctl,
                clock.copy(),
                settings.launchd_unload_secs,
                print_launchctl,
                pids,
            )
        except source:
            raise StartError.io(platform.unit_dir, source)
        var observer = observer_with(
            adapters.manager.copy(),
            adapters.process.copy(),
            settings.packages_dir,
            own_version,
            OwnService(adapters.own_unit, binary_dir(settings.state_dir)),
        )
        return Self(
            adapters.launcher.copy(),
            clock^,
            RealFs(String("/")),
            Roots(String(STATE_DIR), adapters.unit_dir, settings.packages_dir),
            adapters.units.copy(),
            observer^,
            Optional[UInt64](DEADMAN_POLL_SECS),
            parts.announcement.copy(),
            parts.repository.copy(),
        )

    def launcher_port(self) -> Self.Launcher:
        return self.launcher.copy()

    def clock_port(self) -> Self.Clock:
        return self.clock.copy()

    def placement_port(self) -> Placement[Self.Files]:
        return Placement[Self.Files](self.roots.copy(), self.fs.copy())

    def units_port(self) -> Self.Units:
        return self.units.copy()

    def packages_port(self) -> Self.Fetch:
        return self.packages.copy()

    def prune_port(self) -> Self.Pruner:
        return self.prune.copy()

    def lock_point_port(self) -> Self.Point:
        return self.lock_point.copy()

    def observer_port(self) -> Observer[Self.Manager, Self.Process, Self.Health, Self.Expected]:
        return self.observer.copy()

    def deadman_port(self) -> Optional[UInt64]:
        return self.poll_secs

    def announcement_port(self) -> Announcement:
        return self.announcement.copy()

    def repository_port(self) -> RepositoryPorts:
        return self.repository.copy()


def host_launchd_ports(
    var platform: HostPlatform, settings: Settings, own_version: HostkeeperVersion, parts: HostParts
) raises StartError -> LaunchdPorts[LaunchctlProcess, ProcessRunner, SystemPace]:
    """The ports of this Mac (`platform`, a Mac's, names its plist directory): the host's launcher, `launchctl` with `LAUNCHCTL_DEADLINE` for the unit control and
    `PRINT_DEADLINE_MS` for the observer, `ps` through `ProcessRunner`."""
    return LaunchdPorts[LaunchctlProcess, ProcessRunner, SystemPace].host_on(
        platform^,
        settings,
        own_version,
        parts,
        host_mac_launcher(),
        LaunchctlProcess.system(LAUNCHCTL_DEADLINE),
        host_mac_clock(),
        LaunchctlProcess.system(PRINT_DEADLINE_MS),
        ProcessRunner(SYSTEMCTL_OUTPUT_CAP),
    )
