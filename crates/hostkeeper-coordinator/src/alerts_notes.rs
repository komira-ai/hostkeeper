//! `Alerts.Acknowledge` and `Alerts.Rebaseline` (`docs/design/host-health-alerts.md`, section 5.2):
//! what an operator says of an alert or of a host's capacity, with notes on what was done.
//!
//! Each call is any operator's (a CI token is refused), needs notes of 1 to 120 bytes once
//! trimmed with no control character, writes one audit entry under the caller's name (the notes as
//! its reason) and then a `note` record to the host's hardware event log
//! ([`crate::log_records`]): source `operator`, `by` the operator, `about` the first record of the
//! alert (or of the capacity assertion a rebaseline ended), `message` the notes. The log is the
//! history: an acknowledgement is a note whose `raw` names the alert's kind, severity, boot and
//! finding (`acknowledge <kind> <severity> <boot or -> <finding>`), which the alert derivation
//! reads back ([`crate::alerts`]); nothing else is stored.
//!
//! The audit entry is written first. When the log then cannot be written the call is
//! `store_failed` and the entry stands: asking again is safe, as a note's id is made from its
//! host, finding, kind, second, operator and notes, so the same call in one second writes one
//! record.

use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_wire::HostId;

use crate::alerts::Alert;
use crate::alerts::log_alerts::severity_token;
use crate::audit_actions::{ALERT_ACKNOWLEDGE, ALERT_REBASELINE};
use crate::baseline::{Capacity, RebaselineError};
use crate::hardware_log::Record;
use crate::log_records::{CODE_NOTE, SOURCE_OPERATOR, digest_id};
use crate::operator::{Caller, entry_proto};
use crate::ops::{AuditEntry, Write};
use crate::service::Coordinator;
use crate::tokens::Operator;

/// The longest notes of a call, in bytes once trimmed: a record's message is 120 bytes at most.
const MAX_NOTES_BYTES: usize = 120;

/// The longest finding of an acknowledgement, in bytes.
const MAX_FINDING_BYTES: usize = 96;

/// The component of a note whose alert names none, and of a note about a host as a whole.
const HOST: &str = "host";

/// The component of the note of a rebaseline: what it re-judges is the host's capacity.
const MEMORY: &str = "memory";

/// `text` as notes: trimmed, 1 to [`MAX_NOTES_BYTES`] bytes with no control character.
fn notes_of(text: &str) -> Result<String, proto::AlertsRefusal> {
    let notes = text.trim();
    if notes.is_empty() {
        return Err(proto::AlertsRefusal::NotesRequired);
    }
    if notes.len() > MAX_NOTES_BYTES || notes.chars().any(char::is_control) {
        return Err(proto::AlertsRefusal::InvalidRequest);
    }
    Ok(notes.to_owned())
}

/// `text` as a finding: 1 to [`MAX_FINDING_BYTES`] bytes with no control character.
fn finding_of(text: &str) -> Result<&str, proto::AlertsRefusal> {
    if text.is_empty() || text.len() > MAX_FINDING_BYTES || text.chars().any(char::is_control) {
        return Err(proto::AlertsRefusal::InvalidRequest);
    }
    Ok(text)
}

/// The token of the severity `alert` has: its own, else its kind's.
fn alert_severity(alert: &Alert) -> &'static str {
    severity_token(
        alert
            .said
            .severity
            .unwrap_or_else(|| alert.subject.kind.severity()),
    )
}

/// The note `text` of `by` about `host` at `unix`, read in the boot `boot_id` (empty when
/// unknown), with every field a note has but its id, component, `about` and `raw`.
fn note_of(host: &HostId, by: &str, unix: u64, text: &str, boot_id: &str) -> Record {
    Record {
        host_id: host.as_str().to_owned(),
        time_unix: unix,
        boot_id: boot_id.to_owned(),
        severity: "info".to_owned(),
        state: "event".to_owned(),
        source: SOURCE_OPERATOR.to_owned(),
        code: CODE_NOTE.to_owned(),
        message: text.to_owned(),
        by: by.to_owned(),
        ..Record::default()
    }
}

impl Coordinator {
    /// `Alerts.Acknowledge`: writes the note that flags each current alert of `host_id` whose
    /// finding is `finding` acknowledged, and audits it `alert_acknowledge`. The alert is still
    /// derived; it comes back unacknowledged on a new boot of the host or a worse severity. The
    /// answer is the audit entry.
    ///
    /// # Errors
    /// `unauthorized`, `forbidden`, `notes_required` (none, or only white space),
    /// `invalid_request` (notes over 120 bytes or with a control character, a host id that is no
    /// node id, a finding that is empty, over 96 bytes or has a control character),
    /// `unknown_alert` (the host has no current alert with that finding), `audit_unavailable`
    /// (nothing changed), `store_failed` (the alerts could not be read, the audit could not be
    /// written, or the log could not be written: the entry then stands).
    pub(crate) fn acknowledge_alert(
        &self,
        caller: &Caller,
        request: proto::AcknowledgeAlertRequest,
    ) -> Result<proto::AcknowledgeAlertResponse, proto::AlertsRefusal> {
        use proto::AlertsRefusal::{InvalidRequest, StoreFailed, UnknownAlert};
        let by = caller.operator()?;
        let notes = notes_of(&request.notes)?;
        let host = request
            .host_id
            .parse::<HostId>()
            .map_err(|_| InvalidRequest)?;
        let finding = finding_of(&request.finding)?;
        let (alerts, _) = self.find_alerts().map_err(|why| {
            tracing::error!(%why, "the alerts could not be read: nothing is acknowledged");
            StoreFailed
        })?;
        let named: Vec<&Alert> = alerts
            .iter()
            .filter(|alert| alert.subject.host == host.as_str() && alert.subject.finding == finding)
            .collect();
        if named.is_empty() {
            return Err(UnknownAlert);
        }
        let done = self.audited_note(by, ALERT_ACKNOWLEDGE, &host, &notes)?;
        let unix = self.ops.unix_now();
        let boot = self.last_boot(&host);
        let records: Vec<Record> = named
            .into_iter()
            .map(|alert| {
                let kind = alert.subject.kind.log_token();
                let said = &alert.said;
                let boot_word = if boot.is_empty() { "-" } else { boot.as_str() };
                Record {
                    event_id: digest_id(
                        "note",
                        &[
                            host.as_str(),
                            finding,
                            kind,
                            &unix.to_string(),
                            by.name(),
                            &notes,
                        ],
                    ),
                    component: if said.component.is_empty() {
                        HOST.to_owned()
                    } else {
                        said.component.clone()
                    },
                    about: said.events.first().cloned().unwrap_or_default(),
                    raw: format!(
                        "acknowledge {kind} {} {boot_word} {finding}",
                        alert_severity(alert)
                    ),
                    ..note_of(&host, by.name(), unix, &notes, &boot)
                }
            })
            .collect();
        self.write_note(&host, records)?;
        Ok(proto::AcknowledgeAlertResponse {
            entry: Some(entry_proto(&done)),
        })
    }

    /// `Alerts.Rebaseline`: replaces `host_id`'s capacity baseline by its last report, confirmed,
    /// ends each capacity assertion it held open ([`Self::rebaseline_capacity`]), audits it
    /// `alert_rebaseline`, and writes the note. The answer is the audit entry.
    ///
    /// # Errors
    /// `unauthorized`, `forbidden`, `notes_required`, `invalid_request` (notes over 120 bytes or
    /// with a control character, a host id that is no node id), `unknown_host` (the coordinator
    /// holds no baseline of the host, or no capacity report of it), `audit_unavailable` (nothing
    /// changed), `store_failed` (the baseline could not be read or written, or the log could not
    /// be written: the audit entry then stands, and so does a baseline already replaced).
    pub(crate) fn rebaseline_host(
        &self,
        caller: &Caller,
        request: proto::RebaselineHostRequest,
    ) -> Result<proto::RebaselineHostResponse, proto::AlertsRefusal> {
        use proto::AlertsRefusal::{InvalidRequest, StoreFailed, UnknownHost};
        let by = caller.operator()?;
        let notes = notes_of(&request.notes)?;
        let host = request
            .host_id
            .parse::<HostId>()
            .map_err(|_| InvalidRequest)?;
        let held = self.health.baselines.get(host.as_str()).map_err(|why| {
            tracing::error!(%why, "the baseline could not be read: nothing is rebaselined");
            StoreFailed
        })?;
        if held.is_none_or(|baseline| baseline.last == Capacity::default()) {
            return Err(UnknownHost);
        }
        let done = self.audited_note(by, ALERT_REBASELINE, &host, &notes)?;
        let ended = match self.rebaseline_capacity(&host) {
            Ok(ended) => ended,
            Err(RebaselineError::NoBaseline) => return Err(UnknownHost),
            Err(RebaselineError::Store(why)) => {
                tracing::error!(%why, "the baseline could not be replaced");
                return Err(StoreFailed);
            }
        };
        let unix = self.ops.unix_now();
        let boot = self.last_boot(&host);
        let note = Record {
            event_id: digest_id(
                "note",
                &[
                    host.as_str(),
                    "",
                    "rebaseline",
                    &unix.to_string(),
                    by.name(),
                    &notes,
                ],
            ),
            component: MEMORY.to_owned(),
            about: ended.first().cloned().unwrap_or_default(),
            raw: "rebaseline".to_owned(),
            ..note_of(&host, by.name(), unix, &notes, &boot)
        };
        self.write_note(&host, vec![note])?;
        Ok(proto::RebaselineHostResponse {
            entry: Some(entry_proto(&done)),
        })
    }

    /// The audit entry of `action` by `by` about `host`, with `notes` as its reason, written to
    /// the ops store: no state changes with it.
    fn audited_note(
        &self,
        by: &Operator,
        action: &str,
        host: &HostId,
        notes: &str,
    ) -> Result<AuditEntry, proto::AlertsRefusal> {
        let mut entry = AuditEntry::new(by, action);
        entry.node_id = Some(host.as_str().to_owned());
        entry.reason = Some(notes.to_owned());
        self.ops
            .change(Write::BeforeMemory, entry, |_| {})
            .map_err(proto::AlertsRefusal::from)
    }

    /// Writes `records`, notes, to the log of `host`.
    fn write_note(&self, host: &HostId, records: Vec<Record>) -> Result<(), proto::AlertsRefusal> {
        self.write_own_records(host, records).map_err(|why| {
            tracing::error!(%why, host = %host, "the note could not be written to the host's log");
            proto::AlertsRefusal::StoreFailed
        })
    }

    /// The boot the last health `host` sent names; empty when it sent none or names none.
    fn last_boot(&self, host: &HostId) -> String {
        self.health
            .reports
            .last(host)
            .map(|health| health.boot_id)
            .unwrap_or_default()
    }
}

#[cfg(test)]
#[path = "alerts_notes_tests.rs"]
pub(crate) mod tests;

#[cfg(test)]
#[path = "alerts_rebaseline_tests.rs"]
mod rebaseline_tests;
