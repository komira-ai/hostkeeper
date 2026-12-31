//! The operator's side of the incident replays (docs/design/host-health-alerts.md, section 8, "The
//! incident, end to end"): what an operator reads and does on the real coordinator of
//! `support_e2e`'s [`World`], through its router as the console and `hk` reach it: the alerts of a
//! host (`Alerts.List`, by gRPC and as the console's gateway answers it in JSON), its hardware
//! event log (`Hardware.Log`), the repair run that cordons it (`Maintenance.List` and `Get`), the
//! inventory's installed memory (`Enrollment.AddRecord` and `UpdateRecord`), an acknowledgement
//! (`Alerts.Acknowledge`) and a put back (`Maintenance.PutBack`), each with its notes.
#![allow(dead_code, reason = "each test binary uses part of the shared support")]

use std::time::Duration;

use bytes::Bytes;
use hostkeeper_coordinator::grpc::route;
use hostkeeper_coordinator::http::Surface;
use hostkeeper_proto::hostkeeper::agent::v1 as pb;
use hostkeeper_proto::hostkeeper::operator::v1 as op;
use http_body_util::{BodyExt, Full};
use hyper::Request;
use serde_json::Value;

use crate::support::coordinated::OPERATOR;
use crate::support_e2e::World;

const LIST_ALERTS: &str = "/hostkeeper.operator.v1.Alerts/List";
const ACKNOWLEDGE: &str = "/hostkeeper.operator.v1.Alerts/Acknowledge";
const LOG: &str = "/hostkeeper.operator.v1.Hardware/Log";
const LIST_RUNS: &str = "/hostkeeper.operator.v1.Maintenance/List";
const PUT_BACK: &str = "/hostkeeper.operator.v1.Maintenance/PutBack";
const ADD_RECORD: &str = "/hostkeeper.operator.v1.Enrollment/AddRecord";
const UPDATE_RECORD: &str = "/hostkeeper.operator.v1.Enrollment/UpdateRecord";

/// How long the router waits for a body: the whole body is there.
const PATIENCE: Duration = Duration::from_secs(30);

/// The kinds of alert a host's health raises, and the one that says it is held for repair: what
/// the replays look at. The alerts of the rest of the fleet (`updates_due` and the like) are not
/// the incident's.
pub const INCIDENT_KINDS: [op::AlertKind; 10] = [
    op::AlertKind::HardwareFault,
    op::AlertKind::CapacityRegressed,
    op::AlertKind::StorageFailing,
    op::AlertKind::UnexpectedReboot,
    op::AlertKind::ServiceUnhealthy,
    op::AlertKind::ServiceCrashLoop,
    op::AlertKind::HostNotMonitored,
    op::AlertKind::BmcMissing,
    op::AlertKind::HostRefusesJobs,
    op::AlertKind::MaintenanceHalted,
];

/// An alert of [`INCIDENT_KINDS`] as the replays compare it: its kind, severity, service, finding
/// and whether it is acknowledged.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Seen {
    pub kind: op::AlertKind,
    pub severity: op::AlertSeverity,
    pub service: String,
    pub finding: String,
    pub acknowledged: bool,
}

/// [`Seen`] of an alert of `kind`, `severity`, `service` and `finding`, not acknowledged.
pub fn seen(
    kind: op::AlertKind,
    severity: op::AlertSeverity,
    service: &str,
    finding: &str,
) -> Seen {
    Seen {
        kind,
        severity,
        service: service.to_owned(),
        finding: finding.to_owned(),
        acknowledged: false,
    }
}

/// Every alert `Alerts.List` answers now, in its order.
pub fn alerts(world: &World) -> Vec<op::Alert> {
    let listed: op::ListAlertsResponse = world
        .rpc(LIST_ALERTS, &op::ListAlertsRequest {})
        .expect("the alerts");
    listed.alerts
}

/// The alerts of [`INCIDENT_KINDS`] that name `host`, in `Alerts.List`'s order.
pub fn host_alerts(world: &World, host: &str) -> Vec<op::Alert> {
    alerts(world)
        .into_iter()
        .filter(|alert| alert.host_id == host && INCIDENT_KINDS.contains(&alert.kind()))
        .collect()
}

/// [`host_alerts`] as [`Seen`], sorted.
pub fn seen_of(world: &World, host: &str) -> Vec<Seen> {
    let mut all: Vec<Seen> = host_alerts(world, host)
        .iter()
        .map(|alert| Seen {
            kind: alert.kind(),
            severity: alert.severity(),
            service: alert.service.clone(),
            finding: alert.finding.clone(),
            acknowledged: alert.acknowledged,
        })
        .collect();
    all.sort();
    all
}

/// The one alert of `kind` of `host` (of the service `service`, empty for none).
pub fn the_alert(world: &World, host: &str, kind: op::AlertKind, service: &str) -> op::Alert {
    let mut found: Vec<op::Alert> = host_alerts(world, host)
        .into_iter()
        .filter(|alert| alert.kind() == kind && alert.service == service)
        .collect();
    assert_eq!(found.len(), 1, "one {kind:?} of {host}: {found:?}");
    found.remove(0)
}

/// `Alerts.List` as the console's gateway answers it to the operator: the JSON the web app reads.
pub fn alerts_json(world: &World) -> Value {
    let request = Request::builder()
        .method("POST")
        .uri(LIST_ALERTS)
        .header("content-type", "application/json")
        .header("authorization", format!("Bearer {OPERATOR}"))
        .body(Full::new(Bytes::from_static(b"{}")))
        .expect("a request");
    let coordinator = world.coordinator();
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("a runtime");
    let (status, bytes) = runtime.block_on(async {
        let response = route(&coordinator, Surface::Control, &None, request, PATIENCE).await;
        let status = response.status().as_u16();
        let body = response.into_body().collect().await.expect("a body");
        (status, body.to_bytes())
    });
    assert_eq!(status, 200, "{}", String::from_utf8_lossy(&bytes));
    serde_json::from_slice(&bytes).expect("the gateway answers JSON")
}

/// Every record of `host`'s hardware event log, newest first, as `Hardware.Log` answers it.
pub fn log(world: &World, host: &str) -> Vec<op::HardwareRecord> {
    let answer: op::HardwareLogResponse = world
        .rpc(
            LOG,
            &op::HardwareLogRequest {
                host_id: Some(host.to_owned()),
                ..op::HardwareLogRequest::default()
            },
        )
        .expect("the log");
    answer.records
}

/// A record of the log as the replays compare it: its source, code, state and subject.
pub fn line(record: &op::HardwareRecord) -> String {
    let event = record.event.as_ref().expect("a record holds its event");
    let state = match event.state() {
        pb::HardwareEventState::Event => "event",
        pb::HardwareEventState::Asserted => "asserted",
        pb::HardwareEventState::Deasserted => "deasserted",
        pb::HardwareEventState::Unspecified => "unspecified",
    };
    format!("{} {} {state} {}", event.source, event.code, event.subject)
}

/// [`line`] of every record of `host`'s log, sorted.
pub fn lines(world: &World, host: &str) -> Vec<String> {
    let mut all: Vec<String> = log(world, host).iter().map(line).collect();
    all.sort();
    all
}

/// [`line`] of every record of `host`'s log of the hardware (the daemon's records, and the
/// coordinator's of the baseline and of a shutdown), sorted: not the coordinator's journal of the
/// alerts, nor a note.
pub fn hardware_lines(world: &World, host: &str) -> Vec<String> {
    let mut all: Vec<String> = log(world, host)
        .iter()
        .filter(|record| {
            record
                .event
                .as_ref()
                .is_some_and(|event| event.source != "coordinator" && event.source != "operator")
        })
        .map(line)
        .collect();
    all.sort();
    all
}

/// The records of `host`'s log whose code is `code`.
pub fn records_of(world: &World, host: &str, code: &str) -> Vec<pb::HardwareEvent> {
    log(world, host)
        .into_iter()
        .filter_map(|record| record.event)
        .filter(|event| event.code == code)
        .collect()
}

/// The `alert_raised` records of `host`'s log, each as the kind's token its message begins with.
pub fn raised(world: &World, host: &str) -> Vec<String> {
    let mut all: Vec<String> = records_of(world, host, "alert_raised")
        .iter()
        .map(|event| {
            event
                .message
                .split(':')
                .next()
                .unwrap_or_default()
                .to_owned()
        })
        .collect();
    all.sort();
    all
}

/// The `alert_raised` records of `host`'s log that no `alert_cleared` record is `about`, each as
/// the kind's token its message begins with: the alerts the log holds as standing.
pub fn standing(world: &World, host: &str) -> Vec<String> {
    let cleared: Vec<String> = records_of(world, host, "alert_cleared")
        .into_iter()
        .map(|event| event.about)
        .collect();
    let mut all: Vec<String> = records_of(world, host, "alert_raised")
        .iter()
        .filter(|event| !cleared.contains(&event.event_id))
        .map(|event| {
            event
                .message
                .split(':')
                .next()
                .unwrap_or_default()
                .to_owned()
        })
        .collect();
    all.sort();
    all
}

/// The notes of `host`'s log (`note` records), each as its source, its `by` and the first word of
/// its `raw` (`repair`, `acknowledge`, `put_back`), oldest first.
pub fn notes(world: &World, host: &str) -> Vec<String> {
    let mut all: Vec<(u64, String)> = log(world, host)
        .into_iter()
        .filter_map(|record| {
            let event = record.event?;
            (event.code == "note").then(|| {
                let word = event.raw.split(' ').next().unwrap_or_default().to_owned();
                (
                    event.time_unix,
                    format!("{} {} {word}", event.source, record.by),
                )
            })
        })
        .collect();
    all.sort();
    all.into_iter().map(|(_, note)| note).collect()
}

/// The inventory holds `host` with `bytes` of memory installed in `modules` modules (a Mac's
/// memory is one package), as an operator records them on the Inventory page: the record is
/// added, or, when the host's approval made one already, kept, and then updated with the memory
/// and one data MAC. The inventory takes the two together.
pub fn install_memory(world: &World, host: &str, bytes: u64, modules: u32) {
    let mac = "02:00:00:00:00:a1".to_owned();
    // A record the approval made is kept: this add is then refused, and the update below changes
    // it all the same.
    let _added = world.rpc::<op::AddRecordResponse>(
        ADD_RECORD,
        &op::AddRecordRequest {
            host_id: host.to_owned(),
            data_macs: vec![mac.clone()],
            ..op::AddRecordRequest::default()
        },
    );
    let _updated: op::UpdateRecordResponse = world
        .rpc(
            UPDATE_RECORD,
            &op::UpdateRecordRequest {
                host_id: host.to_owned(),
                data_macs: vec![mac],
                installed_memory_bytes: Some(bytes),
                memory_modules: Some(modules),
                ..op::UpdateRecordRequest::default()
            },
        )
        .expect("the record holds the installed memory");
}

/// The repair runs (`Maintenance.List`, newest first): those of the kind `repair`.
pub fn repair_runs(world: &World) -> Vec<op::MaintenanceRun> {
    let listed: op::ListMaintenanceRunsResponse = world
        .rpc(LIST_RUNS, &op::ListMaintenanceRunsRequest::default())
        .expect("the runs");
    listed
        .runs
        .into_iter()
        .filter(|run| run.kinds == [i32::from(pb::MaintenanceKind::Repair)])
        .collect()
}

/// The one repair run there is.
pub fn the_repair_run(world: &World) -> op::MaintenanceRun {
    let mut runs = repair_runs(world);
    assert_eq!(runs.len(), 1, "one repair run: {runs:?}");
    runs.remove(0)
}

/// `Alerts.Acknowledge` of `host`'s alert of `finding` with `notes`: the refusal's message (a
/// token of `AlertsRefusal`), if refused.
pub fn acknowledge(world: &World, host: &str, finding: &str, notes: &str) -> Result<(), String> {
    world
        .rpc::<op::AcknowledgeAlertResponse>(
            ACKNOWLEDGE,
            &op::AcknowledgeAlertRequest {
                host_id: host.to_owned(),
                finding: finding.to_owned(),
                notes: notes.to_owned(),
            },
        )
        .map(|_| ())
        .map_err(|(_, message)| message)
}

/// `Maintenance.PutBack` of `host` in the run `run_id` with the notes `notes`: the refusal's
/// message (a token of `MaintenanceRefusal`), if refused.
pub fn put_back(world: &World, run_id: &str, host: &str, notes: &str) -> Result<(), String> {
    world
        .rpc::<op::PutBackMaintenanceHostResponse>(
            PUT_BACK,
            &op::PutBackMaintenanceHostRequest {
                run_id: run_id.to_owned(),
                host_id: host.to_owned(),
                reason: notes.to_owned(),
            },
        )
        .map(|_| ())
        .map_err(|(_, message)| message)
}

/// The ops store's clock of `world` reads `unix` (it moves forward only).
pub fn at(world: &World, unix: u64) {
    let now = world.unix();
    assert!(unix >= now, "the clock moves forward: {now} to {unix}");
    world.advance_unix(unix - now);
}
