//! The journal of the alerts of hosts (`docs/design/host-health-alerts.md`, section 5.2): for every
//! alert that names a host, the coordinator writes the host's log an `alert_raised` record when
//! the alert is first observed and an `alert_cleared` record when it ends, so the host's log holds
//! the whole history of its alerts, hardware or not; and the end is logged at info level,
//! `alert=cleared`, as the raising is logged at error level by the book ([`super::Book`]).
//!
//! The journal reads the host's log, not the coordinator's memory: an alert is raised when the
//! host's log holds no open `alert_raised` record (one no `alert_cleared` record is about) for it,
//! and an open record whose alert is no longer found is cleared. So a restarted coordinator, or
//! another one over the same database, neither raises an alert twice nor leaves one open. Every id
//! is made by [`digest_id`] from the alert and its episode (its first record, else the second it
//! was first observed), so two coordinators that write the same record write one.
//!
//! An alert is the same alert, for the journal, while its kind, host, service, version, request,
//! other host, group and finding are: the key a record's `raw` holds (`alert <digest>`). An alert
//! that ends and comes back is a new episode: a record of its own.
//!
//! Nothing is written when a log could not be read for the observation ([`HealthFacts::read`]): an
//! alert derived from less than the log holds would clear what stands.

use std::collections::{BTreeMap, BTreeSet};

use hostkeeper_wire::HostId;

use super::log_alerts::{HealthFacts, severity_token};
use super::{Alert, Observed};
use crate::hardware_log::Record;
use crate::log_records::{CODE_ALERT_CLEARED, CODE_ALERT_RAISED, SOURCE_COORDINATOR, digest_id};
use crate::service::Coordinator;

/// The component of a record about an alert that names none: the host itself.
const HOST: &str = "host";

/// The key of `alert` in the journal: a digest of what makes it the same alert.
fn key_of(alert: &Alert) -> String {
    let subject = &alert.subject;
    digest_id(
        "key",
        &[
            subject.kind.log_token(),
            &subject.host,
            &subject.service,
            &subject.version,
            &subject.request,
            &subject.other_host,
            &subject.group,
            &subject.finding,
        ],
    )
}

/// The `raw` of the records about the alert whose key is `key`.
fn raw_of(key: &str) -> String {
    format!("alert {key}")
}

/// An alert that names the host being journaled, with its key and the `raw` of its records.
struct Found<'a> {
    key: String,
    raw: String,
    observed: &'a Observed,
}

/// The record that raises `observed`, whose key is `key`, on a host in the boot `boot`.
fn raised(observed: &Observed, key: &str, boot: &str) -> Record {
    let alert = &observed.alert;
    let episode = alert
        .said
        .events
        .first()
        .map_or_else(|| observed.first_unix.to_string(), Clone::clone);
    let severity = alert.said.severity.unwrap_or(alert.subject.kind.severity());
    let component = if alert.said.component.is_empty() {
        HOST.to_owned()
    } else {
        alert.said.component.clone()
    };
    Record {
        event_id: digest_id("alert_raised", &[key, &episode]),
        time_unix: observed.first_unix,
        boot_id: boot.to_owned(),
        component,
        severity: severity_token(severity).to_owned(),
        state: "asserted".to_owned(),
        source: SOURCE_COORDINATOR.to_owned(),
        code: CODE_ALERT_RAISED.to_owned(),
        message: format!("{}: {}", alert.subject.kind.log_token(), alert.message),
        raw: raw_of(key),
        ..Record::default()
    }
}

/// The kind token of the alert the record `raised` raised: its message's first words.
fn token_of(raised: &Record) -> &str {
    raised.message.split(": ").next().unwrap_or_default()
}

/// The record that ends the alert `raised` raised, at `now`, on a host in the boot `boot`.
fn cleared(raised: &Record, now: u64, boot: &str) -> Record {
    Record {
        event_id: digest_id("alert_cleared", &[&raised.event_id]),
        time_unix: now,
        boot_id: boot.to_owned(),
        component: raised.component.clone(),
        severity: "info".to_owned(),
        state: "deasserted".to_owned(),
        source: SOURCE_COORDINATOR.to_owned(),
        code: CODE_ALERT_CLEARED.to_owned(),
        message: format!("{}: ended", token_of(raised)),
        raw: raised.raw.clone(),
        about: raised.event_id.clone(),
        ..Record::default()
    }
}

/// The `alert_raised` records of `records` that no `alert_cleared` record is about.
fn open_raised(records: &[Record]) -> Vec<&Record> {
    let ended: BTreeSet<&str> = records
        .iter()
        .filter(|record| record.code == CODE_ALERT_CLEARED)
        .map(|record| record.about.as_str())
        .collect();
    records
        .iter()
        .filter(|record| {
            record.code == CODE_ALERT_RAISED
                && record.source == SOURCE_COORDINATOR
                && !ended.contains(record.event_id.as_str())
        })
        .collect()
}

impl Coordinator {
    /// Writes the journal of `observed`, the alerts an observation found, given the facts `facts`
    /// it read: for each host that is heard or that an alert names, a raising for each alert of
    /// the host with no open raising in its log, and a clearing, with its info line, for each open
    /// raising whose alert was not found. A host whose log cannot be written is logged and left;
    /// the next observation does it again. Nothing is done when `facts` says a log was not read.
    pub(super) fn journal_alerts(&self, observed: &[Observed], facts: &HealthFacts) {
        if !facts.read {
            return;
        }
        let mut named: BTreeMap<HostId, Vec<&Observed>> = BTreeMap::new();
        for one in observed {
            if let Ok(host) = one.alert.subject.host.parse::<HostId>() {
                named.entry(host).or_default().push(one);
            }
        }
        let hosts: BTreeSet<&HostId> = facts.records.keys().chain(named.keys()).collect();
        for host in hosts {
            let current = named.get(host).map(Vec::as_slice).unwrap_or_default();
            self.journal_host(host, current, facts);
        }
    }

    /// The journal of one host: `current` are the alerts that name it.
    fn journal_host(&self, host: &HostId, current: &[&Observed], facts: &HealthFacts) {
        let fetched: Vec<Record>;
        let records: &[Record] = match facts.records.get(host) {
            Some(held) => held,
            None => {
                fetched = match self.host_records(host) {
                    Ok(read) => read,
                    Err(why) => {
                        tracing::warn!(%why, host_id = %host, "the hardware event log of a host an alert names could not be read: its alerts are not journaled");
                        return;
                    }
                };
                &fetched
            }
        };
        let boot = facts
            .last
            .get(host)
            .map_or("", |health| health.boot_id.as_str());
        let found: Vec<Found<'_>> = current
            .iter()
            .map(|one| {
                let key = key_of(&one.alert);
                Found {
                    raw: raw_of(&key),
                    key,
                    observed: one,
                }
            })
            .collect();
        let open = open_raised(records);
        let standing: BTreeSet<&str> = open.iter().map(|record| record.raw.as_str()).collect();
        let mut written: Vec<Record> = found
            .iter()
            .filter(|one| !standing.contains(one.raw.as_str()))
            .map(|one| raised(one.observed, &one.key, boot))
            .collect();
        let found_raws: BTreeSet<&str> = found.iter().map(|one| one.raw.as_str()).collect();
        let ended: Vec<&Record> = open
            .into_iter()
            .filter(|record| !found_raws.contains(record.raw.as_str()))
            .collect();
        let now = self.ops.unix_now();
        written.extend(ended.iter().map(|record| cleared(record, now, boot)));
        if written.is_empty() {
            return;
        }
        if let Err(why) = self.write_own_records(host, written) {
            tracing::warn!(%why, host_id = %host, "the alerts of a host could not be journaled in its log: the next observation tries again");
            return;
        }
        for record in ended {
            tracing::info!(
                alert = "cleared",
                kind = %token_of(record),
                host = %host,
                raised = %record.event_id,
                "{}",
                record.message
            );
        }
    }
}

#[cfg(test)]
#[path = "alerts_journal_tests.rs"]
mod tests;
