# =============================================================================
# host_health.mojo -- host health: what the coordinator does with the health a daemon reports in its heartbeat.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/host_health.rs (docs/design/host-health-alerts.md): the feature by which a daemon reports
# its host's hardware health (the heartbeat's field `health`) and is answered the records written
# (`HeartbeatResponse.health_written`).
#
# This coordinator advertises `HOST_HEALTH_FEATURE` (the fleet's `FEATURES` and `OFFERED`, so a daemon names it once a reply
# advertised it) and reads the health of every gRPC heartbeat whose daemon announces it, after the heartbeat is taken (`hear_health`):
# the records of the health are written to the host's hardware event log (`write_hardware_events`), the health is kept as the host's
# last (`HealthReports`, in memory: a restart forgets it until the next heartbeat), its capacity and boot are judged against the
# host's baseline (`judge_health`), and the answer names the ids of the records written. A health that breaks a bound of
# `hostkeeper.agent.v1.HostHealth` is dropped whole, counted as the dropped fact `FACT`, and none of its records is named written.
# A coordinator that does not advertise the feature, and a daemon that does not announce it, keep and write nothing.
#
# Differences from the Rust:
# - `hear_health` is a free function over the fleet's `Core`, the enrollment, the log, the baselines and the reports it is given,
#   where the Rust's is a method of a `Coordinator` that holds them; the gRPC heartbeat that calls it is step H11's.
# - `HealthReports.last` and `all` give a copy of a report; `all` is the hosts' ids in order (`hosts`), with `last` of each.
# =============================================================================

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_proto.host_health import HostHealth
from hostkeeper_wire import HostId, Identity

from hostkeeper_coordinator_fleet.consts import HOST_HEALTH_FEATURE
from hostkeeper_coordinator_fleet.core import Core

from hostkeeper_coordinator_groups.seams import EnrolledHosts

from log import ArgStr, Field, warn

from hostkeeper_coordinator_alerts.baseline_store import BaselineStore, judge_health
from hostkeeper_coordinator_alerts.hardware_calls import write_hardware_events
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog, HardwareLogError
from hostkeeper_coordinator_alerts.host_map import HostMap

comptime FEATURE: StaticString = HOST_HEALTH_FEATURE
"""The feature by which a daemon reports its host's health."""

comptime FACT: StaticString = "health"
"""The name a health is counted under when it is dropped."""


struct HealthReports(Copyable, Movable):
    """The last health each host reported, in memory."""

    var reports: HostMap[HostHealth]

    def __init__(out self):
        self.reports = HostMap[HostHealth]()

    def last(self, host: HostId) -> Optional[HostHealth]:
        """The last health kept of `host`; none when none is."""
        return self.reports.get(host.as_str())

    def hosts(self) -> List[String]:
        """The hosts a health is kept of, in the order of their ids."""
        return self.reports.hosts()

    def note(mut self, host: HostId, var health: HostHealth):
        """Keeps `health` as the last of `host`; a health that lists no sources keeps the sources of the one before it."""
        if len(health.sources) == 0:
            var before = self.reports.get(host.as_str())
            if before:
                health.sources = before.value().sources.copy()
        self.reports.put(host.as_str(), health^)

    def forget(mut self, host: HostId):
        """Forgets the health of `host`."""
        _ = self.reports.forget(host.as_str())


def _advertises[B: Backend](core: Core[B], name: String) -> Bool:
    """Whether this coordinator advertises the feature `name`."""
    for i in range(len(core.features)):
        if core.features[i] == name:
            return True
    return False


def hear_health[
    B: Backend, E: EnrolledHosts, L: HardwareLog, S: BaselineStore
](
    core: Core[B],
    enrolled: E,
    log: L,
    baselines: S,
    mut reports: HealthReports,
    who: Identity,
    announced: Bool,
    var health: Optional[HostHealth],
) -> List[String]:
    """Hears the health of a gRPC heartbeat from `who`, whose daemon did (`announced`) or did not announce the feature: writes its
    records to the host's hardware event log, judges its capacity and boot against the host's baseline, and keeps it as the host's
    last. Answers the ids of the records written: all of them, or none.

    Nothing is heard without a health, without the announcement, or when this coordinator does not advertise the feature. A health
    that breaks a bound is dropped whole and counted (`FACT`); a log that cannot be written leaves no record named, and the health
    is still kept and judged; baselines that cannot be read or written only warn."""
    if not health or not announced or not _advertises(core, String(FEATURE)):
        return List[String]()
    var heard = health.take()
    var host = who.host_id.copy()
    var written = List[String]()
    try:
        write_hardware_events(core, enrolled, log, host, heard)
        for i in range(len(heard.events)):
            written.append(heard.events[i].event_id.copy())
    except failure:
        if failure.kind == HardwareLogError.REFUSED:
            _ = core.note_extras_dropped(
                who, "the host health is refused: " + String(failure.health.value()), [String(FACT)]
            )
            return List[String]()
        warn["the records of a host's health were not written", "hostkeeper_coordinator_alerts.host_health"](
            Field("host_id", ArgStr(host.as_str())), Field("why", ArgStr(failure.why.copy()))
        )
    try:
        judge_health(core, enrolled, log, baselines, host, heard)
    except why:
        warn["the capacity of a host's health was not judged", "hostkeeper_coordinator_alerts.host_health"](
            Field("host_id", ArgStr(host.as_str())), Field("why", ArgStr(why.why.copy()))
        )
    reports.note(host, heard^)
    return written^
