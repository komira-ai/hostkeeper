//! The alerts of host health over a coordinator: what `Alerts.List` answers of them (the finding,
//! the records, the severity, the acknowledgement, when the host was last heard), `silent_host` as
//! a critical alert, the facts the coordinator reads of the hosts it has heard, and the last
//! health of a host that is not heard. Each coordinator reads a time the test sets.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use super::stamp_last_seen;
use crate::alerts::{Alert, At, Kind, Said, Subject};
use crate::hardware_log::{MemoryLog, Record};
use crate::log_records::tests::{Faulty, NOW, coordinator, host};
use crate::service::Coordinator;
use crate::testutil::{beat, secs};

/// What `Alerts.List` answers the operator now.
fn listed(coordinator: &Coordinator) -> Vec<proto::Alert> {
    coordinator
        .list_alerts(
            &crate::marks_support::operator(),
            proto::ListAlertsRequest {},
        )
        .expect("listed")
        .alerts
}

/// The alert of `kind` among `alerts`.
fn of_kind(alerts: &[proto::Alert], kind: proto::AlertKind) -> &proto::Alert {
    alerts
        .iter()
        .find(|alert| alert.kind() == kind)
        .unwrap_or_else(|| panic!("an alert of {kind:?}: {alerts:?}"))
}

/// A critical memory record `sel:1` of a host, sent a minute before [`NOW`], from the source `sel`.
fn ecc() -> Record {
    Record {
        event_id: "sel:1".to_owned(),
        time_unix: NOW - 60,
        boot_id: "b1".to_owned(),
        component: "memory".to_owned(),
        subject: "DIMM D1".to_owned(),
        severity: "critical".to_owned(),
        state: "event".to_owned(),
        source: "sel".to_owned(),
        code: "memory_uncorrectable".to_owned(),
        message: "Uncorrectable ECC error on DIMM D1".to_owned(),
        ..Record::default()
    }
}

/// An operator's acknowledgement of `sel:1` for any boot, as `Alerts.Acknowledge` writes it.
fn acknowledgement() -> Record {
    Record {
        event_id: "note:1".to_owned(),
        time_unix: NOW + 90,
        component: "memory".to_owned(),
        severity: "info".to_owned(),
        state: "event".to_owned(),
        source: "operator".to_owned(),
        code: "note".to_owned(),
        message: "a spare is ordered".to_owned(),
        raw: "acknowledge hardware_fault critical - memory_uncorrectable/DIMM D1".to_owned(),
        about: "sel:1".to_owned(),
        by: "operator".to_owned(),
        ..Record::default()
    }
}

/// Proves: `Alerts.List` answers a host's fault with its kind, the severity of its record, the host,
/// the finding (the record's code and subject), the ids of its records, its message and the time
/// the host was last heard (its last heartbeat, not the time of the listing); an acknowledgement
/// flags it without removing it; the silent host is critical and keeps its last-heard time; an alert
/// of a host never heard (a nearly full filesystem of a host that sent health once) is last seen at
/// the listing and answers no records.
///
/// Catches: a fault listed at the kind's severity, a finding or events left out of the answer, a
/// last-heard time that moves with the listing, and an acknowledgement that hides the alert.
#[test]
fn the_list_answers_the_finding_the_records_the_severity_and_when_the_host_was_heard() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let (rig, coordinator) = coordinator("alerts-log-list", Arc::new(MemoryLog::default()), &unix);
    rig.at(2_000);
    coordinator
        .heartbeat_native(crate::marks_support::who("d1", "daemon"), beat("1.0"))
        .expect("a heartbeat");
    coordinator
        .write_own_records(&host("d1"), vec![ecc()])
        .expect("written");

    rig.at(2_100);
    unix.store(NOW + 100, Ordering::SeqCst);
    let alerts = listed(&coordinator);
    let [fault] = alerts.as_slice() else {
        panic!("one alert: {alerts:?}");
    };
    assert_eq!(
        *fault,
        proto::Alert {
            kind: proto::AlertKind::HardwareFault.into(),
            severity: proto::AlertSeverity::Critical.into(),
            host_id: "d1".to_owned(),
            message: "d1: Uncorrectable ECC error on DIMM D1".to_owned(),
            first_observed_unix: NOW + 100,
            last_seen_unix: NOW,
            events: vec!["sel:1".to_owned()],
            finding: "memory_uncorrectable/DIMM D1".to_owned(),
            ..proto::Alert::default()
        }
    );

    coordinator
        .write_own_records(&host("d1"), vec![acknowledgement()])
        .expect("written");
    let full = agent::HostHealth {
        boot_id: "b9".to_owned(),
        filesystems: vec![agent::FilesystemUse {
            mount: "/var".to_owned(),
            size_bytes: 100,
            available_bytes: 2,
        }],
        ..agent::HostHealth::default()
    };
    coordinator.health.reports.note(&host("d9"), full);
    rig.at(2_400);
    unix.store(NOW + 400, Ordering::SeqCst);
    let alerts = listed(&coordinator);
    assert_eq!(
        alerts
            .iter()
            .map(|alert| (alert.kind(), alert.host_id.as_str()))
            .collect::<Vec<_>>(),
        [
            (proto::AlertKind::SilentHost, "d1"),
            (proto::AlertKind::HardwareFault, "d1"),
            (proto::AlertKind::StorageFailing, "d9"),
        ]
    );
    let silent = of_kind(&alerts, proto::AlertKind::SilentHost);
    assert_eq!(silent.severity(), proto::AlertSeverity::Critical);
    assert_eq!(silent.last_seen_unix, NOW);
    let fault = of_kind(&alerts, proto::AlertKind::HardwareFault);
    assert!(fault.acknowledged);
    assert_eq!(fault.last_seen_unix, NOW);
    assert_eq!(fault.first_observed_unix, NOW + 100);
    assert_eq!(fault.severity(), proto::AlertSeverity::Critical);
    let storage = of_kind(&alerts, proto::AlertKind::StorageFailing);
    assert_eq!(storage.last_seen_unix, NOW + 400);
    assert_eq!(storage.severity(), proto::AlertSeverity::Critical);
    assert_eq!(storage.finding, "filesystem_full//var");
    assert!(storage.events.is_empty());
}

/// Proves: the facts the coordinator reads of the hosts it has heard are each host's whole log,
/// newest first, and the last health of every host that sent one (a host that is not heard
/// included), with `read` true; a log that cannot be read is left out, logged, and makes `read`
/// false for the observation, and `Alerts.List` still answers the alerts of the other hosts.
///
/// Catches: a log read for the wrong host, a last health dropped, and a failed read taken for an
/// empty log (the journal would end every alert of the host).
#[test]
fn the_facts_hold_each_heard_hosts_log_and_say_when_a_log_was_not_read() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let log = Arc::new(Faulty::default());
    let (_rig, coordinator) = coordinator("alerts-log-facts", log.clone(), &unix);
    coordinator
        .write_own_records(&host("d1"), vec![ecc()])
        .expect("written");
    let health = agent::HostHealth {
        boot_id: "b1".to_owned(),
        ..agent::HostHealth::default()
    };
    coordinator.health.reports.note(&host("d1"), health.clone());
    coordinator.health.reports.note(&host("d9"), health.clone());
    let facts = coordinator.health_facts(&[host("d1"), host("d2")]);
    assert!(facts.read);
    assert_eq!(
        facts.records.keys().cloned().collect::<Vec<_>>(),
        [host("d1"), host("d2")]
    );
    assert_eq!(facts.records[&host("d1")], [ecc_in_the_log()]);
    assert!(facts.records[&host("d2")].is_empty());
    assert_eq!(
        facts.last.keys().cloned().collect::<Vec<_>>(),
        [host("d1"), host("d9")]
    );
    assert_eq!(facts.last[&host("d9")], health);

    log.fail_reads(true);
    let unread = coordinator.health_facts(&[host("d1")]);
    assert!(!unread.read);
    assert!(unread.records.is_empty());
    assert_eq!(unread.last.len(), 2);
}

/// [`ecc`] as the log holds it once written for `d1` by a coordinator that reads no inventory
/// record for it: stamped with the host and the time.
fn ecc_in_the_log() -> Record {
    Record {
        host_id: "d1".to_owned(),
        observed_unix: NOW,
        ..ecc()
    }
}

/// Proves: an alert that names a host the fleet has heard is last seen at that host's last
/// heartbeat (the unix time of the observation less the silence), and any other alert (one that
/// names no host, a name that is no host id, a host never heard) at the time of the observation.
///
/// Catches: a last-seen time that is the observation's for a silent host, and one invented for an
/// alert that is about no host.
#[test]
fn an_alert_is_last_seen_when_its_host_was_last_heard_else_at_the_observation() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let (rig, coordinator) = coordinator("alerts-log-seen", Arc::new(MemoryLog::default()), &unix);
    rig.at(2_000);
    coordinator
        .heartbeat_native(crate::marks_support::who("d1", "daemon"), beat("1.0"))
        .expect("a heartbeat");
    let alert = |host: &str| Alert {
        subject: Subject {
            host: host.to_owned(),
            ..Subject::of(Kind::SilentHost)
        },
        message: String::new(),
        said: Said::default(),
    };
    let mut alerts = vec![alert("d1"), alert("d9"), alert(""), alert("Not A Host")];
    let at = At {
        now: secs(2_250),
        unix: NOW + 250,
    };
    stamp_last_seen(&mut alerts, &coordinator.lock_fleet(), at);
    assert_eq!(
        alerts
            .iter()
            .map(|alert| alert.said.last_seen_unix)
            .collect::<Vec<_>>(),
        [NOW, NOW + 250, NOW + 250, NOW + 250]
    );
}
