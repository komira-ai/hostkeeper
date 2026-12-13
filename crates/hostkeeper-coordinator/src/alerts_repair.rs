//! The repair cordon (`docs/design/host-health-alerts.md`, section 6): a bad-hardware alert takes
//! its host out of service, with no person in the loop, through the drain path of the maintenance
//! runs, and the host stays out until an operator puts it back.
//!
//! An alert cordons ([`cordons`]) when it is a critical `hardware_fault`, a `capacity_regressed`
//! of memory, CPUs or disks (a NIC's lost carrier does not), or a critical `storage_failing` from a
//! disk record (a nearly full filesystem, which no record names, does not). At each observation of
//! the alerts ([`Coordinator::cordon_for_repair`]), each such alert that has not cordoned its host
//! yet does so:
//!
//! - when no repair run holds the host ([`Run::holds_for_repair`]), the coordinator stores a run
//!   of its own: the one kind `repair` on the one host, no window, no batch, no drain deadline, its
//!   group's last host taken, the reason `repair: <kind> <finding>`, by `coordinator`, audited
//!   `maintenance_schedule` with the reason followed by `run <id>`;
//! - when one does, the alert joins it: `; <kind> <finding>` is added to the run's reason (cut to
//!   [`MAX_REASON_BYTES`]), audited the same way, so one host has one repair run at a time.
//!
//! Then a `note` record of the coordinator's goes to the host's hardware event log for each alert:
//! `about` the alert's first record, `raw` `repair <run id> <kind> <finding>`, its message saying
//! the host is cordoned for repair. That note is what says the alert has cordoned its host: an
//! alert whose first record a repair note is about cordons nothing again, so a host an operator
//! put back while the alert still stands (the operator may judge it wrong) is not cordoned again
//! by it; a new episode of the fault, whose first record is a new one, is. The note's id is made
//! from the host, the run and that first record, so a note written twice is one record, and a note
//! that could not be written is written at the next observation (the run is already there, so the
//! alert joins nothing twice).
//!
//! The run is started like any run's turn ([`crate::decide_maintenance`]), only when its daemon's
//! report lists `repair` on demand; a host that is silent or off, or whose daemon does not know the
//! kind yet, waits at `waiting` and is drained once it beats again with a daemon that does. While
//! the run holds the host it is offered no other run's turn, and from the order of its turn on
//! ([`Run::cordons_for_repair`]) it is ordered no package (the gate `cordoned_for_repair`,
//! [`crate::decide`]): a waiting turn cordons nothing, so a daemon that does not know `repair` can
//! still be updated to one that does. Nothing is done while a host's log could not be read: the
//! coordinator cannot tell whether an alert cordoned already.

use std::collections::BTreeMap;

use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_wire::HostId;

use super::log_alerts::HealthFacts;
use super::{Alert, Kind as AlertKind, Observed};
use crate::audit_actions::MAINTENANCE_SCHEDULE;
use crate::hardware_log::Record;
use crate::log_records::{CODE_NOTE, SOURCE_COORDINATOR, cut, digest_id};
use crate::maintenance_runs::{Kind, Run, RunHost, Step, new_id, prune};
use crate::ops::{AuditEntry, OpsError, Write};
use crate::reconcile::COORDINATOR;
use crate::service::Coordinator;

/// The longest reason of a repair run, in bytes: an operator's reason's bound.
pub(crate) const MAX_REASON_BYTES: usize = 256;

/// What the `raw` of the coordinator's repair note begins with: then the run's id, the alert's
/// kind and its finding.
pub(crate) const REPAIR_RAW: &str = "repair ";

/// The components whose shortage (`capacity_regressed`) cordons a host: not a NIC's (`pcie`).
const SHORT_PARTS: [&str; 3] = ["memory", "cpu", "disk"];

/// Whether `alert` cordons its host for repair: it is derived from records of the host's log, and
/// is a critical `hardware_fault`, a `capacity_regressed` of memory, CPUs or disks, or a critical
/// `storage_failing` (a nearly full filesystem names no record, so never cordons).
pub(crate) fn cordons(alert: &Alert) -> bool {
    let critical = alert.said.severity == Some(proto::AlertSeverity::Critical);
    !alert.said.events.is_empty()
        && match alert.subject.kind {
            AlertKind::HardwareFault | AlertKind::StorageFailing => critical,
            AlertKind::CapacityRegressed => SHORT_PARTS.contains(&alert.said.component.as_str()),
            _ => false,
        }
}

/// `<kind> <finding>`: what a repair run's reason and note name of the alert that cordoned it.
fn named(alert: &Alert) -> String {
    format!(
        "{} {}",
        alert.subject.kind.log_token(),
        alert.subject.finding
    )
}

/// Whether `records`, a host's log, hold the coordinator's repair note about `anchor`, the first
/// record of an alert: the alert has cordoned the host already.
fn noted(records: &[Record], anchor: &str) -> bool {
    records.iter().any(|record| {
        record.source == SOURCE_COORDINATOR
            && record.code == CODE_NOTE
            && record.about == anchor
            && record.raw.starts_with(REPAIR_RAW)
    })
}

/// The alerts of `observed` that cordon their host and have not cordoned it yet, by host, each
/// host's in the order observed; none when a log could not be read.
fn fresh<'a>(observed: &'a [Observed], facts: &HealthFacts) -> BTreeMap<HostId, Vec<&'a Alert>> {
    let mut by_host: BTreeMap<HostId, Vec<&Alert>> = BTreeMap::new();
    if !facts.read {
        return by_host;
    }
    let cordoning = observed
        .iter()
        .map(|one| &one.alert)
        .filter(|alert| cordons(alert))
        .filter_map(|alert| Some((alert.subject.host.parse::<HostId>().ok()?, alert)));
    for (host, alert) in cordoning {
        let records = facts.records.get(&host).map_or(&[][..], Vec::as_slice);
        if !noted(records, &alert.said.events[0]) {
            by_host.entry(host).or_default().push(alert);
        }
    }
    by_host
}

/// The repair run of the coordinator's for `host`, in the group `group` (empty: none), scheduled
/// at `unix` with the id `id` for `reason`.
fn repair_run(id: String, host: &HostId, group: &str, reason: String, unix: u64) -> Run {
    Run {
        id,
        kinds: vec![Kind::Repair],
        host_ids: vec![host.as_str().to_owned()],
        host_group: String::new(),
        window_start_unix: 0,
        window_end_unix: 0,
        batch: None,
        drain_deadline_secs: Some(0),
        take_last_host: true,
        reason,
        by: COORDINATOR.to_owned(),
        scheduled_unix: unix,
        cancelled_unix: None,
        xcode_sha256: String::new(),
        hosts: vec![RunHost {
            host_id: host.as_str().to_owned(),
            host_group: group.to_owned(),
            step: Step::Waiting,
            since_unix: 0,
            kinds: vec![Kind::Repair],
            applied: Vec::new(),
            skipped_because: None,
            reason: String::new(),
            offered_again: 0,
            baked_beats: 0,
            queued: None,
            order_try: 0,
        }],
    }
}

/// The coordinator's `maintenance_schedule` entry of the repair run `run_id` of `host` in `group`
/// (empty: none), for `reason`.
fn entry(host: &HostId, group: &str, run_id: &str, reason: &str) -> AuditEntry {
    let mut entry = AuditEntry::new(COORDINATOR, MAINTENANCE_SCHEDULE);
    entry.node_id = Some(host.as_str().to_owned());
    entry.host_group = Some(group.to_owned()).filter(|group| !group.is_empty());
    entry.reason = Some(format!("{reason} run {run_id}"));
    entry
}

/// The coordinator's note that `alert` cordoned `host` for repair in the run `run_id` at `unix`,
/// read in the boot `boot_id` (empty when unknown).
fn note(host: &HostId, run_id: &str, alert: &Alert, unix: u64, boot_id: &str) -> Record {
    let anchor = &alert.said.events[0];
    let what = named(alert);
    Record {
        host_id: host.as_str().to_owned(),
        event_id: digest_id("note", &[host.as_str(), "repair", run_id, anchor]),
        time_unix: unix,
        boot_id: boot_id.to_owned(),
        component: if alert.said.component.is_empty() {
            "host".to_owned()
        } else {
            alert.said.component.clone()
        },
        severity: "info".to_owned(),
        state: "event".to_owned(),
        source: SOURCE_COORDINATOR.to_owned(),
        code: CODE_NOTE.to_owned(),
        message: format!("cordoned for repair: {what}; drained and held until put back"),
        raw: format!("{REPAIR_RAW}{run_id} {what}"),
        about: anchor.clone(),
        by: COORDINATOR.to_owned(),
        ..Record::default()
    }
}

impl Coordinator {
    /// Cordons for repair each host of `observed` with an alert that cordons ([`cordons`]) and has
    /// not cordoned it yet, by the facts of host health the observation read: one change of the
    /// ops store that stores a repair run for each such host that has none, and adds the alerts
    /// to the reason of the one it has, audited `maintenance_schedule` by `coordinator`; then a
    /// note to each host's log for each alert. A change the store refuses, or a note that could
    /// not be written, is logged, and the next observation makes it again.
    pub(super) fn cordon_for_repair(&self, observed: &[Observed], facts: &HealthFacts) {
        let fresh = fresh(observed, facts);
        if fresh.is_empty() {
            return;
        }
        let groups: BTreeMap<&HostId, String> = fresh
            .keys()
            .map(|host| {
                let group = self
                    .enrolled_host(host.as_str())
                    .ok()
                    .flatten()
                    .map(|enrolled| enrolled.host_group)
                    .unwrap_or_default();
                (host, group)
            })
            .collect();
        let unix = self.ops.unix_now();
        let mut runs: BTreeMap<&HostId, String> = BTreeMap::new();
        let stored = self.ops.decide_changes(Write::BeforeMemory, |state| {
            let mut audit = Vec::new();
            for (host, alerts) in &fresh {
                let group = groups[host].as_str();
                let open = state
                    .maintenance_runs
                    .iter_mut()
                    .find(|run| run.holds_for_repair(host.as_str()));
                let run_id = match open {
                    Some(run) => {
                        let mut reason = run.reason.clone();
                        for alert in alerts {
                            let what = named(alert);
                            if !reason.contains(&what) {
                                reason = cut(&format!("{reason}; {what}"), MAX_REASON_BYTES);
                            }
                        }
                        if reason != run.reason {
                            run.reason = reason;
                            audit.push(entry(host, group, &run.id, &run.reason));
                        }
                        run.id.clone()
                    }
                    None => {
                        let names: Vec<String> = alerts.iter().map(|alert| named(alert)).collect();
                        let reason =
                            cut(&format!("repair: {}", names.join("; ")), MAX_REASON_BYTES);
                        let id = new_id(&state.maintenance_runs, unix);
                        audit.push(entry(host, group, &id, &reason));
                        state.maintenance_runs.push(repair_run(
                            id.clone(),
                            host,
                            group,
                            reason,
                            unix,
                        ));
                        prune(&mut state.maintenance_runs, unix);
                        id
                    }
                };
                runs.insert(host, run_id);
            }
            Ok::<_, OpsError>(audit)
        });
        if let Err(why) = stored {
            tracing::warn!(%why, "a repair cordon was not stored; the next observation tries again");
            return;
        }
        for (host, alerts) in &fresh {
            let run_id = &runs[host];
            let boot = facts
                .last
                .get(host)
                .map(|health| health.boot_id.clone())
                .unwrap_or_default();
            let notes = alerts
                .iter()
                .map(|alert| note(host, run_id, alert, unix, &boot))
                .collect();
            if let Err(why) = self.write_own_records(host, notes) {
                tracing::warn!(
                    %why,
                    host = %host,
                    run = %run_id,
                    "a repair cordon's note was not written; the next observation writes it"
                );
            }
        }
    }
}

#[cfg(test)]
#[path = "alerts_repair_tests.rs"]
mod tests;
