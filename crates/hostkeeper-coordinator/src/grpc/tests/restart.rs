//! The readiness restart over gRPC (`docs/design/host-updates.md`, section 3.9): the health
//! reason of a service entry reaches the coordinator's reader, and a service that stays unready
//! is answered the `restart` case of `Order` on the wire, whose verdict is acknowledged.

use std::sync::Arc;
use std::sync::atomic::Ordering;

use hostkeeper_proto::hostkeeper::agent::v1 as proto;
use hostkeeper_wire::wire::read_heartbeat;
use serde_json::json;
use tonic::Code;

use super::agent::{agent, request, service_json};
use super::heartbeat::{beat, proto_message, svc, updater};
use crate::grpc::beat_map;
use crate::marks_support::{WEB, native_targets, rig, set_targets};

/// A service entry of `svc` 1.0 that does not answer, for `reason`.
fn unready(reason: Option<&str>) -> proto::ServiceBeat {
    proto::ServiceBeat {
        name: "svc".to_owned(),
        version: "1.0".to_owned(),
        health: proto::Health::Unhealthy as i32,
        health_reason: reason.map(str::to_owned),
        ..proto::ServiceBeat::default()
    }
}

/// Proves: an entry's `health_reason` is the JSON entry's `health_reason` as it was sent, an
/// entry with none has no key, and the JSON reader reads it back into the service's beat.
///
/// Catches: a reason the daemon reports that the coordinator drops before any rule reads it, so a
/// service is never seen to be unready.
#[test]
fn a_services_health_reason_reaches_the_reader() {
    assert_eq!(
        service_json(unready(Some("status_non_2xx")))["health_reason"],
        json!("status_non_2xx")
    );
    assert!(service_json(unready(None)).get("health_reason").is_none());

    let message = request(
        agent("hostkeeper-daemon", "1.0"),
        &["order-v1"],
        vec![unready(Some("unreachable"))],
    );
    let read = read_heartbeat(&beat_map::json(&message, None), None).expect("a heartbeat");
    let listed = read.beat.services.expect("the services");
    assert_eq!(listed[0].health_reason.as_deref(), Some("unreachable"));
}

/// Proves: over gRPC, a daemon that announced `restart-v1` and reports a service unhealthy with
/// `status_non_2xx` in every heartbeat is answered no order before the manifest's window is over
/// and, at it, the `restart` case of `Order` for that service (try 1) under the order id of the
/// audit line, once; its verdict `restarted` is acknowledged and orders nothing.
///
/// Catches: an order that does not reach the heartbeat answer on the wire, a reason lost on the
/// way, or a verdict left unacknowledged.
#[tokio::test]
async fn a_service_that_stays_unready_is_answered_a_restart_on_the_wire() {
    let rig = rig("grpc-restart", "");
    let mut targets = native_targets(WEB, 7);
    for list in targets.values_mut() {
        for entry in &mut list.entries {
            let manifest = entry.manifest.as_mut().expect("a manifest");
            manifest.health_url = Some("http://127.0.0.1:9300/readyz".to_owned());
            manifest.readiness = Some(hostkeeper_proto::hostkeeper::release::v1::Readiness {
                restart_after_secs: 300,
                max_restarts_per_hour: None,
            });
        }
    }
    set_targets(&rig, WEB, "2.0", targets).await;
    let clock = Arc::clone(&rig.clock);
    let _dir = rig.dir;
    let coordinator = Arc::new(rig.coordinator);
    let who = updater("d1", "daemon");
    let heartbeat = |last: Option<proto::UpdateResult>| {
        let mut message = proto_message(&[svc(WEB, "2.0")]);
        message.features.push("restart-v1".to_owned());
        message.features.push("verdict-acks-v1".to_owned());
        let entry = &mut message.services[0];
        entry.health = proto::Health::Unhealthy as i32;
        entry.health_reason = Some("status_non_2xx".to_owned());
        entry.last_update = last;
        message
    };
    let order_of = |reply: super::heartbeat::Reply| reply.decode::<proto::HeartbeatResponse>();

    // The first heartbeat the coordinator hears of the host names its platform: no window yet.
    clock.store(1_999, Ordering::SeqCst);
    assert_eq!(
        order_of(beat(&coordinator, &who, &heartbeat(None)).await).order,
        None
    );
    clock.store(2_000, Ordering::SeqCst);
    assert_eq!(
        order_of(beat(&coordinator, &who, &heartbeat(None)).await).order,
        None
    );
    clock.store(2_299, Ordering::SeqCst);
    assert_eq!(
        order_of(beat(&coordinator, &who, &heartbeat(None)).await).order,
        None
    );

    clock.store(2_300, Ordering::SeqCst);
    let reply = beat(&coordinator, &who, &heartbeat(None)).await;
    assert_eq!(reply.token(), (Code::Ok, ""));
    let order = order_of(reply).order.expect("a restart");
    let audit = coordinator.ops().audit_after(0).expect("the audit");
    let line = audit
        .iter()
        .find(|entry| entry.action == "readiness_restart")
        .expect("the audit line");
    assert_eq!(
        order,
        proto::Order {
            order_id: format!("readiness-restart-{}", line.seq),
            r#try: 1,
            verb: Some(proto::order::Verb::Restart(proto::Restart {
                service: WEB.to_owned(),
            })),
        }
    );
    assert_eq!(
        order_of(beat(&coordinator, &who, &heartbeat(None)).await).order,
        None
    );

    let verdict = proto::UpdateResult {
        target: "2.0".to_owned(),
        outcome: proto::Outcome::Succeeded as i32,
        reason: "restarted".to_owned(),
        order_id: Some(order.order_id.clone()),
        order_try: Some(1),
        ..proto::UpdateResult::default()
    };
    let answer = order_of(beat(&coordinator, &who, &heartbeat(Some(verdict))).await);
    assert_eq!(answer.order, None);
    assert_eq!(answer.acks.len(), 1);
    assert_eq!(answer.acks[0].order_id, order.order_id);
    assert_eq!(answer.acks[0].service, WEB);
}

/// Proves: `restart-v1` is advertised, and offered to every daemon that announces features
/// whether or not it named it, with or without an SSH user CA, so a daemon that names it only once
/// a reply advertised it learns it from its first answer; an agent that announces no feature is
/// answered none.
///
/// Catches: the feature echoed only to a daemon that named it, which no daemon does before a reply
/// advertised it, so no restart would ever be sent.
#[tokio::test]
async fn restart_v1_is_offered_to_every_daemon_that_announces_features() {
    use crate::features::{FEATURES, offered};
    use crate::readiness_restart::FEATURE;

    assert_eq!(FEATURE, "restart-v1");
    assert!(FEATURES.contains(&FEATURE));
    assert!(offered(FEATURE, true));
    assert!(offered(FEATURE, false));

    let rig = rig("grpc-restart-offered", "");
    let _dir = rig.dir;
    let coordinator = Arc::new(rig.coordinator);
    let who = updater("d1", "daemon");
    let plain = proto_message(&[svc(WEB, "1.0")]);
    assert!(!plain.features.iter().any(|name| name == FEATURE));
    let answer: proto::HeartbeatResponse = beat(&coordinator, &who, &plain).await.decode();
    assert!(answer.features.iter().any(|name| name == FEATURE));

    let mut silent = plain;
    silent.features.clear();
    let answer: proto::HeartbeatResponse = beat(&coordinator, &who, &silent).await.decode();
    assert_eq!(answer.features, Vec::<String>::new());
}
