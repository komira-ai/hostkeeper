# =============================================================================
# serial_console_report.mojo -- what a host's daemon reported of the serial console baseline it keeps on the host's port.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/serial_console_report.rs (docs/design/console-broker.md, section 5.2;
# `SerialConsoleReport` in `agent.proto`). The last `SerialConsoleReport` of each daemon is kept, in memory only: after a restart the
# coordinator holds none until the next heartbeat of each host, which carries it again. It is read from any heartbeat over gRPC that
# carries one, with no feature to announce (like the BMC report), and a heartbeat that carries none leaves the one kept as it is. A
# report whose `port` is not `ttyS<n>` or `ttyAMA<n>` (`n` from 0 to 99, `SerialConsole.parse`) or whose `state` is over 32 bytes is
# dropped, counted and logged as a dropped fact, and the report kept before stays; a `state` outside the closed set is kept as
# `other` and a `detail` over 128 bytes is cut at a character boundary. `Hosts.List` and `Hosts.Get` show the report in the host's
# heartbeat (`show_serial_console_report`); a retired host's report is forgotten (`forget_host`, host_reports.mojo).
#
# Differences from the Rust:
# - The reports are a struct the caller holds (`SerialConsoleReports`), and the calls over them are free functions over the fleet's
#   `Core` (which counts what is dropped); the Rust's `Coordinator` holds both.
# - The assembly of `Hosts.List` and `Hosts.Get` is step H11's: `show_serial_console_report` fills in a `Host` message it is given.
# =============================================================================

from hostkeeper_config.serial_console import SerialConsole

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_proto.agent import HeartbeatRequest, SerialConsoleReport
from hostkeeper_proto.operator import Host as ProtoHost
from hostkeeper_wire import HostId, Identity

from hostkeeper_coordinator_fleet.core import Core

from hostkeeper_coordinator_groups.repository_report import cut

from hostkeeper_coordinator_alerts.host_map import HostMap
from hostkeeper_coordinator_alerts.host_show import ensure_heartbeat

comptime FACT: StaticString = "serial_console"
"""The name the report is counted under when it is dropped."""

comptime MAX_STATE: Int = 32
"""The most bytes of a report's `state`: a longer one drops the report."""

comptime MAX_DETAIL: Int = 128
"""The most bytes of a report's `detail` that are kept."""


def STATES() -> List[String]:
    """The closed set of states a report may name; any other is kept as `other`."""
    return ["applied", "reboot_pending", "failed", "unsupported"]


struct SerialConsoleReports(Copyable, Movable):
    """The last serial console report of each host."""

    var seen: HostMap[SerialConsoleReport]

    def __init__(out self):
        self.seen = HostMap[SerialConsoleReport]()

    def report_of(self, id: HostId) -> Optional[SerialConsoleReport]:
        """The last report kept of `id`; none when none is."""
        return self.seen.get(id.as_str())

    def note(mut self, id: HostId, var report: SerialConsoleReport):
        """Keeps `report` as the last of `id`."""
        self.seen.put(id.as_str(), report^)

    def forget(mut self, id: HostId):
        """Forgets the report of `id`."""
        _ = self.seen.forget(id.as_str())


def kept(said: SerialConsoleReport) -> Optional[SerialConsoleReport]:
    """What the coordinator keeps of `said`: none when its `state` is over 32 bytes or its `port` is no serial port; else the port,
    the state as named (`other` when it is not one of `STATES`) and the detail cut to 128 bytes at a character boundary."""
    if said.state.byte_length() > MAX_STATE:
        return Optional[SerialConsoleReport]()
    try:
        _ = SerialConsole.parse(said.port)
    except _:
        return Optional[SerialConsoleReport]()
    var state = String("other")
    var known = STATES()
    for i in range(len(known)):
        if known[i] == said.state:
            state = said.state.copy()
    return Optional[SerialConsoleReport](SerialConsoleReport(said.port.copy(), state^, cut(said.detail, MAX_DETAIL)))


def hear_serial_console_report[
    B: Backend
](core: Core[B], mut reports: SerialConsoleReports, who: Identity, request: HeartbeatRequest):
    """Notes what a heartbeat over gRPC from `who` said of the serial console: the report it carries, when it keeps the rules; a
    report that breaks one is counted and logged as a dropped fact (`FACT`) and the one kept before stays; a heartbeat that carries
    none leaves the one kept as it is."""
    if not request.serial_console:
        return
    var report = kept(request.serial_console.value())
    if report:
        reports.note(who.host_id, report.take())
    else:
        _ = core.note_extras_dropped(who, "the serial console report breaks a rule", [String(FACT)])


def show_serial_console_report(reports: SerialConsoleReports, id: HostId, mut host: ProtoHost):
    """Fills in `host`, as `Hosts.List` and `Hosts.Get` make it for the host `id`, with the last serial console report kept of it,
    in its heartbeat (a heartbeat of nothing is made when it shows none); a host with no report is left as it is."""
    var report = reports.report_of(id)
    if report:
        ensure_heartbeat(host)
        host.heartbeat.value().serial_console = report^
