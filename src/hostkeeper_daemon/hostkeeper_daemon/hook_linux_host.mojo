# =============================================================================
# hook_linux_host.mojo -- the kinds of a Linux host, systemd or OpenRC, as the maintenance hook runs them there.
# =============================================================================
#
# The port of `LinuxCheck::at_host` (crates/hostkeeper-daemon/src/maintenance_hook/linux.rs lines 182 to 214), `Stage::at_host`
# (linux/stage.rs lines 381 to 394) and the Linux arm of `registry_for` (maintenance_hook.rs lines 257 to 316). The stage is the host's own
# files, programs and disk, a sleep between two tries, and the packages of the daemon's `placed.json` (hostkeeper's own left out); the check
# reads the host's collectors, the same placed packages and the services of the default package directory, observed as the daemon observes
# them; both wait for a held package-manager lock at most `lock_wait_secs`, as the maintenance look does. `systemd_registry` and
# `openrc_registry` put the two kinds, each with the one shared check in front of its `verify`; `unchecked_registry_at_host` is the same two
# kinds with `verify` answering `unsupported_kind`, for a daemon whose own version is not a version.
#
# Deviations from the Rust:
#   * the platform's adapters are not built (they also make the step launcher, which the hook never runs): the check takes the observer's
#     manager and process probe and the name of the daemon's own unit; `systemd_registry` gives them systemd's, `openrc_registry` OpenRC's
#     (`rc-service <service> status` for at most `SHOW_DEADLINE_MS`, child pids under `OPENRC_RUN_DIR`);
#   * the Rust's `Box<dyn ..>` parts are the type parameters of `LinuxCheck`; the types of a host are the aliases below;
#   * the state directory the own binary directory comes from is `DEFAULT_STATE_DIR`, as the Rust's `cli::DEFAULT_STATE_DIR`; the roots
#     of the placed packages are `Roots(STATE_DIR, platform.unit_dir, DEFAULT_PACKAGES_DIR)` under `RealFs("/")`.
# =============================================================================

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_observe.command import ProcessRunner
from hostkeeper_observe.health import HttpHealthClient, TcpConnect
from hostkeeper_observe.ports import ProcessProbe, ServiceManager
from hostkeeper_observe.proc import ProcProbe
from hostkeeper_observe.systemd import SystemdManager
from hostkeeper_openrc.manager import OPENRC_RUN_DIR, OpenrcServiceManager
from hostkeeper_placed.fs import RealFs
from hostkeeper_placed.roots import Roots, STATE_DIR

from hostkeeper_daemon_maintenance.collect_listing import SleepWaiter
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.collectors import PackageCollector, package_manager_at_host
from hostkeeper_daemon_maintenance.hook_linux_check import LinuxCheck, package_if_any
from hostkeeper_daemon_maintenance.hook_linux_kinds import Checked, kinds
from hostkeeper_daemon_maintenance.hook_registry import Registry, stubs
from hostkeeper_daemon_maintenance.host import HostFacts, host_facts_at_host
from hostkeeper_daemon_maintenance.linux_kinds import (
    HostUpgrader,
    LinuxKind,
    RebootKind,
    linux_kind_at_host,
    reboot_kind_at_host,
)
from hostkeeper_daemon_maintenance.own import PlacedPackages, placed_own
from hostkeeper_daemon_maintenance.reboot import RebootNeed, reboot_need_at_host
from hostkeeper_daemon_maintenance.stage import Stage
from hostkeeper_daemon_maintenance.stage_programs import HostDisk, HostPrograms
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner

from hostkeeper_daemon.adapters import MAIN_UNIT, OPENRC_SERVICE
from hostkeeper_daemon.defaults import DEFAULT_PACKAGES_DIR, DEFAULT_STATE_DIR
from hostkeeper_daemon.hook_services import HostServices
from hostkeeper_daemon.observer import (
    OwnService,
    SHOW_DEADLINE_MS,
    SHOW_OUTPUT_CAP,
    SealedExe,
    observer_with,
    proc_probe,
    systemd_manager,
)
from hostkeeper_daemon.platform import HostPlatform
from hostkeeper_daemon.selfupdate_consts import binary_dir

comptime HostPlacedOwn = PlacedPackages[RealFs]
"""The packages the daemon's `placed.json` records, over the real filesystem."""
comptime HostStage = Stage[HostPrograms, HostDisk, SleepWaiter, PlacedPackages[RealFs]]
"""The stage of this host."""
comptime HostLinuxKind = LinuxKind[HostUpgrader[ProcessToolRunner], PlacedPackages[RealFs], ProcessToolRunner, ProcessToolRunner, HostStage]
"""The `linux` kind of this host."""
comptime HostRebootKind = RebootKind[ProcessToolRunner, ProcessToolRunner]
"""The `reboot` kind of this host."""
comptime HostCheck[M: ServiceManager, P: ProcessProbe] = LinuxCheck[
    HostFacts[ProcessToolRunner],
    RebootNeed[ProcessToolRunner],
    PackageCollector[ProcessToolRunner, SleepWaiter],
    PlacedPackages[RealFs],
    HostServices[M, P, HttpHealthClient[TcpConnect], SealedExe],
]
"""The check of this host over the observer's manager `M` and process probe `P`."""
comptime HostRegistry[M: ServiceManager, P: ProcessProbe] = Registry[
    Checked[HostLinuxKind, HostCheck[M, P]], Checked[HostRebootKind, HostCheck[M, P]]
]
"""The kinds of this host, the shared check in front of both."""
comptime HostUncheckedRegistry = Registry[HostLinuxKind, HostRebootKind]
"""The kinds of this host with no check (`verify` answers `unsupported_kind`)."""
comptime SystemdRegistry = HostRegistry[SystemdManager[ProcessRunner], ProcProbe]
"""The registry of a systemd host."""
comptime OpenrcRegistry = HostRegistry[OpenrcServiceManager[ProcessRunner], ProcProbe]
"""The registry of an OpenRC host."""


def placed_own_at_host(platform: HostPlatform) -> PlacedPackages[RealFs]:
    """`placed_own(Roots(STATE_DIR, platform.unit_dir, DEFAULT_PACKAGES_DIR), RealFs("/"))`: the packages hostkeeper itself installs,
    left out of a look and a stage."""
    return placed_own(Roots(String(STATE_DIR), platform.unit_dir, String(DEFAULT_PACKAGES_DIR)), RealFs("/"))


def stage_at_host(platform: HostPlatform, lock_wait_secs: UInt64) -> HostStage:
    """The stage of this host, waiting at most `lock_wait_secs` for a held package-manager lock."""
    return HostStage(
        HostRoot.host(),
        HostPrograms(),
        HostDisk(HostRoot.host()),
        SleepWaiter.host(),
        placed_own_at_host(platform),
        lock_wait_secs,
    )


def linux_check_at_host[
    M: ServiceManager, P: ProcessProbe
](
    var manager: M,
    var process: P,
    own_unit: String,
    platform: HostPlatform,
    own: HostkeeperVersion,
    lock_wait_secs: UInt64,
) -> HostCheck[M, P]:
    """The check of this host: its facts, its reboot need, its package manager's collector (none on a host with none), the placed
    packages and the services of the default package directory observed through `manager` and `process`. Making it reads nothing."""
    var observer = observer_with(
        manager^,
        process^,
        String(DEFAULT_PACKAGES_DIR),
        own,
        OwnService(own_unit, binary_dir(String(DEFAULT_STATE_DIR))),
    )
    return HostCheck[M, P](
        host_facts_at_host(),
        reboot_need_at_host(),
        package_if_any(package_manager_at_host(HostRoot.host(), lock_wait_secs)),
        placed_own_at_host(platform),
        HostServices[M, P, HttpHealthClient[TcpConnect], SealedExe](
            String(DEFAULT_PACKAGES_DIR), binary_dir(String(DEFAULT_STATE_DIR)), own, observer^
        ),
    )


def linux_registry_at_host[
    M: ServiceManager, P: ProcessProbe
](
    var manager: M,
    var process: P,
    own_unit: String,
    platform: HostPlatform,
    own: HostkeeperVersion,
    lock_wait_secs: UInt64,
) -> HostRegistry[M, P]:
    """The two Linux kinds of this host, the check over `manager` and `process` in front of both."""
    return kinds(
        linux_check_at_host(manager^, process^, own_unit, platform, own, lock_wait_secs),
        linux_kind_at_host(lock_wait_secs, placed_own_at_host(platform), stage_at_host(platform, lock_wait_secs)),
        reboot_kind_at_host(),
    )


def systemd_registry(platform: HostPlatform, own: HostkeeperVersion, lock_wait_secs: UInt64) -> SystemdRegistry:
    """The registry of a systemd host (the unit `MAIN_UNIT` is the daemon's own)."""
    return linux_registry_at_host(systemd_manager(), proc_probe(), String(MAIN_UNIT), platform, own, lock_wait_secs)


def openrc_registry(platform: HostPlatform, own: HostkeeperVersion, lock_wait_secs: UInt64) -> OpenrcRegistry:
    """The registry of an OpenRC host (the service `OPENRC_SERVICE` is the daemon's own)."""
    return linux_registry_at_host(
        OpenrcServiceManager[ProcessRunner](
            ProcessRunner(SHOW_OUTPUT_CAP), SHOW_DEADLINE_MS, platform.unit_dir, String(OPENRC_RUN_DIR)
        ),
        proc_probe(),
        String(OPENRC_SERVICE),
        platform,
        own,
        lock_wait_secs,
    )


def unchecked_registry_at_host(platform: HostPlatform, lock_wait_secs: UInt64) -> HostUncheckedRegistry:
    """Both kinds held, no check: `verify` of each answers `unsupported_kind`."""
    return stubs().with_linux(
        linux_kind_at_host(lock_wait_secs, placed_own_at_host(platform), stage_at_host(platform, lock_wait_secs))
    ).with_reboot(reboot_kind_at_host())
