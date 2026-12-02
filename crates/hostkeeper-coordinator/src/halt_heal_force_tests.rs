//! The repair update of a halted host as a force (`docs/design/host-updates.md`, section 3.9,
//! `halt_heal`): the host retried once on a newer version is forced to it in the reply that
//! clears its halt, when it can be, and ordered the update otherwise.

use hostkeeper_wire::wire::{Answer, ServiceBeat};
use serde_json::json;

use crate::halt_heal_tests::{
    RETRIED, answer, entries, generation, halt_of, halting, repairs_to, updates_to,
};
use crate::marks_support::{
    INSTALLER, WEB, beat_of, digest, force_request, hear_apt, hosts_target, native_target,
    native_targets, operator, rig, set, set_targets, who,
};
use crate::orders::Order;
use crate::registry::Digest;
use crate::testutil::{Rig, version};

/// The reason of the retry of 0.3.224 by 0.3.225 when the host is ordered the update.
const HOOKED: &str =
    "retried once: 0.3.225 is desired, newer than 0.3.224, at which the host halted";

/// A rig whose `d1` halted its update of `WEB` to 0.3.224, with 0.3.225 desired after it.
async fn halted(name: &str) -> Rig {
    let rig = rig(name, "");
    set(&rig, WEB, "0.3.224", 7).await;
    answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    assert!(halt_of(&rig).is_some());
    set(&rig, WEB, "0.3.225", 8).await;
    rig
}

/// The answer and order for a heartbeat of `d1` that announces `features`.
fn tell(rig: &Rig, features: &[&str], services: Vec<ServiceBeat>) -> (Answer, Option<Order>) {
    let identity = who("d1", "daemon");
    let heartbeat = beat_of(features, services);
    hear_apt(rig, &identity, &heartbeat);
    rig.coordinator
        .heartbeat_with_orders(
            identity,
            heartbeat,
            crate::trusted_root::TrustedRootSaid::default(),
        )
        .expect("answered")
}

/// The features of a daemon that did not announce `forced-v1`.
fn without_force() -> Vec<&'static str> {
    INSTALLER
        .iter()
        .copied()
        .filter(|name| *name != "forced-v1")
        .collect()
}

/// Proves: the reply that clears the halt of a host retried once carries the force of the desired
/// version to that host: version 0.3.225, the entry picked for it, the generation the clear issued,
/// the order id `repair-<n>` of the `clear_halt` entry, try 1, and the audited reason says it is by
/// a force; the same reply tells the host the generation; and the force is sent once.
///
/// Catches: a repair that waits for the host to lift its own halt, or one queued again at every
/// heartbeat.
#[tokio::test]
async fn a_retried_host_is_forced_to_the_desired_version_in_the_reply_that_clears_its_halt() {
    let rig = halted("repair-force").await;
    let (told, order) = answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    let cleared = entries(&rig, "clear_halt");
    assert_eq!(cleared.len(), 1);
    assert_eq!(cleared[0].reason.as_deref(), Some(RETRIED));
    assert_eq!(told.halts.get(WEB), Some(&1));
    assert_eq!(
        order,
        Some(Order::Force {
            service: WEB.to_owned(),
            version: version("0.3.225"),
            digest: Digest::parse(&digest(8)).expect("a digest"),
            index_digest: None,
            halt_generation: 1,
            order_id: format!("repair-{}", cleared[0].seq),
            order_try: 1,
            target: Some(native_target(WEB, 8)),
        })
    );
    let (_, again) = answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    assert!(!matches!(again, Some(Order::Force { .. })), "{again:?}");
    assert_eq!(entries(&rig, "clear_halt").len(), 1);
}

/// Proves: a host that holds its own halt as well is forced in the same reply with the generation
/// past the one it holds (the force's generation is what lifts the halt), where the hooked update
/// would have waited for the host to lift it.
///
/// Catches: a repair force whose generation is not above the one the host holds, which the daemon
/// would hold.
#[tokio::test]
async fn the_repair_force_carries_the_generation_that_lifts_the_hosts_own_halt() {
    let rig = rig("repair-own-halt", "");
    set(&rig, WEB, "0.3.224", 7).await;
    let held = || halting(WEB, "0.3.223", "0.3.224", Some(5));
    answer(&rig, "d1", vec![held()]);
    set(&rig, WEB, "0.3.225", 8).await;
    let (told, order) = answer(&rig, "d1", vec![held()]);
    assert_eq!(told.halts.get(WEB), Some(&6));
    assert!(
        matches!(
            &order,
            Some(Order::Force {
                halt_generation: 6,
                ..
            })
        ) && repairs_to(&order, "0.3.225"),
        "{order:?}"
    );
}

/// Proves: a daemon that did not announce `forced-v1` is retried by the hooked update: the reply
/// that clears the halt orders the update of 0.3.225, the audited reason is the one without a
/// force, and no force is ever sent.
///
/// Catches: a force sent to a daemon that refuses the verb.
#[tokio::test]
async fn a_daemon_that_cannot_be_forced_is_ordered_the_update() {
    let rig = halted("repair-no-forced").await;
    let (_, order) = tell(
        &rig,
        &without_force(),
        vec![halting(WEB, "0.3.223", "0.3.224", None)],
    );
    assert!(updates_to(&order, "0.3.225"), "{order:?}");
    assert_eq!(
        entries(&rig, "clear_halt")[0].reason.as_deref(),
        Some(HOOKED)
    );
    assert!(
        rig.coordinator
            .lock_fleet()
            .autos
            .take(&crate::testutil::id("d1"))
            .is_none()
    );
}

/// Proves: a heartbeat on the JSON route, which carries no typed order, is retried by the hooked
/// update as well: the halt is cleared with the reason without a force, and none is queued.
///
/// Catches: a repair force queued for a transport that cannot send it, which the host would never
/// be sent.
#[tokio::test]
async fn a_heartbeat_that_carries_no_typed_order_is_retried_by_the_update() {
    let rig = halted("repair-json").await;
    let identity = who("d1", "daemon");
    let heartbeat = beat_of(INSTALLER, vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    hear_apt(&rig, &identity, &heartbeat);
    rig.coordinator
        .heartbeat(identity, heartbeat)
        .expect("answered");
    assert_eq!(
        entries(&rig, "clear_halt")[0].reason.as_deref(),
        Some(HOOKED)
    );
    assert!(
        rig.coordinator
            .lock_fleet()
            .autos
            .take(&crate::testutil::id("d1"))
            .is_none()
    );
}

/// Proves: a desired version the pick finds no entry of for the host is retried by the hooked
/// update path, which orders nothing for it: the halt is cleared with the reason without a force
/// and the host is sent no force.
///
/// Catches: a force queued with no entry picked.
#[tokio::test]
async fn a_version_with_no_entry_for_the_host_is_not_forced() {
    let rig = rig("repair-no-pick", "");
    set(&rig, WEB, "0.3.224", 7).await;
    answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    let mut elsewhere = native_targets(WEB, 8);
    elsewhere.retain(|platform, _| platform == "macos-arm64");
    set_targets(&rig, WEB, "0.3.225", elsewhere).await;
    let (_, order) = answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    assert!(!matches!(order, Some(Order::Force { .. })), "{order:?}");
    assert_eq!(
        entries(&rig, "clear_halt")[0].reason.as_deref(),
        Some(HOOKED)
    );
}

/// Proves: a repair force the host did not do is audited `repair_force_failed` by the coordinator
/// with the host, the service and the verdict's reason, once however often the host sends it; its
/// verdict raises no halt and stands for nothing; the host is then ordered the hooked update of the
/// desired version as any host is; the verdict is acknowledged.
///
/// Catches: a failed repair that is never told to an operator, one that halts the host again
/// before the update is tried, or one audited at every heartbeat.
#[tokio::test]
async fn a_failed_repair_force_is_audited_and_the_host_is_then_ordered_the_update() {
    let rig = halted("repair-failed").await;
    let (_, order) = answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    let Some(Order::Force { order_id, .. }) = order else {
        panic!("not a force: {order:?}");
    };
    let failed = || {
        let mut one = halting(WEB, "0.3.223", "0.3.225", None);
        one.last_update = serde_json::from_value(json!({
            "target": "0.3.225", "outcome": "failed", "phase": "halt", "reason": "not_ready",
            "order_id": order_id, "order_try": 1
        }))
        .expect("an update");
        one
    };
    for _ in 0..2 {
        let (told, order) = answer(&rig, "d1", vec![failed()]);
        assert!(updates_to(&order, "0.3.225"), "{order:?}");
        assert_eq!(told.halts.get(WEB), Some(&1));
        assert_eq!(halt_of(&rig), None);
    }
    let said = entries(&rig, "repair_force_failed");
    assert_eq!(said.len(), 1);
    assert_eq!(said[0].by, "coordinator");
    assert_eq!(said[0].service.as_deref(), Some(WEB));
    assert_eq!(said[0].node_id.as_deref(), Some("d1"));
    assert_eq!(said[0].reason.as_deref(), Some("not_ready"));
    assert_eq!(generation(&rig), 1);
    assert!(entries(&rig, "halt").len() == 1);
}

/// Proves: a standing force of an operator that orders the host wins over the repair force: the
/// reply that clears the host's own halt carries the operator's `force-<n>`, the clear is audited
/// with the reason without a force, and the host is sent no repair.
///
/// Catches: a repair force that goes in front of the operator's force.
#[tokio::test]
async fn a_standing_force_of_an_operator_wins_over_the_repair_force() {
    let rig = rig("repair-operator-force", "");
    set(&rig, WEB, "0.3.224", 7).await;
    answer(
        &rig,
        "d1",
        vec![halting(WEB, "0.3.223", "0.3.224", Some(5))],
    );
    set(&rig, WEB, "0.3.225", 8).await;
    rig.coordinator
        .force(
            &operator(),
            force_request(WEB, "0.3.225", hosts_target(&["d1"]), true),
        )
        .expect("forced");
    let (told, order) = answer(
        &rig,
        "d1",
        vec![halting(WEB, "0.3.223", "0.3.224", Some(5))],
    );
    assert!(
        matches!(&order, Some(Order::Force { order_id, .. }) if order_id == "force-1"),
        "{order:?}"
    );
    assert_eq!(told.halts.get(WEB), Some(&6));
    assert_eq!(
        entries(&rig, "clear_halt")
            .last()
            .and_then(|e| e.reason.as_deref()),
        Some(HOOKED)
    );
}
