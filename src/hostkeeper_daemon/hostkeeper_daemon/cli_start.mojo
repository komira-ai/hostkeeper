# =============================================================================
# cli_start.mojo -- the start of `hostkeeper daemon` on the host's ports, and its serving.
# =============================================================================
#
# The port of `daemon`, `start_and_serve` and `start_with` of crates/hostkeeper-daemon/src/cli.rs (lines 395 to 420 and 672 to
# 704). `run_daemon` first acts on a hand-over of the daemon's own update (`handover.at_daemon_start`: that binary is exec'd with
# this process's arguments and this one never returns), then reads the host's platform and serves on the ports it has:
# `start_via` loads the config (a bad one stops before anything is made), makes the state directories, makes the ports with the
# platform's maker and runs the start (`start.startup_notifying`); `serve_platform` then serves until the daemon is asked to
# exit for its own update or is sent SIGTERM.
#
# Deviations from the Rust:
#   * There is no async runtime (`StartError.runtime` is never raised here): serving polls.
#   * The platform is a runtime branch of `run_daemon`, each arm calling `serve_platform` generic over the maker of its ports
#     (`SystemdDaemonHost`, `OpenrcDaemonHost`, `LaunchdDaemonHost`; Rust's `Adapters::for_platform` returned one `Ports` type).
#     A macOS host on a build that is not for macOS raises `StartError.no_adapters("macOS")`, as the Rust build for another
#     platform does (`platform.check_supported`).
#   * `start_with` takes the ports made (a test hands in its own); production goes through `start_via`, which makes them after
#     the config is loaded and the state directories made, as the Rust does. The Mac's steps of `start_with` are `mac_start`'s:
#     the managed preferences are rendered by `start_via` before the config is loaded, and keep awake and the automatic install
#     are done by the Mac's maker (`LaunchdDaemonHost.make`); the update account (step H23) is not made.
#   * The Links row (step H18) is not here: the enrollment and heartbeat loops and the health keeper are `NoLoops`, and the
#     heartbeat period, the maintenance scope and the watchdog are taken and carried for H18 to use. Until it lands the daemon
#     sends no heartbeat and never tells the watchdog it is alive.
# =============================================================================

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_launchd.launcher import SystemPace
from hostkeeper_launchd.launchctl import LaunchctlProcess
from hostkeeper_observe.command import ProcessRunner

from hostkeeper_daemon.adapters import SYSTEMCTL_OUTPUT_CAP
from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.cli_notify import HostNotifier, HostWatchdog
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon.handover import ProcessExec, at_daemon_start
from hostkeeper_daemon.host_files import HostFiles
from hostkeeper_daemon.host_ports import host_parts
from hostkeeper_daemon.layout import ensure_state_dirs
from hostkeeper_daemon.local import PortsMaker, own_version_of
from hostkeeper_daemon.mac_start import at_mac_start, render_managed
from hostkeeper_daemon.notify import ReadyNotifier
from hostkeeper_daemon.observer import SHOW_OUTPUT_CAP
from hostkeeper_daemon.platform import HostPlatform, PlatformKind, check_supported
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.ports_launchd import LaunchdPorts, host_launchd_ports
from hostkeeper_daemon.ports_openrc import OpenrcPorts
from hostkeeper_daemon.ports_systemd import SystemdPorts
from hostkeeper_daemon.serve import NoLoops, serve_until
from hostkeeper_daemon.settings import Settings
from hostkeeper_daemon.stamp import VERSION
from hostkeeper_daemon.start import Started, load_config, startup_notifying
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.terminate import Terminated, sigterm


struct SystemdDaemonHost(PortsMaker, Copyable, Movable):
    """The ports of a Linux host under systemd, as the running daemon has them (its prune keeps what `--keep-versions` says)."""

    comptime Ports = SystemdPorts[ProcessRunner]

    def __init__(out self):
        pass

    def make(
        self, config: DaemonConfig, settings: Settings, files: HostFiles, own_version: HostkeeperVersion
    ) raises StartError -> Self.Ports:
        var parts = host_parts(config, settings, files, own_version)
        return SystemdPorts[ProcessRunner].host(settings, own_version, parts, ProcessRunner(SYSTEMCTL_OUTPUT_CAP))


struct OpenrcDaemonHost(PortsMaker, Copyable, Movable):
    """The ports of an Alpine host under OpenRC, as the running daemon has them (its prune keeps what `--keep-versions` says)."""

    comptime Ports = OpenrcPorts[ProcessRunner, ProcessRunner]

    def __init__(out self):
        pass

    def make(
        self, config: DaemonConfig, settings: Settings, files: HostFiles, own_version: HostkeeperVersion
    ) raises StartError -> Self.Ports:
        var parts = host_parts(config, settings, files, own_version)
        return OpenrcPorts[ProcessRunner, ProcessRunner].host(
            settings,
            own_version,
            parts,
            ProcessRunner(SYSTEMCTL_OUTPUT_CAP),
            ProcessRunner(SHOW_OUTPUT_CAP),
        )


struct LaunchdDaemonHost(PortsMaker, Copyable, Movable):
    """The ports of a Mac under launchd, as the running daemon has them: once the config is loaded the Mac is kept awake as it
    says and macOS's automatic install of macOS updates is turned off (`mac_start.at_mac_start`)."""

    comptime Ports = LaunchdPorts[LaunchctlProcess, ProcessRunner, SystemPace]

    var platform: HostPlatform
    """The platform whose plist directory the unit control reads: a Mac's."""

    def __init__(out self):
        self.platform = HostPlatform.macos()

    def __init__(out self, var platform: HostPlatform):
        self.platform = platform^

    def make(
        self, config: DaemonConfig, settings: Settings, files: HostFiles, own_version: HostkeeperVersion
    ) raises StartError -> Self.Ports:
        at_mac_start(config)
        var parts = host_parts(config, settings, files, own_version)
        return host_launchd_ports(self.platform.copy(), settings, own_version, parts)


def start_with[
    P: DaemonPorts, N: ReadyNotifier
](settings: Settings, var ports: P, own_version: HostkeeperVersion, notifier: N) raises StartError -> Started[P]:
    """Starts the daemon on `ports` and returns it without serving: the config of `settings` is loaded (a bad one stops before
    anything is made), the state directories are made, and the start runs (`start.startup_notifying`), `notifier` told when it
    is ready."""
    _ = load_config(settings)
    ensure_state_dirs(settings)
    return startup_notifying(settings, ports^, own_version, notifier)


def start_via[
    M: PortsMaker, N: ReadyNotifier
](
    settings: Settings, files: HostFiles, own_version: HostkeeperVersion, maker: M, notifier: N
) raises StartError -> Started[M.Ports]:
    """`start_with` on the ports `maker` makes from the files of the host, once the config is loaded and the state directories
    are made: the order of the Rust start."""
    render_managed(settings, files)
    var config = load_config(settings)
    ensure_state_dirs(settings)
    var ports = maker.make(config, settings, files, own_version)
    return startup_notifying(settings, ports^, own_version, notifier)


def serve_platform[
    M: PortsMaker
](
    settings: Settings,
    files: HostFiles,
    own_version: HostkeeperVersion,
    maker: M,
    notifier: HostNotifier,
    watchdog: HostWatchdog,
    until: Optional[Terminated] = None,
) raises StartError:
    """Starts the daemon on the ports of `maker` and serves it until it is asked to exit for its own update (it returns) or is
    sent SIGTERM (`start_and_serve`). `until` is the end a test gives in place of SIGTERM: none, as in production, takes the
    process's SIGTERM once the daemon has started."""
    var started = start_via(settings, files, own_version, maker, notifier)
    var terminated = until.value().copy() if until else sigterm(AlertSink.stderr())
    serve_until(started^, NoLoops(), terminated)


def serve_on(
    kind: PlatformKind,
    settings: Settings,
    files: HostFiles,
    own_version: HostkeeperVersion,
    notifier: HostNotifier,
    watchdog: HostWatchdog,
) raises StartError:
    """Serves the daemon on the ports of a host of the platform `kind` (`StartError.no_adapters` for one this build has none
    for), over the files `files`: launchd's ports for a Mac, OpenRC's for an OpenRC host, systemd's for a Linux one."""
    check_supported(kind)
    if kind == PlatformKind.MACOS:
        serve_platform(settings, files, own_version, LaunchdDaemonHost(), notifier, watchdog)
    elif kind == PlatformKind.OPENRC:
        serve_platform(settings, files, own_version, OpenrcDaemonHost(), notifier, watchdog)
    else:
        serve_platform(settings, files, own_version, SystemdDaemonHost(), notifier, watchdog)


def run_daemon(
    settings: Settings,
    heartbeat_secs: UInt64,
    scope: LinuxScope,
    notifier: HostNotifier,
    watchdog: HostWatchdog,
    args: List[String],
) raises StartError:
    """`hostkeeper daemon`: first a hand-over of the daemon's own update into another binary is acted on (that binary is exec'd
    with this process's arguments, `args[1:]`, and this one never returns here), then the daemon starts and serves on the ports
    of the host's platform, returning only on an error or for its own update. `heartbeat_secs` and `scope` are the Links row's
    and the maintenance step's (H18, H22): taken, carried, and not used yet."""
    var own_version = own_version_of(VERSION)
    var rest = List[String]()
    for i in range(1, len(args)):
        rest.append(args[i].copy())
    _ = at_daemon_start(settings.state_dir, String(own_version), ProcessExec(rest^), AlertSink.stderr())
    serve_on(HostPlatform.host().kind, settings, HostFiles.host(), own_version, notifier, watchdog)
