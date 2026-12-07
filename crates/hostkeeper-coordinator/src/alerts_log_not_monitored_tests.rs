//! `host_not_monitored` over a coordinator: what `Alerts.List` answers of a source the host is
//! expected to have and cannot read, its acknowledgement by finding and its return on a new boot,
//! its end at the first health that reports the source read, a heartbeat with no sources that
//! changes nothing, and the BMC's event log, which is not raised while `bmc_missing` stands.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use crate::alerts_notes::tests::ack;
use crate::hardware_log::{MemoryLog, Record};
use crate::log_records::tests::{NOW, coordinator, host};
use crate::marks_support::{operator, who};
use crate::service::Coordinator;
use crate::testutil::beat;

/// What `Alerts.List` answers the operator now.
fn listed(coordinator: &Coordinator) -> Vec<proto::Alert> {
    coordinator
        .list_alerts(&operator(), proto::ListAlertsRequest {})
        .expect("listed")
        .alerts
}

/// The kind, finding and acknowledgement of each alert `Alerts.List` answers now.
fn kinds(coordinator: &Coordinator) -> Vec<(proto::AlertKind, String, bool)> {
    listed(coordinator)
        .iter()
        .map(|alert| (alert.kind(), alert.finding.clone(), alert.acknowledged))
        .collect()
}

/// A health of the boot `boot` whose sources are `sources`, each a name and a status, the reason
/// `why` for each that is not read.
fn health(boot: &str, sources: &[(&str, agent::SourceStatus)], why: &str) -> agent::HostHealth {
    agent::HostHealth {
        boot_id: boot.to_owned(),
        sources: sources
            .iter()
            .map(|(source, status)| agent::SourceState {
                source: (*source).to_owned(),
                status: (*status).into(),
                reason: if *status == agent::SourceStatus::Ok {
                    String::new()
                } else {
                    why.to_owned()
                },
            })
            .collect(),
        ..agent::HostHealth::default()
    }
}

/// A coordinator that heard `d1`'s heartbeat, at [`NOW`].
fn heard(name: &str) -> (crate::testutil::Rig, Coordinator) {
    let unix = Arc::new(AtomicU64::new(NOW));
    let (rig, coordinator) = coordinator(name, Arc::new(MemoryLog::default()), &unix);
    rig.at(2_000);
    coordinator
        .heartbeat_native(who("d1", "daemon"), beat("1.0"))
        .expect("a heartbeat");
    rig.at(2_010);
    unix.store(NOW + 10, Ordering::SeqCst);
    (rig, coordinator)
}

/// Proves: a host whose rasdaemon is not installed is listed with one `host_not_monitored`
/// warning, finding `not_monitored/rasdaemon`, the daemon's reason in its message and no record;
/// an operator acknowledges it by that finding; a heartbeat that leaves its sources out keeps it,
/// acknowledged; a new boot that still lacks rasdaemon brings it back unacknowledged; and the
/// first health that reports rasdaemon read ends it.
///
/// Catches: the kind not derived (the fleet never told which hosts lack the tools), an alert that
/// cannot be acknowledged, one ended by a heartbeat over its bound (raised again at the next), an
/// acknowledgement that outlives a reboot, and one that stays once the tools are installed.
#[test]
fn a_source_not_monitored_is_listed_acknowledged_and_ended_once_read() {
    use agent::SourceStatus::{Ok, Unsupported};
    let (_rig, coordinator) = heard("not-monitored-list");
    let lacking = [("smart", Ok), ("rasdaemon", Unsupported), ("hwmon", Ok)];
    coordinator
        .health
        .reports
        .note(&host("d1"), health("b1", &lacking, "no rasdaemon database"));
    let alerts = listed(&coordinator);
    let [alert] = alerts.as_slice() else {
        panic!("one alert: {alerts:?}");
    };
    assert_eq!(
        *alert,
        proto::Alert {
            kind: proto::AlertKind::HostNotMonitored.into(),
            severity: proto::AlertSeverity::Warning.into(),
            host_id: "d1".to_owned(),
            message: "d1: rasdaemon is not monitored, unsupported: no rasdaemon database"
                .to_owned(),
            first_observed_unix: alert.first_observed_unix,
            last_seen_unix: NOW,
            finding: "not_monitored/rasdaemon".to_owned(),
            ..proto::Alert::default()
        }
    );

    coordinator
        .acknowledge_alert(
            &operator(),
            ack("d1", "not_monitored/rasdaemon", "config package on its way"),
        )
        .expect("acknowledged");
    let open = (
        proto::AlertKind::HostNotMonitored,
        "not_monitored/rasdaemon".to_owned(),
        true,
    );
    assert_eq!(kinds(&coordinator), std::slice::from_ref(&open));

    coordinator
        .health
        .reports
        .note(&host("d1"), health("b1", &[], ""));
    assert_eq!(kinds(&coordinator), std::slice::from_ref(&open));

    coordinator
        .health
        .reports
        .note(&host("d1"), health("b2", &lacking, "no rasdaemon database"));
    assert_eq!(kinds(&coordinator), [(open.0, open.1, false)]);

    coordinator.health.reports.note(
        &host("d1"),
        health("b2", &[("rasdaemon", Ok), ("smart", Ok)], ""),
    );
    assert_eq!(kinds(&coordinator), []);
}

/// A `bmc_missing` record of `d1`, `state` (`asserted`, or `deasserted` about the assertion).
fn bmc(id: &str, state: &str, about: &str) -> Record {
    Record {
        event_id: id.to_owned(),
        time_unix: NOW - 60,
        boot_id: "b1".to_owned(),
        component: "host".to_owned(),
        subject: "BMC".to_owned(),
        severity: if state == "asserted" {
            "warning"
        } else {
            "info"
        }
        .to_owned(),
        state: state.to_owned(),
        source: "sel".to_owned(),
        code: "bmc_missing".to_owned(),
        message: "no BMC answers".to_owned(),
        about: about.to_owned(),
        ..Record::default()
    }
}

/// Proves: while a `bmc_missing` record of the host stands, its BMC's event log not read is that
/// alert alone, and its other sources not read are still raised; once the record is deasserted,
/// the event log not read is `host_not_monitored` of `sel`.
///
/// Catches: one missing BMC told twice, and the BMC's event log never raised once `bmc_missing`
/// has ended (a daemon that may not open the device).
#[test]
fn the_bmcs_event_log_is_not_raised_while_bmc_missing_stands() {
    use agent::SourceStatus::{Unreadable, Unsupported};
    let (_rig, coordinator) = heard("not-monitored-bmc");
    coordinator
        .write_own_records(&host("d1"), vec![bmc("sel:bmc", "asserted", "")])
        .expect("written");
    coordinator.health.reports.note(
        &host("d1"),
        health(
            "b1",
            &[("sel", Unsupported), ("journal", Unreadable)],
            "gone",
        ),
    );
    assert_eq!(
        kinds(&coordinator),
        [
            (
                proto::AlertKind::HostNotMonitored,
                "not_monitored/journal".to_owned(),
                false
            ),
            (
                proto::AlertKind::BmcMissing,
                "bmc_missing/BMC".to_owned(),
                false
            ),
        ]
    );

    coordinator
        .write_own_records(
            &host("d1"),
            vec![bmc("sel:bmc:end", "deasserted", "sel:bmc")],
        )
        .expect("written");
    assert_eq!(
        kinds(&coordinator),
        [
            (
                proto::AlertKind::HostNotMonitored,
                "not_monitored/journal".to_owned(),
                false
            ),
            (
                proto::AlertKind::HostNotMonitored,
                "not_monitored/sel".to_owned(),
                false
            ),
        ]
    );
}
