# =============================================================================
# derive.mojo -- every alert of the fleet, the ops state, the services and what the enrollment store says, at a time: one derivation
# per kind.
# =============================================================================
#
# Ports `derive` and `derive_in` of crates/hostkeeper-coordinator/src/alerts.rs. Pure: it reads nothing but its arguments, and nothing
# changes. The same derivation answers `Alerts.List` and writes the error log lines (the book, book.mojo), so the two cannot disagree.
#
# The order of the derivations is the contract (the first alert of a subject stands): the halts (a host group's, once the coordinator
# holds one), the requests waiting, the duplicates, the duplicate claims, the failed canaries, the hosts held on a bad version, the hosts
# abandoned, the silent hosts, the certificate, the database, the trusted roots, the prerequisites, the Xcode release waiting, the
# Xcode versions taken, the updates due, the failures of the hosts, the maintenance halted and not back, the hosts silent mid-update,
# the host health of the logs, the services, and the hosts refusing jobs; then the sort by subject, the first of each subject, and the
# link of each service alert to the hardware alert that is its likely cause.
#
# Differences from the Rust: the fleet is the coordinator's `FleetState` (the derivations that read the canaries that failed a release
# and the trusted roots the hosts said need it); `derive` is `derive_in` with no host group.
# =============================================================================

from hostkeeper_decide.services import Services

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.silent import silent_updates
from hostkeeper_coordinator_groups.placements import refusing_hosts
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_coordinator_alerts import cause, failures, log_alerts, maintenance_alerts, prerequisite_alerts, service_alerts
from hostkeeper_coordinator_alerts.alerts import Alert, At, sorted_alerts
from hostkeeper_coordinator_alerts.derivations import (
    abandoned,
    cert_near_expiry,
    duplicate_claims,
    duplicates,
    failed_canaries,
    halts,
    held_on_bad_versions,
    managed,
    store_unreachable,
    trusted_roots,
    waiting_for_operator,
)
from hostkeeper_coordinator_alerts.enrollment_facts import EnrollmentFacts
from hostkeeper_coordinator_alerts.fleet_alerts import host_refuses_jobs, silent_while_updating
from hostkeeper_coordinator_alerts.group_alerts import halts_in
from hostkeeper_coordinator_alerts.thresholds import Thresholds
from hostkeeper_coordinator_alerts.updates import updates_due
from hostkeeper_coordinator_alerts.xcode_alerts import version_taken, xcode_release_waiting


def derive(
    state: FleetState, ops: OpsState, services: Services, enrollment: EnrollmentFacts, at: At, thresholds: Thresholds
) -> List[Alert]:
    """Every alert of `state`, `ops`, `services` and `enrollment` at `at`, by subject: one derivation per kind."""
    return derive_in(state, ops, services, HostGroups(), enrollment, at, thresholds)


def derive_in(
    state: FleetState,
    ops: OpsState,
    services: Services,
    groups: HostGroups,
    enrollment: EnrollmentFacts,
    at: At,
    thresholds: Thresholds,
) -> List[Alert]:
    """`derive` for a coordinator that may hold the host groups `groups`: with none it is `derive`; with some, the halts are the
    groups' (`halts_in`) and a package a group lists is a service for the alerts that read a service's marks and hosts."""
    var packages = managed(services, groups)
    var alerts: List[Alert]
    if groups.is_empty():
        alerts = halts(ops, services)
    else:
        alerts = halts_in(ops, groups)
    alerts.extend(waiting_for_operator(enrollment))
    alerts.extend(duplicates(enrollment))
    alerts.extend(duplicate_claims(enrollment))
    alerts.extend(failed_canaries(state, ops, packages))
    alerts.extend(held_on_bad_versions(state, ops, packages))
    alerts.extend(abandoned(ops, packages))
    alerts.extend(maintenance_alerts.silent_hosts(state.fleet, ops, at.now, thresholds.silent_after))
    alerts.extend(cert_near_expiry(enrollment, at.unix, thresholds.cert_window_secs))
    alerts.extend(store_unreachable(state))
    alerts.extend(trusted_roots(state))
    alerts.extend(prerequisite_alerts.prerequisite_failures(state.fleet, enrollment.prerequisites))
    alerts.extend(xcode_release_waiting(enrollment.xcode_waiting))
    alerts.extend(version_taken(enrollment.xcode_taken))
    alerts.extend(updates_due(state.fleet, enrollment.due))
    alerts.extend(failures.of_hosts(state, ops, services, groups, enrollment.wanted, at))
    alerts.extend(maintenance_alerts.halted(ops))
    alerts.extend(maintenance_alerts.not_back(ops))
    alerts.extend(silent_while_updating(silent_updates(state.fleet, packages, at.now)))
    alerts.extend(log_alerts.derive(ops, enrollment.health, at))
    alerts.extend(service_alerts.derive(ops, enrollment.health, at, thresholds))
    alerts.extend(host_refuses_jobs(refusing_hosts(state.fleet, enrollment.refusing, at.now)))
    var sorted = sorted_alerts(alerts^)
    cause.link(sorted, enrollment.health, thresholds.cause_window_secs)
    return sorted^
