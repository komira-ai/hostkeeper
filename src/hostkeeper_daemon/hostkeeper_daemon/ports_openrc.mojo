# =============================================================================
# ports_openrc.mojo -- the ports of an Alpine host under OpenRC.
# =============================================================================
#
# What `Adapters::for_platform` (adapters.rs) and `cli::host_ports` (cli.rs lines 830 to 965) make for the OpenRC platform, as the
# bundle of ports the daemon runs on: steps as child process groups of the daemon (`OpenrcLauncher`), `rc-service` for the unit
# control, and the observer over `rc-service <service> status`, supervise-daemon's child pid and `/proc`. Everything else is as
# `ports_systemd`: the kernel's monotonic clock, the real filesystem, no package source, the host's prune, the announcement and
# the repository installer's ports. The daemon's own unit is the OpenRC service `hostkeeper`.
#
# Deviations from the Rust:
#   * `OpenrcPorts` is generic over the runner of the unit control's `rc-service` commands (`R`) and over the runner of the
#     observer's `rc-service <service> status` (`S`), both `ProcessRunner` by default, so a test passes fakes as the Rust tests
#     pass `Adapters::openrc(&platform, launcher, rc_service, status, run_dir)`; the step launcher is the host's
#     (`host_openrc_launcher`).
#   * `host` builds the bundle of the platform `HostPlatform.openrc()` with the run directory `OPENRC_RUN_DIR`; `host_on` takes
#     the platform and the run directory.
#   * The coordinator mirror and the coordinator's package fetcher are not built (step H18): `Fetch` is `NoPackages` and the
#     repository ports hold no mirror.
# =============================================================================

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_install.announce import Announcement
from hostkeeper_observe.command import ProcessRunner
from hostkeeper_observe.health import HttpHealthClient, TcpConnect
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import CommandRunner
from hostkeeper_observe.proc import ProcProbe
from hostkeeper_openrc.launcher import OpenrcLauncher
from hostkeeper_openrc.manager import OPENRC_RUN_DIR, OpenrcServiceManager
from hostkeeper_openrc.rc_service import RcService
from hostkeeper_placed.fs import RealFs
from hostkeeper_placed.roots import Roots, STATE_DIR
from hostkeeper_steps.clock import ProcBootId, SystemClock

from hostkeeper_daemon.adapters import RC_SERVICE_DEADLINE_MS, RunnerLauncher, host_clock, host_openrc_launcher, openrc_adapters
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


struct OpenrcPorts[R: CommandRunner = ProcessRunner, S: CommandRunner = ProcessRunner](DaemonPorts, Copyable, Movable):
    """The ports of an Alpine host under OpenRC."""

    comptime Launcher = OpenrcLauncher[SystemClock[ProcBootId], StderrLog]
    comptime Clock = SystemClock[ProcBootId]
    comptime Files = RealFs
    comptime Units = RcService[RunnerLauncher[Self.R]]
    comptime Fetch = NoPackages
    comptime Pruner = LayoutPrune
    comptime Point = NoLockPoint
    comptime Manager = OpenrcServiceManager[Self.S]
    comptime Process = ProcProbe
    comptime Health = HttpHealthClient[TcpConnect]
    comptime Expected = SealedExe

    var launcher: Self.Launcher
    """Runs each step as a child process group of the daemon."""
    var clock: Self.Clock
    """The kernel's monotonic clock under the system's boot id."""
    var fs: RealFs
    """The filesystem, under `/`."""
    var roots: Roots
    """The state directory, the init script directory and the packages directory."""
    var units: Self.Units
    """The unit control: `rc-service` through the runner."""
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
        var rc_service: Self.R,
        var status: Self.S,
        run_dir: String,
    ) -> Self:
        """The ports of the OpenRC host `platform` names, for the daemon of version `own_version` run with `settings`: the unit
        control runs its `rc-service` commands through `rc_service`, each bounded by `RC_SERVICE_DEADLINE_MS`; the observer asks
        `rc-service <service> status` through `status` and reads the child pids under `run_dir`; the dead-man looks at a step
        every `DEADMAN_POLL_SECS`; the observer watches the daemon's own service `hostkeeper` as the service `hostkeeper`, its
        binary in the binary directory of `settings.state_dir`."""
        var adapters = openrc_adapters(
            platform, launcher^, RunnerLauncher[Self.R](rc_service^, RC_SERVICE_DEADLINE_MS), status^, run_dir
        )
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
        settings: Settings,
        own_version: HostkeeperVersion,
        parts: HostParts,
        var rc_service: Self.R,
        var status: Self.S,
    ) -> Self:
        """`host_on` for the OpenRC platform (`HostPlatform.openrc()`), the host's step launcher and run directory
        (`OPENRC_RUN_DIR`)."""
        return Self.host_on(
            HostPlatform.openrc(),
            settings,
            own_version,
            parts,
            host_openrc_launcher(),
            rc_service^,
            status^,
            String(OPENRC_RUN_DIR),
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
