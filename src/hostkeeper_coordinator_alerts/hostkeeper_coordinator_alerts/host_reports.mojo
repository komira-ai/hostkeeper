# =============================================================================
# host_reports.mojo -- what the coordinator holds, host by host, of what the hosts reported of their hardware and their console,
# and forgets when a host is retired.
# =============================================================================
#
# The per-host reports of this package in one value the coordinator keeps (the Rust's `health.reports`,
# `serial_console_reports`, and the `full_disk_access` and `remote_login_probes` of its `Fleet`): the last health
# (`host_health.HealthReports`), the last serial console report (`serial_console_report.SerialConsoleReports`), the Full Disk Access
# state of a Mac (`full_disk_access.Reported`) and the last Remote Login probe (`remote_login_probe.Probes`). All are in memory only:
# a restart forgets them until the next heartbeat of each host.
#
# `forget_host` forgets every one of them for a host: the retire call (`Hosts.Retire`, the groups package's `retire_host`, and the
# release of a host that reported its update record final) calls it, so that a retired host shows none of them.
#
# Differences from the Rust: the Rust's `Fleet` holds the Full Disk Access states and the probes, and forgets them in its
# `release_if_final`; the fleet of the decision does not, so this value holds them and the caller of the retirement calls
# `forget_host` beside the fleet's own release.
# =============================================================================

from hostkeeper_proto.operator import Host as ProtoHost
from hostkeeper_wire import HostId

from hostkeeper_coordinator_alerts.full_disk_access import Reported, show_full_disk_access
from hostkeeper_coordinator_alerts.host_health import HealthReports
from hostkeeper_coordinator_alerts.remote_login_probe import Probes, show_remote_login_probe
from hostkeeper_coordinator_alerts.serial_console_report import SerialConsoleReports, show_serial_console_report


struct HostReports(Copyable, Movable):
    """The reports of the hosts this package keeps."""

    var health: HealthReports
    """The last health of each host."""
    var serial_console: SerialConsoleReports
    """The last serial console report of each host."""
    var full_disk_access: Reported
    """The Full Disk Access state each Mac reported."""
    var remote_login_probes: Probes
    """The last Remote Login probe of each host."""

    def __init__(out self):
        self.health = HealthReports()
        self.serial_console = SerialConsoleReports()
        self.full_disk_access = Reported()
        self.remote_login_probes = Probes()


def forget_host(mut reports: HostReports, host: HostId):
    """Forgets every report `reports` holds of `host`: its health, its serial console report, its Full Disk Access state and its
    Remote Login probe. What is held of another host stays."""
    reports.health.forget(host)
    reports.serial_console.forget(host)
    reports.full_disk_access.forget(host)
    reports.remote_login_probes.forget(host)


def show_reports(reports: HostReports, id: HostId, mut host: ProtoHost):
    """Fills in `host`, as `Hosts.List` and `Hosts.Get` make it for the host `id`, with what `reports` holds of it: its serial
    console report and its Remote Login probe in its heartbeat, and its Full Disk Access state."""
    show_serial_console_report(reports.serial_console, id, host)
    show_full_disk_access(reports.full_disk_access, id, host)
    show_remote_login_probe(reports.remote_login_probes, id, host)
