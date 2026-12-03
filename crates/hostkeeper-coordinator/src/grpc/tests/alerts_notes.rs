//! `Alerts.Acknowledge` and `Alerts.Rebaseline` end to end, through the router as the private
//! listener serves it: the two calls by gRPC and by the gateway the console calls, with the
//! operator's token; the alert they acknowledge listed `acknowledged` afterwards; CI's token
//! refused `forbidden` and no token `unauthorized`; and each refusal's status and token. No
//! socket.

use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hyper::StatusCode;
use serde_json::Value;
use tonic::Code;

use super::operator::World;
use super::support::decode;
use super::targets::{gateway, grpc, refused};
use crate::baseline::{Capacity, HostBaseline};
use crate::hardware_log::Record;
use crate::rollback_tests::who;
use crate::testutil::{OPERATOR, beat, ci_token};

/// The path of `Alerts.Acknowledge`.
const ACKNOWLEDGE: &str = "/hostkeeper.operator.v1.Alerts/Acknowledge";

/// The path of `Alerts.Rebaseline`.
const REBASELINE: &str = "/hostkeeper.operator.v1.Alerts/Rebaseline";

/// The finding of the alert the tests acknowledge.
const FINDING: &str = "memory_uncorrectable/DIMM D1";

/// The notes of the calls.
const NOTES: &str = "replaced DIMM D1";

/// A coordinator that heard the host `d1` announce `host-health-v1` and holds one uncorrectable
/// memory error of it, and a baseline of it that holds a capacity report.
fn world_with_a_fault(name: &str) -> World {
    let world = World::new(name);
    let mut heard = beat("1.0");
    heard
        .agent_features
        .push(crate::host_health::FEATURE.to_owned());
    world
        .coordinator
        .heartbeat_native(who("d1"), heard)
        .expect("a heartbeat");
    let record = Record {
        event_id: "sel:1".to_owned(),
        time_unix: 1_800_000_000 - 60,
        component: "memory".to_owned(),
        subject: "DIMM D1".to_owned(),
        severity: "critical".to_owned(),
        state: "event".to_owned(),
        source: "sel".to_owned(),
        code: "memory_uncorrectable".to_owned(),
        message: "Uncorrectable ECC error on DIMM D1".to_owned(),
        ..Record::default()
    };
    world
        .coordinator
        .write_own_records(&"d1".parse().expect("a host id"), vec![record])
        .expect("written");
    let held = HostBaseline {
        last: Capacity {
            mem_total_kib: 251_543_660,
            ..Capacity::default()
        },
        ..HostBaseline::default()
    };
    world
        .coordinator
        .health
        .baselines
        .put("d1", &held)
        .expect("seeded");
    world
}

/// The acknowledgement of [`FINDING`] of `d1`.
fn ack() -> proto::AcknowledgeAlertRequest {
    proto::AcknowledgeAlertRequest {
        host_id: "d1".to_owned(),
        finding: FINDING.to_owned(),
        notes: NOTES.to_owned(),
    }
}

/// The rebaseline of `d1`.
fn rebase() -> proto::RebaselineHostRequest {
    proto::RebaselineHostRequest {
        host_id: "d1".to_owned(),
        notes: NOTES.to_owned(),
    }
}

/// The entry `action` by the operator for `d1` with [`NOTES`], as an answer says it.
fn is_entry(entry: &proto::AuditEntry, action: &str) -> bool {
    entry.action == action
        && entry.by() == proto::Actor::Operator
        && entry.by_name.as_deref() == Some("operator")
        && entry.node_id.as_deref() == Some("d1")
        && entry.reason.as_deref() == Some(NOTES)
}

/// Proves: `Alerts.Acknowledge` over gRPC with the operator's token answers the audit entry
/// (`alert_acknowledge`, by the operator, for `d1`, the notes as its reason), and `Alerts.List`
/// then lists the alert `acknowledged`; the gateway answers the same call as JSON.
///
/// Catches: a method the router does not serve, and an acknowledgement that the list does not
/// show.
#[tokio::test]
async fn acknowledge_is_served_by_grpc_and_the_gateway() {
    let world = world_with_a_fault("grpc-alerts-ack");
    let (code, said, body) = grpc(&world, ACKNOWLEDGE, Some(OPERATOR), ack()).await;
    assert_eq!((code, said.as_str()), (Code::Ok, ""));
    let answered: proto::AcknowledgeAlertResponse = decode(&body.expect("a reply"));
    let entry = answered.entry.expect("an entry");
    assert!(is_entry(&entry, "alert_acknowledge"), "{entry:?}");

    let (code, _, body) = grpc(
        &world,
        "/hostkeeper.operator.v1.Alerts/List",
        Some(OPERATOR),
        proto::ListAlertsRequest {},
    )
    .await;
    assert_eq!(code, Code::Ok);
    let listed: proto::ListAlertsResponse = decode(&body.expect("a reply"));
    let alert = listed
        .alerts
        .iter()
        .find(|alert| alert.finding == FINDING)
        .expect("the alert");
    assert!(alert.acknowledged, "{alert:?}");

    let json =
        r#"{"hostId":"d1","finding":"memory_uncorrectable/DIMM D1","notes":"replaced DIMM D1"}"#;
    let (status, text) = gateway(&world, ACKNOWLEDGE, OPERATOR, json).await;
    assert_eq!(status, StatusCode::OK, "{text}");
    let said: Value = serde_json::from_str(&text).expect("JSON");
    assert_eq!(said["entry"]["action"], "alert_acknowledge");
    assert_eq!(said["entry"]["nodeId"], "d1");
    assert_eq!(said["entry"]["reason"], NOTES);
}

/// Proves: `Alerts.Rebaseline` over gRPC and over the gateway answers the audit entry
/// (`alert_rebaseline`, by the operator, for `d1`, the notes as its reason) and confirms the host's
/// baseline.
///
/// Catches: a method the router does not serve, and a rebaseline that answers and changes nothing.
#[tokio::test]
async fn rebaseline_is_served_by_grpc_and_the_gateway() {
    let world = world_with_a_fault("grpc-alerts-rebaseline");
    let (code, said, body) = grpc(&world, REBASELINE, Some(OPERATOR), rebase()).await;
    assert_eq!((code, said.as_str()), (Code::Ok, ""));
    let answered: proto::RebaselineHostResponse = decode(&body.expect("a reply"));
    let entry = answered.entry.expect("an entry");
    assert!(is_entry(&entry, "alert_rebaseline"), "{entry:?}");
    let held = world.coordinator.health.baselines.get("d1").expect("read");
    assert_eq!(held.map(|baseline| baseline.confirmed), Some(true));

    let json = r#"{"hostId":"d1","notes":"replaced DIMM D1"}"#;
    let (status, text) = gateway(&world, REBASELINE, OPERATOR, json).await;
    assert_eq!(status, StatusCode::OK, "{text}");
    let said: Value = serde_json::from_str(&text).expect("JSON");
    assert_eq!(said["entry"]["action"], "alert_rebaseline");
    assert_eq!(said["entry"]["nodeId"], "d1");
}

/// Proves: CI's token is refused `forbidden` and no token `unauthorized`, by gRPC, for both calls,
/// and CI's refused `forbidden` by the gateway; nothing is audited.
///
/// Catches: an operator's call reachable with a token the operator API does not take, which would
/// let a pipeline write notes and replace baselines.
#[tokio::test]
async fn neither_call_takes_ci_s_token_or_none() {
    let world = world_with_a_fault("grpc-alerts-notes-refused");
    // A CI token is taken once (its `jti` is kept), so each call mints its own.
    for (ci, want) in [
        (true, (Code::PermissionDenied, "forbidden")),
        (false, (Code::Unauthenticated, "unauthorized")),
    ] {
        let bearer = || ci.then(ci_token);
        let (code, said, _) = grpc(&world, ACKNOWLEDGE, bearer().as_deref(), ack()).await;
        assert_eq!((code, said.as_str()), want);
        let (code, said, _) = grpc(&world, REBASELINE, bearer().as_deref(), rebase()).await;
        assert_eq!((code, said.as_str()), want);
    }
    let (status, text) = gateway(&world, REBASELINE, &ci_token(), r#"{"hostId":"d1"}"#).await;
    assert_eq!(
        (status, text),
        (
            StatusCode::FORBIDDEN,
            refused("PERMISSION_DENIED", "forbidden")
        )
    );
    let audited = world.coordinator.ops().state().audit;
    assert!(
        audited
            .iter()
            .all(|entry| !entry.action.starts_with("alert_"))
    );
}

/// Proves: each refusal of the two calls is the status its proto comment names, with its token as
/// the whole message, by gRPC and by the gateway: no notes `INVALID_ARGUMENT` `notes_required`,
/// a host id that is no node id `INVALID_ARGUMENT` `invalid_request`, a finding no alert has
/// `NOT_FOUND` `unknown_alert`, a host with no baseline `NOT_FOUND` `unknown_host`.
///
/// Catches: a refusal the adapter answers with the status of another, and a token spelled other
/// than the proto's.
#[tokio::test]
async fn the_refusals_have_their_statuses_and_tokens() {
    let world = world_with_a_fault("grpc-alerts-notes-statuses");
    let acked = |host: &str, finding: &str, notes: &str| proto::AcknowledgeAlertRequest {
        host_id: host.to_owned(),
        finding: finding.to_owned(),
        notes: notes.to_owned(),
    };
    let rebased = |host: &str, notes: &str| proto::RebaselineHostRequest {
        host_id: host.to_owned(),
        notes: notes.to_owned(),
    };
    for (request, want) in [
        (
            acked("d1", FINDING, " "),
            (Code::InvalidArgument, "notes_required"),
        ),
        (
            acked("Not A Host", FINDING, NOTES),
            (Code::InvalidArgument, "invalid_request"),
        ),
        (
            acked("d1", "memory_uncorrectable/DIMM D2", NOTES),
            (Code::NotFound, "unknown_alert"),
        ),
    ] {
        let (code, said, _) = grpc(&world, ACKNOWLEDGE, Some(OPERATOR), request).await;
        assert_eq!((code, said.as_str()), want);
    }
    for (request, want) in [
        (rebased("d1", ""), (Code::InvalidArgument, "notes_required")),
        (rebased("d2", NOTES), (Code::NotFound, "unknown_host")),
    ] {
        let (code, said, _) = grpc(&world, REBASELINE, Some(OPERATOR), request).await;
        assert_eq!((code, said.as_str()), want);
    }
    let (status, text) = gateway(&world, ACKNOWLEDGE, OPERATOR, r#"{"hostId":"d1"}"#).await;
    assert_eq!(
        (status, text),
        (
            StatusCode::BAD_REQUEST,
            refused("INVALID_ARGUMENT", "notes_required")
        )
    );
    let (status, text) = gateway(
        &world,
        REBASELINE,
        OPERATOR,
        r#"{"hostId":"d2","notes":"replaced DIMM D1"}"#,
    )
    .await;
    assert_eq!(
        (status, text),
        (StatusCode::NOT_FOUND, refused("NOT_FOUND", "unknown_host"))
    );
}
