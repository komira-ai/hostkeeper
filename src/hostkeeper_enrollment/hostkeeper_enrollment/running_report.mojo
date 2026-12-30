# =============================================================================
# running_report.mojo -- what a host's daemon said it runs, as the store keeps it: the conversions and the comparison.
# =============================================================================
#
# The port of the methods of `HostRunning` of crates/hostkeeper-enrollment/src/enroll/running.rs (`of_pb`, `to_pb`,
# `keeping_installers_of` and its `PartialEq`). The structs are `rows.RunningReport` and `rows.ServiceReport`
# (`store_running` re-exports them); `EnrolledHost` holds one, so they live in `rows`, and these free functions live below
# `store_core` and `store_running`, which both use them.
#
# Differences from the Rust code:
# - Equality is `reports_same`: the generated messages and these structs are not `Equatable`.
# =============================================================================

from hostkeeper_enrollment.rows import RunningReport, ServiceReport
from hostkeeper_enrollment_store.store import Running, RunningBmc, RunningService


def services_same(a: ServiceReport, b: ServiceReport) -> Bool:
    """Whether the two say the same of one service."""
    if a.service != b.service or a.version != b.version or a.installer != b.installer:
        return False
    if Bool(a.updating) != Bool(b.updating):
        return False
    return not Bool(a.updating) or a.updating.value() == b.updating.value()


def reports_same(a: RunningReport, b: RunningReport) -> Bool:
    """Whether the two say the same of the daemon and of every service, in the same order."""
    if a.agent_name != b.agent_name or a.agent_version != b.agent_version:
        return False
    if len(a.services) != len(b.services):
        return False
    for i in range(len(a.services)):
        if not services_same(a.services[i], b.services[i]):
            return False
    return True


def keeping_installers_of(said: RunningReport, kept: Optional[RunningReport]) -> RunningReport:
    """`said`, with the installer of each service whose installer is empty (not known) taken from the same service in
    `kept`, when that has one."""
    var out = said.copy()
    if not kept:
        return out^
    for i in range(len(out.services)):
        if out.services[i].installer.byte_length() != 0:
            continue
        for j in range(len(kept.value().services)):
            if kept.value().services[j].service == out.services[i].service:
                out.services[i].installer = kept.value().services[j].installer.copy()
                break
    return out^


def report_to_record(report: RunningReport, at_unix: UInt64, bmc: Optional[RunningBmc]) -> Running:
    """The record of `report`, taken from a heartbeat accepted at `at_unix`, with the BMC the record kept."""
    var services = List[RunningService]()
    for i in range(len(report.services)):
        services.append(
            RunningService(
                report.services[i].service.copy(),
                report.services[i].version.copy(),
                report.services[i].installer.copy(),
                report.services[i].updating.copy(),
            )
        )
    return Running(report.agent_name.copy(), report.agent_version.copy(), services^, at_unix, bmc.copy())


def report_of_record(record: Running) -> RunningReport:
    """What `record` holds."""
    var services = List[ServiceReport]()
    for i in range(len(record.services)):
        services.append(
            ServiceReport(
                record.services[i].service.copy(),
                record.services[i].version.copy(),
                record.services[i].installer.copy(),
                record.services[i].updating.copy(),
            )
        )
    return RunningReport(record.agent_name.copy(), record.agent_version.copy(), services^)
