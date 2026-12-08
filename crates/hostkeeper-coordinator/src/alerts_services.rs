//! The alerts of a host's managed services (`docs/design/host-health-alerts.md`, section 5.1):
//! `service_unhealthy` and `service_crash_loop`, derived from what each host's last gRPC heartbeat
//! said of its services ([`crate::service_health`]) and from when each service became unhealthy
//! (`unhealthy_since`, kept in the operations store, so every coordinator and a restarted one
//! count from the same second).
//!
//! - `service_unhealthy`: a service whose health is `unhealthy` and has been since at least
//!   [`Thresholds::unhealthy_secs`] (`--alert-unhealthy-secs`) before the observation; a warning,
//!   critical once it has been unhealthy for [`CRITICAL_AFTER_SECS`]. A heartbeat in which the
//!   service is updating or waits for its promotion does not count as unhealthy: that is a rollout's
//!   own window, judged by its verdict. It is not raised while the host is in its turn of a
//!   maintenance run, a repair cordon included. When at least [`GROUP_OUTAGE_HOSTS`] hosts of one
//!   host group, and half or more of the hosts of that group that report the service, would raise
//!   it for one service, they raise one alert of the group instead (a lease-server outage answers
//!   503 to every job agent);
//! - `service_crash_loop`: a service whose units restarted more than [`Thresholds::restarts`]
//!   (`--alert-restarts`) times in the last 10 minutes, as its daemon counts them (`NRestarts` on
//!   Linux, the `runs` ring on a Mac); critical.
//!
//! Neither names a record of the log; their raising and clearing are journaled under the component
//! `host`. Their likely cause is joined by [`super::cause`].

use std::collections::BTreeMap;

use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_wire::HostId;

use super::log_alerts::HealthFacts;
use super::maintenance_alerts::in_turn;
use super::{Alert, At, Kind, Said, Subject, Thresholds};
use crate::ops::OpsState;
use crate::service_health::ServiceSaid;

/// How long a service is unhealthy before its alert is critical: 30 minutes.
pub(crate) const CRITICAL_AFTER_SECS: u64 = 30 * 60;

/// The fewest hosts of a group whose alerts of one service are raised as one of the group.
pub(crate) const GROUP_OUTAGE_HOSTS: usize = 3;

/// A service unhealthy past the threshold on one host.
struct Unhealthy<'a> {
    host: &'a HostId,
    service: &'a str,
    said: &'a ServiceSaid,
    secs: u64,
}

impl Unhealthy<'_> {
    fn severity(&self) -> proto::AlertSeverity {
        if self.secs >= CRITICAL_AFTER_SECS {
            proto::AlertSeverity::Critical
        } else {
            proto::AlertSeverity::Warning
        }
    }
}

/// What the host said of why `said` is unhealthy: its reason token and the first bytes of its
/// health URL's reply, each when it gave one.
fn why(said: &ServiceSaid) -> String {
    let mut words = String::new();
    if let Some(reason) = said.reason.as_deref().filter(|reason| !reason.is_empty()) {
        words.push_str(&format!(" ({reason})"));
    }
    if let Some(body) = said.body.as_deref().filter(|body| !body.is_empty()) {
        words.push_str(&format!(": {body:?}"));
    }
    words
}

/// `secs` in whole minutes, as an alert says it.
fn minutes(secs: u64) -> String {
    let minutes = secs / 60;
    if minutes == 1 {
        "1 minute".to_owned()
    } else {
        format!("{minutes} minutes")
    }
}

/// The alert of one host's unhealthy service.
fn host_alert(one: &Unhealthy<'_>) -> Alert {
    Alert {
        subject: Subject {
            service: one.service.to_owned(),
            host: one.host.to_string(),
            ..Subject::of(Kind::ServiceUnhealthy)
        },
        message: format!(
            "{}: {} has been unhealthy for {}{}",
            one.host,
            one.service,
            minutes(one.secs),
            why(one.said)
        ),
        said: Said {
            severity: Some(one.severity()),
            ..Said::default()
        },
    }
}

/// The alert of the hosts `hosts` of `group` (empty for none), out of `of` that report `service`.
fn group_alert(group: &str, service: &str, hosts: &[Unhealthy<'_>], of: usize) -> Alert {
    let place = if group.is_empty() {
        "in no host group".to_owned()
    } else {
        format!("of {group}")
    };
    let critical = hosts
        .iter()
        .any(|one| one.severity() == proto::AlertSeverity::Critical);
    let first = hosts.first().map_or_else(String::new, |one| why(one.said));
    Alert {
        subject: Subject {
            service: service.to_owned(),
            group: group.to_owned(),
            ..Subject::of(Kind::ServiceUnhealthy)
        },
        message: format!(
            "{service} is unhealthy on {} of the {of} hosts {place} that run it{first}",
            hosts.len()
        ),
        said: Said {
            severity: Some(if critical {
                proto::AlertSeverity::Critical
            } else {
                proto::AlertSeverity::Warning
            }),
            ..Said::default()
        },
    }
}

/// `service_unhealthy`: each service unhealthy past the threshold on a host not in its turn of a
/// maintenance run, one alert per host and service, or one per group and service for an outage of
/// the group.
fn unhealthy(ops: &OpsState, facts: &HealthFacts, at: At, thresholds: &Thresholds) -> Vec<Alert> {
    let mut found: Vec<Unhealthy<'_>> = Vec::new();
    for (host, services) in &facts.services {
        if in_turn(ops, host.as_str()) {
            continue;
        }
        for (service, said) in services {
            let since = facts
                .unhealthy_since
                .get(host)
                .and_then(|held| held.get(service));
            let Some(since) = since.filter(|_| said.counts_unhealthy()) else {
                continue;
            };
            let secs = at.unix.saturating_sub(*since);
            if secs >= thresholds.unhealthy_secs {
                found.push(Unhealthy {
                    host,
                    service,
                    said,
                    secs,
                });
            }
        }
    }
    let group_of = |host: &HostId| facts.groups.get(host).map_or("", String::as_str);
    // How many hosts of each group report each service.
    let mut running: BTreeMap<(&str, &str), usize> = BTreeMap::new();
    for (host, services) in &facts.services {
        for service in services.keys() {
            *running
                .entry((group_of(host), service.as_str()))
                .or_default() += 1;
        }
    }
    let mut by_group: BTreeMap<(&str, &str), Vec<Unhealthy<'_>>> = BTreeMap::new();
    for one in found {
        by_group
            .entry((group_of(one.host), one.service))
            .or_default()
            .push(one);
    }
    let mut alerts = Vec::new();
    for ((group, service), hosts) in by_group {
        let of = running.get(&(group, service)).copied().unwrap_or_default();
        if hosts.len() >= GROUP_OUTAGE_HOSTS && hosts.len() * 2 >= of {
            alerts.push(group_alert(group, service, &hosts, of));
        } else {
            alerts.extend(hosts.iter().map(host_alert));
        }
    }
    alerts
}

/// `service_crash_loop`: each service whose units restarted more than the threshold in the last 10
/// minutes, one alert per host and service.
fn crash_loops(facts: &HealthFacts, thresholds: &Thresholds) -> Vec<Alert> {
    let mut alerts = Vec::new();
    for (host, services) in &facts.services {
        for (service, said) in services {
            let Some(restarts) = said
                .restarts
                .as_ref()
                .filter(|restarts| restarts.recent > thresholds.restarts)
            else {
                continue;
            };
            let mut last = String::new();
            if !restarts.last_result.is_empty() {
                last.push_str(&format!("; last result {}", restarts.last_result));
            }
            if let Some(status) = restarts.exit_status {
                last.push_str(&format!(", exit status {status}"));
            }
            let times = if restarts.recent == 1 {
                "time"
            } else {
                "times"
            };
            alerts.push(Alert {
                subject: Subject {
                    service: service.clone(),
                    host: host.to_string(),
                    ..Subject::of(Kind::ServiceCrashLoop)
                },
                message: format!(
                    "{host}: {service} restarted {} {times} in the last 10 minutes ({} in all{last})",
                    restarts.recent, restarts.count
                ),
                said: Said::default(),
            });
        }
    }
    alerts
}

/// The alerts of the hosts' services at `at`.
pub(super) fn derive(
    ops: &OpsState,
    facts: &HealthFacts,
    at: At,
    thresholds: &Thresholds,
) -> Vec<Alert> {
    let mut alerts = unhealthy(ops, facts, at, thresholds);
    alerts.extend(crash_loops(facts, thresholds));
    alerts
}

#[cfg(test)]
#[path = "alerts_services_tests.rs"]
mod tests;
