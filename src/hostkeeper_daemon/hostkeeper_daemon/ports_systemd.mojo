# =============================================================================
# ports_systemd.mojo -- the ports of a Linux host under systemd.
# =============================================================================
#
# What `Adapters::for_platform` (adapters.rs) and `cli::host_ports` (cli.rs lines 830 to 965) make for the Linux platform, as the
# bundle of ports the daemon runs on: steps as transient systemd units (`SystemdLauncher`), `systemctl` for the unit control, the
# kernel's monotonic clock, the real filesystem, the package source `NoPackages` (no host but a Mac fetches a `.pkg`), the host's
# prune, the observer over `systemctl`, `/proc` and TCP to the loopback, the announcement and the repository installer's ports.
#
# Deviations from the Rust:
#   * `SystemdPorts` is generic over the runner of the unit control's `systemctl` commands (`R`, `ProcessRunner` by default), so
#     a test passes a fake runner as the Rust tests pass `Adapters::linux(&platform, systemctl)` a fake launcher. The observer's
#     `systemctl show` stays the host's.
#   * `host` builds the bundle of the platform `HostPlatform.linux()`; `host_on` takes the platform whose unit directory the
#     links go under.
#   * The coordinator mirror, the coordinator's package fetcher and the Mac's `.pkg` store (`over_coordinator`, `RealPackages`)
#     are not built: they come with the Links row (step H18) and the Mac (step H29), so `Fetch` is `NoPackages` and the
#     repository ports hold no mirror.
# =============================================================================

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_install.announce import Announcement
from hostkeeper_observe.command import ProcessRunner
from hostkeeper_observe.health import HttpHealthClient, TcpConnect
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import CommandRunner
from hostkeeper_observe.proc import ProcProbe
from hostkeeper_observe.systemd import SystemdManager
from hostkeeper_placed.fs import RealFs
from hostkeeper_placed.roots import Roots, STATE_DIR
from hostkeeper_placed.unit_control import Systemctl
from hostkeeper_steps.clock import ProcBootId, SystemClock

from hostkeeper_daemon.adapters import RunnerLauncher, SYSTEMCTL_DEADLINE_MS, host_clock, linux_adapters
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
from hostkeeper_daemon.systemd_launcher import SystemdLauncher
from hostkeeper_daemon.systemd_spawn import SystemdRunProcess


struct SystemdPorts[R: CommandRunner = ProcessRunner](DaemonPorts, Copyable, Movable):
    """The ports of a Linux host under systemd."""

    comptime Launcher = SystemdLauncher[SystemdRunProcess, StderrLog]
    comptime Clock = SystemClock[ProcBootId]
    comptime Files = RealFs
    comptime Units = Systemctl[RunnerLauncher[Self.R]]
    comptime Fetch = NoPackages
    comptime Pruner = LayoutPrune
    comptime Point = NoLockPoint
    comptime Manager = SystemdManager[ProcessRunner]
    comptime Process = ProcProbe
    comptime Health = HttpHealthClient[TcpConnect]
    comptime Expected = SealedExe

    var launcher: Self.Launcher
    """Runs each step as a transient systemd unit."""
    var clock: Self.Clock
    """The kernel's monotonic clock under the system's boot id."""
    var fs: RealFs
    """The filesystem, under `/`."""
    var roots: Roots
    """The state directory, the systemd unit directory and the packages directory."""
    var units: Self.Units
    """The unit control: `systemctl` through the runner."""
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
        var systemctl: Self.R,
    ) -> Self:
        """The ports of the Linux host `platform` names, for the daemon of version `own_version` run with `settings`: the unit
        control runs its `systemctl` commands through `systemctl`, each bounded by `SYSTEMCTL_DEADLINE_MS`; the dead-man looks
        at a step every `DEADMAN_POLL_SECS`; the observer watches the daemon's own unit `hostkeeper.service` as the service
        `hostkeeper`, its binary in the binary directory of `settings.state_dir`."""
        var adapters = linux_adapters(platform, RunnerLauncher[Self.R](systemctl^, SYSTEMCTL_DEADLINE_MS))
        var observer = observer_with(
            adapters.manager.copy(),
            adapters.process.copy(),
            settings.packages_dir,
            own_version,
            OwnService(adapters.own_unit, binary_dir(settings.state_dir)),
        )
        return Self(
            adapters.launcher.copy(),
            host_clock(),
            RealFs(String("/")),
            Roots(String(STATE_DIR), adapters.unit_dir, settings.packages_dir),
            adapters.units.copy(),
            observer^,
            Optional[UInt64](DEADMAN_POLL_SECS),
            parts.announcement.copy(),
            parts.repository.copy(),
        )

    @staticmethod
    def host(
        settings: Settings, own_version: HostkeeperVersion, parts: HostParts, var systemctl: Self.R
    ) -> Self:
        """`host_on` for the systemd platform (`HostPlatform.linux()`)."""
        return Self.host_on(HostPlatform.linux(), settings, own_version, parts, systemctl^)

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
