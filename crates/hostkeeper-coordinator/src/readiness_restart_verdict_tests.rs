//! The verdict of a readiness restart, a force of the version the host runs
//! (`docs/design/host-updates.md`, section 3.9): taken out of the heartbeat before any rule reads
//! it, acknowledged as any order's, and audited `readiness_restart_failed` with its reason when
//! the host did not do the restart.

use hostkeeper_wire::wire::{Answer, ServiceBeat};
use serde_json::{Value, json};

use crate::marks_support::{INSTALLER, WEB, beat_of, hear_apt, rig, set_targets, who};
use crate::orders::Order;
use crate::testutil::Rig;
use crate::verdict_file::FEATURE as ACKS;

/// The window of the manifest, in seconds.
const AFTER: u64 = 300;

/// The time the rig starts at.
const START: u64 = 2_000;

/// A rig whose `WEB` is desired at 2.0, its manifest asking for a restart after [`AFTER`].
async fn desired(name: &str) -> Rig {
    let rig = rig(name, "");
    for (ver, n) in [("2.0", 7)] {
        let mut targets = crate::marks_support::native_targets(WEB, n);
        for list in targets.values_mut() {
            for entry in &mut list.entries {
                let manifest = entry.manifest.as_mut().expect("a manifest");
                manifest.health_url = Some("http://127.0.0.1:9300/readyz".to_owned());
                manifest.readiness = Some(hostkeeper_proto::hostkeeper::release::v1::Readiness {
                    restart_after_secs: AFTER,
                    max_restarts_per_hour: None,
                });
            }
        }
        set_targets(&rig, WEB, ver, targets).await;
    }
    rig.at(START);
    rig
}

/// The answer and the order for one heartbeat of `d1` at `at` that lists `services`, from a daemon
/// that takes the force and acknowledges verdicts.
fn beat_at(rig: &Rig, at: u64, services: Vec<ServiceBeat>) -> (Answer, Option<Order>) {
    rig.at(at);
    crate::readiness_restart_tests::remember(rig, "d1", &[], &services);
    let identity = who("d1", "daemon");
    let mut heartbeat = beat_of(INSTALLER, services);
    heartbeat.agent_features.push(ACKS.to_owned());
    hear_apt(rig, &identity, &heartbeat);
    rig.coordinator
        .heartbeat_with_orders(
            identity,
            heartbeat,
            crate::trusted_root::TrustedRootSaid::default(),
        )
        .expect("answered")
}

/// The answer and the order for a heartbeat of `d1` at `at` that lists `services`, the host
/// having repeated its last heartbeat every 15 seconds since it said it
/// ([`crate::readiness_restart_tests::between`]).
fn tell(rig: &Rig, at: u64, services: Vec<ServiceBeat>) -> (Answer, Option<Order>) {
    if let Some((_, said)) = crate::readiness_restart_tests::said(rig, "d1") {
        crate::readiness_restart_tests::between(rig, "d1", at, |time| {
            beat_at(rig, time, said.clone());
        });
    }
    beat_at(rig, at, services)
}

/// `service` at `running`, with the entry's facts from `extra` and `last_update`.
fn beat_with(service: &str, running: &str, health: &str, extra: Value) -> ServiceBeat {
    let mut one = json!({"name": service, "version": running, "health": health});
    one.as_object_mut()
        .expect("an object")
        .extend(extra.as_object().expect("an object").clone());
    serde_json::from_value(one).expect("a service beat")
}

/// The verdict of the restart `order_id`: `outcome` and `reason` (none: no reason), naming the
/// version the host runs.
fn verdict(order_id: &str, outcome: &str, reason: Option<&str>) -> Value {
    let mut last = json!({
        "target": "2.0", "outcome": outcome, "order_id": order_id, "order_try": 1
    });
    if let Some(reason) = reason {
        last["reason"] = reason.into();
    }
    json!({ "last_update": last })
}

/// The entries of `action` of the audit.
fn audited(rig: &Rig, action: &str) -> Vec<crate::ops::AuditEntry> {
    crate::halt_heal_tests::entries(rig, action)
}

/// Proves: the safety property of the take-out. A host that runs the desired 2.0, failed it after
/// the commit (a failure of the release, which counts toward the rollback) and does not answer its
/// health URL is restarted; its verdict of the restart, a success at the version it runs, does not
/// stand for it: the coordinator never holds the success as the host's last update. The verdict is acknowledged and audited nothing.
///
/// Catches: a restart that makes a host that failed a release look as if it had succeeded.
#[tokio::test]
async fn the_verdict_of_a_restart_does_not_lift_the_failure_of_a_release() {
    let rig = desired("restart-verdict-failed-here").await;
    let failed = || {
        beat_with(
            WEB,
            "2.0",
            "unhealthy",
            json!({
                "health_reason": "status_non_2xx",
                "last_update": {"target": "2.0", "outcome": "failed", "phase": "after_commit",
                    "class": "release", "reason": "not_ready", "order_id": "u-1", "order_try": 1}
            }),
        )
    };
    assert_eq!(tell(&rig, START - 1, vec![failed()]).1, None);
    assert_eq!(tell(&rig, START - 1, vec![failed()]).1, None);
    assert_eq!(tell(&rig, START, vec![failed()]).1, None);
    let order = tell(&rig, START + AFTER, vec![failed()]).1;
    let Some(Order::Force { order_id, .. }) = order else {
        panic!("not a restart: {order:?}");
    };
    let last = || {
        let fleet = rig.coordinator.lock_fleet();
        let host = fleet
            .get_in(WEB, &crate::testutil::id("d1"))
            .expect("a host");
        host.beat.last_update.clone()
    };
    let failure = last().expect("the failure");
    assert_eq!(failure.order_id.as_ref().map(|id| id.as_str()), Some("u-1"));

    let done = beat_with(
        WEB,
        "2.0",
        "healthy",
        verdict(&order_id, "succeeded", Some("restarted")),
    );
    let (answer, order) = tell(&rig, START + AFTER + 10, vec![done]);
    assert_eq!(order, None);
    assert_eq!(answer.acks.len(), 1);
    assert_eq!(answer.acks[0].order_id.as_str(), order_id);
    assert!(audited(&rig, "readiness_restart_failed").is_empty());
    assert!(
        last().is_none_or(|report| report.outcome != hostkeeper_wire::wire::Outcome::Succeeded),
        "the success of the restart does not stand for the host: {:?}",
        last()
    );
}

/// Proves: a verdict that is not a success, whatever its reason, is audited
/// `readiness_restart_failed` by the coordinator (a repair force's, `repair_force_failed`) with the
/// host, the service and the verdict's reason (`no_reason` when it has none), once for each order
/// though the host sends it again; a success is audited nothing, whatever reason it gives; every
/// verdict is acknowledged; the verdict of a service the coordinator does not manage is audited
/// too.
///
/// Catches: a refusal the operator never hears of, one audited at every heartbeat, or a
/// success reported as a failure.
#[tokio::test]
async fn a_restart_the_host_did_not_do_is_audited_once_with_its_reason() {
    let rig = desired("restart-verdict-audit").await;
    let cases = [
        ("readiness-restart-11", "failed", Some("not_installed")),
        ("readiness-restart-12", "failed", None),
        ("readiness-restart-13", "succeeded", Some("restarted")),
        ("readiness-restart-14", "succeeded", Some("other")),
        ("readiness-restart-15", "failed", Some("restart_failed")),
        ("repair-17", "failed", Some("not_ready")),
        ("repair-18", "succeeded", None),
    ];
    for (n, (order_id, outcome, reason)) in cases.into_iter().enumerate() {
        let at = START + 10 * n as u64;
        let one = beat_with(WEB, "2.0", "healthy", verdict(order_id, outcome, reason));
        for repeat in 0..2 {
            let (answer, order) = tell(&rig, at + repeat, vec![one.clone()]);
            assert_eq!(order, None);
            assert_eq!(answer.acks.len(), 1, "{order_id}");
            assert_eq!(answer.acks[0].order_id.as_str(), order_id);
        }
    }
    let ghost = beat_with(
        "ghost",
        "2.0",
        "healthy",
        verdict("readiness-restart-16", "failed", Some("busy")),
    );
    tell(&rig, START + 100, vec![ghost]);

    let failed = audited(&rig, "readiness_restart_failed");
    let said: Vec<(&str, &str)> = failed
        .iter()
        .map(|entry| {
            (
                entry.service.as_deref().expect("a service"),
                entry.reason.as_deref().expect("a reason"),
            )
        })
        .collect();
    assert_eq!(
        said,
        [
            (WEB, "not_installed"),
            (WEB, "no_reason"),
            (WEB, "restart_failed"),
            ("ghost", "busy"),
        ]
    );
    let repairs = audited(&rig, "repair_force_failed");
    assert_eq!(repairs.len(), 1);
    assert_eq!(repairs[0].reason.as_deref(), Some("not_ready"));
    assert_eq!(repairs[0].by, "coordinator");
    assert!(failed.iter().all(|entry| entry.by == "coordinator"
        && entry.node_id.as_deref() == Some("d1")
        && entry.host_group.is_none()));
}

/// Proves: a verdict whose order id is not a coordinator force's (no number, or the prefix of
/// another order) is read as the verdict of a release as always: nothing is audited for it.
///
/// Catches: a prefix match that takes the verdict of an update for a restart's.
#[tokio::test]
async fn only_an_automatic_forces_order_id_is_taken_out() {
    let rig = desired("restart-verdict-prefix").await;
    for (n, order_id) in ["readiness-restart-", "readiness-restart-x", "clear-rest-7"]
        .into_iter()
        .enumerate()
    {
        let one = beat_with(
            WEB,
            "2.0",
            "healthy",
            verdict(order_id, "failed", Some("busy")),
        );
        tell(&rig, START + n as u64, vec![one]);
    }
    assert!(audited(&rig, "readiness_restart_failed").is_empty());
}

/// Proves: a restart the host did not do whose audit cannot be written is logged and not audited:
/// the verdict is still taken out and acknowledged, and nothing is audited.
///
/// Catches: a failed audit that stops the heartbeat's answer.
#[tokio::test]
async fn a_verdict_that_cannot_be_audited_is_still_taken_out_and_acknowledged() {
    let mut rig = desired("restart-verdict-unwritable").await;
    rig.coordinator = crate::marks_support::start(&rig.dir, &rig.clock, "").with_ops(
        crate::rollback_tests::unwritable(crate::ops::OpsState::default()),
    );
    let one = beat_with(
        WEB,
        "2.0",
        "healthy",
        verdict("readiness-restart-21", "failed", Some("not_installed")),
    );
    let (answer, order) = tell(&rig, START + 60, vec![one]);
    assert_eq!(order, None);
    assert_eq!(answer.acks.len(), 1);
    assert!(audited(&rig, "readiness_restart_failed").is_empty());
}
