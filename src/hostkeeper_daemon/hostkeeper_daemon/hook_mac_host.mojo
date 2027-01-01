# =============================================================================
# hook_mac_host.mojo -- the kinds of a Mac, as the maintenance hook runs them there.
# =============================================================================
#
# The port of the macOS arm of `registry_for` (crates/hostkeeper-daemon/src/maintenance_hook.rs lines 317 to 358): the Mac holds `macos`
# (`MacosKind.at_host`), `xcode`, `probe` (`ProbeKind.at_host`) and a `reboot` that is `Unsupported(reboot)`, and a kind of its registry
# keeps what it needs between the steps of a run (the `macos` install's plan, the probe's file) in `run_dir`, the directory of the
# hook's parameters file, as the run record is; none for `--params -`.
#
# Deviations from the Rust:
#   * the `xcode` kind and the probe's archive check read the coordinator's store through `UnusableStore`: `hostkeeper_link` has no client of
#     the store's `GET` path yet, so an Xcode that is installed or staged already is applied and one that must be fetched is deferred
#     `xcode_fetch_failed` (see `hostkeeper_daemon_maintenance.xcode_store`);
#   * the registry is a type (`MacRegistry`), as `hook_linux_host`'s are.
#
# Not ported: `XcodeKind::at_host` over the coordinator's store.
# =============================================================================

from hostkeeper_daemon_maintenance.hook_registry import MacRegistry
from hostkeeper_daemon_mac.say import StderrSay
from hostkeeper_daemon_maintenance.macos_installers import HostInstallers
from hostkeeper_daemon_maintenance.macos_kind import MacosKind, macos_at_host_kind
from hostkeeper_daemon_maintenance.look_mac import Statvfs
from hostkeeper_daemon_maintenance.probe_kind import ProbeKind, probe_kind_at_host
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner
from hostkeeper_daemon_maintenance.unix_source import UnixSource
from hostkeeper_daemon_maintenance.xcode_kind import HostArchiveCheck, HostXcodeKind, archive_check_at_host, xcode_kind_at_host

comptime HostMacosKind = MacosKind[ProcessToolRunner, Statvfs, HostInstallers, StderrSay]
"""The `macos` kind of a Mac."""
comptime HostProbeKind = ProbeKind[ProcessToolRunner, UnixSource, HostArchiveCheck]
"""The `probe` kind of a Mac."""
comptime HostMacRegistry = MacRegistry[HostMacosKind, HostXcodeKind, HostProbeKind]
"""The registry of a Mac."""


def mac_registry_at_host(run_dir: Optional[String]) -> HostMacRegistry:
    """The kinds of this Mac, keeping their files in `run_dir`."""
    return HostMacRegistry(
        macos_at_host_kind(run_dir),
        xcode_kind_at_host(),
        probe_kind_at_host(run_dir).with_archive_check(archive_check_at_host()),
    )
