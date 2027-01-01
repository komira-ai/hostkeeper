# =============================================================================
# prerequisite_alerts.mojo -- the `prerequisite_failed` alerts: one for each host whose last prerequisites report holds a failed state.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_prerequisites.rs: `prerequisite_failures`. It names each failed prerequisite, its
# failures in a row, the Unix time of its next try and its reason. A report kept for a host that left the fleet, or whose daemon no
# longer announces `prerequisites-v1`, raises none.
# =============================================================================

from hostkeeper_decide.fleet import Fleet
from hostkeeper_proto.agent import PrerequisiteStatus, PrerequisitesReport
from hostkeeper_wire import HostId

from hostkeeper_coordinator_groups.prerequisites import FEATURE

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject
from hostkeeper_coordinator_alerts.host_map import HostMap
from hostkeeper_coordinator_alerts.kind import Kind


def prerequisite_failures(fleet: Fleet, reports: HostMap[PrerequisitesReport]) -> List[Alert]:
    """`prerequisite_failed`: each host of the fleet whose last heartbeat announced `prerequisites-v1` and whose last
    prerequisites report holds a failed state, in the order of the hosts, with each failed prerequisite."""
    var out = List[Alert]()
    var hosts = reports.hosts()
    for i in range(len(hosts)):
        var id: HostId
        try:
            id = HostId.parse(hosts[i])
        except _:
            continue
        if not fleet.announced(id, String(FEATURE)):
            continue
        var held = reports.get(hosts[i])
        var report = held.take()
        var failed = List[String]()
        for j in range(len(report.states)):
            ref state = report.states[j]
            if state.status.number() == PrerequisiteStatus.PREREQUISITE_STATUS_FAILED:
                failed.append(
                    state.name
                    + " failed "
                    + String(state.failures)
                    + " in a row, next try at unix "
                    + String(state.next_try_unix)
                    + ": "
                    + state.reason
                )
        if len(failed) == 0:
            continue
        out.append(
            Alert(
                Subject.of(Kind.PREREQUISITE_FAILED, host=hosts[i]),
                hosts[i]
                + " cannot make sure of its host prerequisites ("
                + "; ".join(failed)
                + "); its daemon tries again by itself, and until it succeeds the host lacks what its host group needs",
                Said(),
            )
        )
    return out^
