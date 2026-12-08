//! The likely cause of a service alert (`docs/design/host-health-alerts.md`, section 5.3): the
//! effect (a job agent's crash loop) is seen, the cause (a lost DIMM) is not, so the coordinator
//! joins them by host and boot.
//!
//! A `service_unhealthy` or `service_crash_loop` alert of a host gets a likely cause for each
//! open alert of the same host that is a `capacity_regressed`, an `unexpected_reboot`, or a
//! critical `hardware_fault`, and that is of the boot the host is in (its last health's): one of
//! its records was read in that boot and either happened in it, or happened before it (a record
//! `of_previous_boot`) at most [`super::Thresholds::cause_window_secs`] before the boot began.
//! Which came first does not matter: the daemon may report the short memory after the service went
//! bad. The effect's `likely_cause` names each cause (its kind and its message, which names the
//! part); the cause's names each effect (its kind and service).
//!
//! A link is of time and place and says "likely": a wrong link is worse than none, so a warning of
//! `hardware_fault`, `storage_failing` (a disk, or a filesystem nearly full) and `bmc_missing` are
//! never a cause, nor is an alert of another boot or of no boot, nor one of a host group (it names
//! no host).

use std::collections::{BTreeMap, BTreeSet};

use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use super::log_alerts::HealthFacts;
use super::{Alert, Kind};
use crate::hardware_log::Record;

/// Whether `alert` is of a kind that can be the likely cause of a service alert.
fn can_cause(alert: &Alert) -> bool {
    match alert.subject.kind {
        Kind::CapacityRegressed | Kind::UnexpectedReboot => true,
        Kind::HardwareFault => alert.said.severity == Some(proto::AlertSeverity::Critical),
        _ => false,
    }
}

/// Whether `alert` is a service alert of one host.
fn is_effect(alert: &Alert) -> bool {
    matches!(
        alert.subject.kind,
        Kind::ServiceUnhealthy | Kind::ServiceCrashLoop
    ) && !alert.subject.host.is_empty()
}

/// The boot a host is in, as its last health said it.
struct Boot<'a> {
    id: &'a str,
    /// When it began, unix seconds.
    began: u64,
}

impl Boot<'_> {
    /// Whether `record` is of this boot: read in it, and happened in it or at most `window`
    /// seconds before it began.
    fn holds(&self, record: &Record, window: u64) -> bool {
        record.boot_id == self.id
            && (!record.of_previous_boot || record.time_unix.saturating_add(window) >= self.began)
    }
}

/// Fills the `likely_cause` of the service alerts of `alerts` and of their causes, from `facts`,
/// with `window` the seconds before a boot a record of the boot before may be.
pub(super) fn link(alerts: &mut [Alert], facts: &HealthFacts, window: u64) {
    // The causes of each host: the index of each alert that is one.
    let mut causes: BTreeMap<&str, Vec<usize>> = BTreeMap::new();
    for (place, alert) in alerts.iter().enumerate() {
        if !can_cause(alert) {
            continue;
        }
        let host = alert.subject.host.as_str();
        let Some(health) = facts
            .last
            .iter()
            .find(|(id, _)| id.as_str() == host)
            .map(|(_, health)| health)
            .filter(|health| !health.boot_id.is_empty())
        else {
            continue;
        };
        let boot = Boot {
            id: &health.boot_id,
            began: health.boot_unix,
        };
        let records = facts
            .records
            .iter()
            .find(|(id, _)| id.as_str() == host)
            .map(|(_, records)| records.as_slice())
            .unwrap_or_default();
        let events: BTreeSet<&str> = alert.said.events.iter().map(String::as_str).collect();
        let of_boot = records
            .iter()
            .any(|record| events.contains(record.event_id.as_str()) && boot.holds(record, window));
        if of_boot {
            causes.entry(host).or_default().push(place);
        }
    }
    let mut named: Vec<(usize, Vec<String>)> = Vec::new();
    let mut effects_of: BTreeMap<usize, Vec<String>> = BTreeMap::new();
    for (place, alert) in alerts.iter().enumerate() {
        if !is_effect(alert) {
            continue;
        }
        let Some(found) = causes.get(alert.subject.host.as_str()) else {
            continue;
        };
        let words = found
            .iter()
            .map(|&cause| {
                let cause_alert = &alerts[cause];
                effects_of.entry(cause).or_default().push(format!(
                    "{} of {}",
                    alert.subject.kind.log_token(),
                    alert.subject.service
                ));
                format!(
                    "{}: {}",
                    cause_alert.subject.kind.log_token(),
                    cause_alert.message
                )
            })
            .collect();
        named.push((place, words));
    }
    for (place, words) in named {
        alerts[place].said.likely_cause = words.join("; ");
    }
    for (place, effects) in effects_of {
        alerts[place].said.likely_cause = format!("likely cause of {}", effects.join(", "));
    }
}

#[cfg(test)]
#[path = "alerts_cause_tests.rs"]
mod tests;
