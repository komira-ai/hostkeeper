//! The host alerts derived from each host's hardware event log and last health
//! (`docs/design/host-health-alerts.md`, section 5.1): `hardware_fault`, `capacity_regressed`,
//! `storage_failing`, `unexpected_reboot`, `host_not_monitored` and `bmc_missing`, one function per
//! kind and one alert per finding, the records' `code` and `subject` (`memory_uncorrectable/DIMM
//! D1`, `not_monitored/rasdaemon`), so that two DIMMs' faults are two alerts and one DIMM's
//! hundredth record is one.
//!
//! What each kind reads, of the host's records (every host the coordinator has heard,
//! [`HealthFacts`]):
//! - `hardware_fault`: a record of the component `memory`, `cpu`, `pcie`, `thermal`, `power` or
//!   `board`, at warning or above, from a source other than the coordinator's own (`coordinator`,
//!   `baseline`, `operator`, `shutdown`), that is an `event` of the last 7 days or an `asserted`
//!   one no `deasserted` record is about. The alert's severity is the worst of its records',
//!   a fan's record (the codes [`FAN_CODES`]) counting as a warning at most, whatever it was
//!   stored at: a `fan_failed` record a daemon of an earlier release sent at critical is judged
//!   as a fan record is now, so it neither cordons its host nor stands as a likely cause;
//! - `capacity_regressed`: a `capacity_short` record of the source `baseline`, asserted and not
//!   deasserted;
//! - `storage_failing`: a record of the component `disk`, whatever the code, read as for
//!   `hardware_fault` (at warning or above, from a source other than the coordinator's own, an
//!   `event` of the last 7 days or an `asserted` one not deasserted), and each filesystem
//!   the host's last health reports nearly full ([`super::health::storage_failing`]; no record
//!   holds it, so it names no event);
//! - `unexpected_reboot`: an `unexpected_reboot` record of the last 24 hours, one alert for each
//!   boot, unless the host is in its turn of a maintenance run;
//! - `host_not_monitored`: each source the host is expected to have that its last health reports
//!   unsupported or unreadable ([`super::health::host_not_monitored`]; no record holds it, so it
//!   names no event), but the BMC's event log (`sel`) while a `bmc_missing` record is asserted and
//!   not deasserted: that alert already says the BMC cannot be read;
//! - `bmc_missing`: a `bmc_missing` record asserted and not deasserted.
//!
//! An alert names its records in [`Said::events`], oldest first; the first is the alert's anchor,
//! the record an operator's acknowledgement is about. It is acknowledged ([`Said::acknowledged`])
//! when a note of an operator is about that record and says the alert's kind and finding, a
//! severity at least as bad as the alert's now, and the boot the host is in. A new boot or a worse
//! severity brings it back as new, with no record to change: the note is still in the log.
//!
//! The alerts' raising and clearing are written to the log by [`crate::alerts`]'s journal.

use std::collections::{BTreeMap, BTreeSet};

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_wire::HostId;

use super::health::{HealthAlert, host_not_monitored, storage_failing};
use super::maintenance_alerts::in_turn;
use super::{Alert, At, Kind, Said, Subject};
use crate::fleet::Fleet;
use crate::hardware_log::Record;
use crate::log_records::{
    CODE_BMC_MISSING, CODE_CAPACITY_SHORT, CODE_NOTE, CODE_UNEXPECTED_REBOOT, SOURCE_BASELINE,
    SOURCE_COORDINATOR, SOURCE_OPERATOR, SOURCE_SHUTDOWN,
};
use crate::ops::OpsState;
use crate::service::Coordinator;

/// How long an event record of a hardware fault stands: 7 days.
pub(crate) const FAULT_WINDOW_SECS: u64 = 7 * 24 * 3600;

/// How long an `unexpected_reboot` record stands: 24 hours.
pub(crate) const REBOOT_WINDOW_SECS: u64 = 24 * 3600;

/// The components `hardware_fault` reads.
const HARDWARE: [&str; 6] = ["memory", "cpu", "pcie", "thermal", "power", "board"];

/// The components `storage_failing` reads of the log.
const DISK: [&str; 1] = ["disk"];

/// The sources of the coordinator's own records: they raise no hardware alert.
const OWN_SOURCES: [&str; 4] = [
    SOURCE_COORDINATOR,
    SOURCE_BASELINE,
    SOURCE_OPERATOR,
    SOURCE_SHUTDOWN,
];

/// The state of a record of something that happened.
const EVENT: &str = "event";
/// The state of a record that begins a condition.
const ASSERTED: &str = "asserted";
/// The state of a record that ends a condition.
const DEASSERTED: &str = "deasserted";

/// The severity token of a record at warning.
const WARNING: &str = "warning";
/// The severity token of a record at critical.
const CRITICAL: &str = "critical";

/// The component of the alerts about the host as a whole.
const HOST: &str = "host";

/// The finding of `host_not_monitored` of the BMC's event log.
const SEL_NOT_MONITORED: &str = "not_monitored/sel";

/// The codes of a fan's records, which count as a warning at most: `fan_threshold`, a fan past
/// one of its BMC's thresholds, and `fan_failed`, the code a daemon of an earlier release gave a
/// fan below its lower critical or non-recoverable threshold, at critical. A board's factory fan
/// limits do not fit a slow fan that spins down at idle; a cooling failure that matters is told by
/// temperature (a processor's thermal trip, critical, and the unexpected reboot it causes).
const FAN_CODES: [&str; 2] = ["fan_failed", "fan_threshold"];

/// What the alerts of host health read beyond the fleet and the ops state, read once per
/// observation.
#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct HealthFacts {
    /// Every heard host's hardware event log, newest first.
    pub(crate) records: BTreeMap<HostId, Vec<Record>>,
    /// The last health each host sent ([`crate::host_health`]).
    pub(crate) last: BTreeMap<HostId, agent::HostHealth>,
    /// Whether every log was read: when a read failed the alerts of the logs are derived from
    /// less than the logs hold, and the journal writes nothing.
    pub(crate) read: bool,
    /// What each heard host's last gRPC heartbeat said of its services
    /// ([`crate::service_health`]).
    pub(crate) services: BTreeMap<HostId, crate::service_health::Services>,
    /// When each service of those hosts became unhealthy, unix seconds, by host and service.
    pub(crate) unhealthy_since: BTreeMap<HostId, BTreeMap<String, u64>>,
    /// The host group of each of those hosts, while the coordinator holds host groups; a host in
    /// none, or of a coordinator that holds none, is not named.
    pub(crate) groups: BTreeMap<HostId, String>,
}

/// How bad a severity token is: 0 for a token that is no warning, 1 a warning, 2 a critical.
fn rank(token: &str) -> u8 {
    match token {
        CRITICAL => 2,
        WARNING => 1,
        _ => 0,
    }
}

/// Whether `record` counts as critical for an alert: it is at critical and is not a fan's.
fn is_critical(record: &Record) -> bool {
    record.severity == CRITICAL && !FAN_CODES.contains(&record.code.as_str())
}

/// The token of `severity`, as a record and an acknowledgement say it.
pub(crate) fn severity_token(severity: proto::AlertSeverity) -> &'static str {
    if severity == proto::AlertSeverity::Critical {
        CRITICAL
    } else {
        WARNING
    }
}

/// The finding of a record: its code and subject.
fn code_subject(record: &Record) -> String {
    format!("{}/{}", record.code, record.subject)
}

/// The records of one finding.
struct Finding<'a> {
    /// The newest record: its message and component are the alert's.
    newest: &'a Record,
    /// The ids of the records, newest first.
    events: Vec<String>,
    /// Whether any record counts as critical ([`is_critical`]).
    critical: bool,
}

impl<'a> Finding<'a> {
    fn new(record: &'a Record) -> Self {
        Self {
            newest: record,
            events: vec![record.event_id.clone()],
            critical: is_critical(record),
        }
    }

    /// Adds `record`, older than those held.
    fn add(&mut self, record: &Record) {
        self.events.push(record.event_id.clone());
        self.critical |= is_critical(record);
    }
}

/// One host's log and last health, as the derivations read them.
struct Host<'a> {
    id: &'a HostId,
    /// Its records, newest first.
    records: &'a [Record],
    /// The ids of the records a `deasserted` record is about: the assertions that ended.
    ended: BTreeSet<&'a str>,
    /// The boot of its last health; empty when it sent none.
    boot: &'a str,
    health: Option<&'a agent::HostHealth>,
    at: At,
}

impl<'a> Host<'a> {
    fn new(id: &'a HostId, facts: &'a HealthFacts, at: At) -> Self {
        let records = facts.records.get(id).map(Vec::as_slice).unwrap_or_default();
        let health = facts.last.get(id);
        Self {
            id,
            records,
            ended: records
                .iter()
                .filter(|record| record.state == DEASSERTED)
                .map(|record| record.about.as_str())
                .collect(),
            boot: health.map_or("", |health| health.boot_id.as_str()),
            health,
            at,
        }
    }

    /// The records `keep` selects, by their finding, each finding's records newest first.
    fn findings(
        &self,
        keep: impl Fn(&Record) -> bool,
        finding: impl Fn(&Record) -> String,
    ) -> BTreeMap<String, Finding<'a>> {
        let mut found: BTreeMap<String, Finding<'a>> = BTreeMap::new();
        for record in self.records.iter().filter(|record| keep(record)) {
            found
                .entry(finding(record))
                .and_modify(|one| one.add(record))
                .or_insert_with(|| Finding::new(record));
        }
        found
    }

    /// Whether `record` begins a condition no record ended.
    fn is_open(&self, record: &Record) -> bool {
        record.state == ASSERTED && !self.ended.contains(record.event_id.as_str())
    }

    /// Whether `record` is a fault of one of `components` that stands: at warning or above, from a
    /// source that is not the coordinator's own, and an event since `since` or an open assertion.
    fn is_fault(&self, record: &Record, components: &[&str], since: u64) -> bool {
        let stands = match record.state.as_str() {
            EVENT => record.time_unix >= since,
            ASSERTED => self.is_open(record),
            _ => false,
        };
        stands
            && components.contains(&record.component.as_str())
            && rank(&record.severity) >= 1
            && !OWN_SOURCES.contains(&record.source.as_str())
    }

    /// The alert of `kind` for the finding `finding` of `found`; `own_severity` makes its severity
    /// the worst of its records', else it is the kind's.
    fn alert(&self, kind: Kind, finding: &str, found: Finding<'_>, own_severity: bool) -> Alert {
        let mut events = found.events;
        events.reverse();
        let severity = own_severity.then_some(if found.critical {
            proto::AlertSeverity::Critical
        } else {
            proto::AlertSeverity::Warning
        });
        let shown = severity.unwrap_or(kind.severity());
        let anchor = events.first().map_or("", String::as_str);
        let acknowledged = self.acknowledged(kind, finding, shown, anchor);
        Alert {
            subject: Subject {
                host: self.id.to_string(),
                finding: finding.to_owned(),
                ..Subject::of(kind)
            },
            message: format!("{}: {}", self.id, found.newest.message),
            said: Said {
                severity,
                component: found.newest.component.clone(),
                acknowledged,
                events,
                ..Said::default()
            },
        }
    }

    /// The alerts of `kind` of the records `keep` selects, one for each finding `finding` names.
    fn alerts_of(
        &self,
        kind: Kind,
        own_severity: bool,
        keep: impl Fn(&Record) -> bool,
        finding: impl Fn(&Record) -> String,
    ) -> Vec<Alert> {
        self.findings(keep, finding)
            .into_iter()
            .map(|(finding, found)| self.alert(kind, &finding, found, own_severity))
            .collect()
    }

    /// Whether an operator's note acknowledges the alert of `kind` and `finding` that is
    /// `severity` now and is anchored at the record `anchor` (empty for an alert with no
    /// record): a note about the anchor whose raw line is `acknowledge <kind> <severity> <boot or
    /// -> <finding>` with that kind and finding, a severity at least as bad, and the boot the
    /// host is in (any when it or the note names none).
    fn acknowledged(
        &self,
        kind: Kind,
        finding: &str,
        severity: proto::AlertSeverity,
        anchor: &str,
    ) -> bool {
        let wanted = rank(severity_token(severity));
        self.records
            .iter()
            .filter(|note| {
                note.source == SOURCE_OPERATOR && note.code == CODE_NOTE && note.about == anchor
            })
            .any(|note| {
                let mut words = note.raw.splitn(5, ' ');
                let (
                    Some("acknowledge"),
                    Some(said_kind),
                    Some(said_severity),
                    Some(boot),
                    Some(said),
                ) = (
                    words.next(),
                    words.next(),
                    words.next(),
                    words.next(),
                    words.next(),
                )
                else {
                    return false;
                };
                let same_boot = boot == "-" || self.boot.is_empty() || boot == self.boot;
                said_kind == kind.log_token()
                    && said == finding
                    && rank(said_severity) >= wanted
                    && same_boot
            })
    }

    /// `hardware_fault` of the hardware components, or `storage_failing` of the disks, of the log.
    fn faults(&self, kind: Kind, components: &[&str]) -> Vec<Alert> {
        let since = self.at.unix.saturating_sub(FAULT_WINDOW_SECS);
        self.alerts_of(
            kind,
            true,
            |record| self.is_fault(record, components, since),
            code_subject,
        )
    }

    /// `capacity_regressed`: each capacity the baseline found short and no record ended.
    fn capacity(&self) -> Vec<Alert> {
        self.alerts_of(
            Kind::CapacityRegressed,
            false,
            |record| {
                record.code == CODE_CAPACITY_SHORT
                    && record.source == SOURCE_BASELINE
                    && self.is_open(record)
            },
            code_subject,
        )
    }

    /// `bmc_missing`: each BMC record asserted and not deasserted.
    fn bmc(&self) -> Vec<Alert> {
        self.alerts_of(
            Kind::BmcMissing,
            false,
            |record| record.code == CODE_BMC_MISSING && self.is_open(record),
            code_subject,
        )
    }

    /// `unexpected_reboot`: one alert for each boot with such a record of the last 24 hours.
    fn reboots(&self) -> Vec<Alert> {
        let since = self.at.unix.saturating_sub(REBOOT_WINDOW_SECS);
        self.alerts_of(
            Kind::UnexpectedReboot,
            false,
            |record| record.code == CODE_UNEXPECTED_REBOOT && record.time_unix >= since,
            |record| {
                let boot = if record.boot_id.is_empty() {
                    &record.event_id
                } else {
                    &record.boot_id
                };
                format!("{CODE_UNEXPECTED_REBOOT}/{boot}")
            },
        )
    }

    /// `storage_failing` of each filesystem the host's last health reports nearly full.
    fn filesystems(&self) -> Vec<Alert> {
        self.of_health(
            self.health.and_then(storage_failing),
            Kind::StorageFailing,
            "disk",
        )
    }

    /// `host_not_monitored` of each expected source the host's last health reports unsupported or
    /// unreadable, but the BMC's event log while a `bmc_missing` alert stands for it.
    fn unmonitored(&self) -> Vec<Alert> {
        let bmc_missing = self
            .records
            .iter()
            .any(|record| record.code == CODE_BMC_MISSING && self.is_open(record));
        let said = self.health.and_then(host_not_monitored).map(|alerts| {
            alerts
                .into_iter()
                .filter(|alert| !(bmc_missing && alert.finding == SEL_NOT_MONITORED))
                .collect()
        });
        self.of_health(said, Kind::HostNotMonitored, HOST)
    }

    /// The alerts of `kind` of `said`, what the host's last health derives (none when it said
    /// nothing of it), each of `component` and of no record.
    fn of_health(&self, said: Option<Vec<HealthAlert>>, kind: Kind, component: &str) -> Vec<Alert> {
        said.unwrap_or_default()
            .into_iter()
            .map(|alert| Alert {
                subject: Subject {
                    host: self.id.to_string(),
                    finding: alert.finding.clone(),
                    ..Subject::of(kind)
                },
                message: format!("{}: {}", self.id, alert.message),
                said: Said {
                    severity: Some(alert.severity),
                    component: component.to_owned(),
                    acknowledged: self.acknowledged(kind, &alert.finding, alert.severity, ""),
                    ..Said::default()
                },
            })
            .collect()
    }
}

/// The alerts of host health: each heard host's, from its records and its last health, at `at`.
pub(super) fn derive(ops: &OpsState, facts: &HealthFacts, at: At) -> Vec<Alert> {
    let hosts: BTreeSet<&HostId> = facts.records.keys().chain(facts.last.keys()).collect();
    let mut alerts = Vec::new();
    for id in hosts {
        let host = Host::new(id, facts, at);
        alerts.extend(host.faults(Kind::HardwareFault, &HARDWARE));
        alerts.extend(host.capacity());
        alerts.extend(host.faults(Kind::StorageFailing, &DISK));
        alerts.extend(host.filesystems());
        if !in_turn(ops, id.as_str()) {
            alerts.extend(host.reboots());
        }
        alerts.extend(host.unmonitored());
        alerts.extend(host.bmc());
    }
    alerts
}

/// Sets what each alert says of when its host was last heard: for an alert of a host the fleet
/// has heard, the unix second of its last heartbeat; for any other, `at`.
pub(super) fn stamp_last_seen(alerts: &mut [Alert], fleet: &Fleet, at: At) {
    for alert in alerts {
        let heard = alert
            .subject
            .host
            .parse::<HostId>()
            .ok()
            .and_then(|id| fleet.node(&id).map(|node| node.seen));
        alert.said.last_seen_unix = heard.map_or(at.unix, |seen| {
            at.unix
                .saturating_sub(at.now.saturating_sub(seen).as_secs())
        });
    }
}

impl Coordinator {
    /// The facts of host health for `heard`: each host's whole log, the last health of each
    /// host that sent one, and the services of each host of `heard` that said anything of them,
    /// with when each became unhealthy and the host's group. A log that cannot be read is logged,
    /// left out and makes `read` false; when the seconds of the services cannot be read, they are
    /// logged and none is unhealthy for this observation.
    pub(crate) fn health_facts(&self, heard: &[HostId]) -> HealthFacts {
        let mut services = self.service_health.reports.all();
        services.retain(|host, _| heard.contains(host));
        let held = self.service_health.unhealthy.all().unwrap_or_else(|why| {
            tracing::warn!(%why, "when the hosts' services became unhealthy could not be read: no service is unhealthy for this observation");
            crate::service_health::Since::new()
        });
        let unhealthy_since = services
            .keys()
            .filter_map(|host| Some((host.clone(), held.get(host.as_str())?.clone())))
            .collect();
        let groups = if self.desired.host_groups().is_empty() {
            BTreeMap::new()
        } else {
            services
                .keys()
                .filter_map(|host| Some((host.clone(), self.membership_of(host)?.0.to_string())))
                .collect()
        };
        let mut facts = HealthFacts {
            last: self.health.reports.all(),
            read: true,
            services,
            unhealthy_since,
            groups,
            ..HealthFacts::default()
        };
        for host in heard {
            match self.host_records(host) {
                Ok(records) => {
                    facts.records.insert(host.clone(), records);
                }
                Err(why) => {
                    tracing::warn!(%why, host_id = %host, "the host's hardware event log could not be read: its alerts are derived without it");
                    facts.read = false;
                }
            }
        }
        facts
    }
}

#[cfg(test)]
#[path = "alerts_log_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "alerts_log_list_tests.rs"]
mod list_tests;

#[cfg(test)]
#[path = "alerts_log_not_monitored_tests.rs"]
mod not_monitored_tests;
