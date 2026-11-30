//! The gate's update to a version below the one a host runs, sent as the hooked `force_rollback`
//! ([`crate::force_rollback`]): to a daemon that announced `force-rollback-v1` only, with the
//! update's own terms, through the same rules as an update (an operator's hold among them). Every
//! time is the rig's clock; every transport is the in-process one, with the host's identity
//! explicit.

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_wire::wire::{
    ORDER_FEATURE, OrderId, Outcome, PackageDigest, ServiceBeat, ServiceReply, Token, UpdateResult,
};

use crate::assign_support::why_of;
use crate::decide::{Gate, Skip, Why};
use crate::force_rollback::FEATURE;
use crate::marks_support::{
    WEB, ask_typed, beat_of, digest, hold, native_target, rig, runs, scope_host, set, unhold,
};
use crate::order_terms::order_id_text;
use crate::orders::Order;
use crate::picks::TARGET_FEATURE;
use crate::testutil::{Rig, version};

/// What a daemon of this release announces once a reply advertised `force-rollback-v1`.
const DAEMON: &[&str] = &[
    "heartbeat-v2",
    "halt-v1",
    "deferred-v1",
    "forced-v1",
    "abort-v1",
    "install-v1",
    ORDER_FEATURE,
    TARGET_FEATURE,
    FEATURE,
];

/// [`DAEMON`] without `force-rollback-v1`: an earlier daemon, or one in its first heartbeat since
/// it started, before a reply advertised the feature.
fn without_feature() -> Vec<&'static str> {
    DAEMON.iter().copied().filter(|f| *f != FEATURE).collect()
}

/// The reply and the typed order a daemon announcing `features` that runs `services` is answered
/// with.
fn told(rig: &Rig, features: &[&str], services: Vec<ServiceBeat>) -> (ServiceReply, Option<Order>) {
    ask_typed(rig, "d1", "daemon", beat_of(features, services))
}

/// The update reply of `web` to `to`.
fn update_reply(to: &str) -> ServiceReply {
    ServiceReply::Update {
        service: Some(WEB.to_owned()),
        version: version(to),
    }
}

/// The rollback of `web` to `to`, whose package is [`digest`] `n`, at the first try: the terms an
/// update to `to` carries.
fn rollback_order(to: &str, n: u8) -> Order {
    Order::ForceRollback {
        target: Some(native_target(WEB, n)),
        service: WEB.to_owned(),
        version: version(to),
        digest: PackageDigest::parse(&digest(n)).expect("a digest"),
        index_digest: None,
        order_id: order_id_text(WEB, &version(to)),
        order_try: 1,
    }
}

/// A host that runs `web` 2.0 and whose daemon announced `force-rollback-v1` is ordered the
/// desired version set back to 1.0 as a `force_rollback` with the terms of the update to 1.0 (its
/// id, try, digest and entry), and that order goes out as the protobuf `force_rollback` with each
/// of those fields.
///
/// Catches: a desired version set back sent as an `update`, which the daemon refuses
/// `below_running` (the host that took the newer version is then never moved back by the plan,
/// and is not ordered the version again after that failure); and the rollback's terms or its
/// protobuf verb differing from the update's.
#[tokio::test]
async fn a_desired_version_below_the_running_one_goes_as_a_force_rollback() {
    let rig = rig("rollback-below", "");
    set(&rig, WEB, "1.0", 7).await;
    let (reply, order) = told(&rig, DAEMON, vec![runs(WEB, "2.0")]);
    assert_eq!(reply, update_reply("1.0"));
    let order = order.expect("an order");
    assert_eq!(order, rollback_order("1.0", 7));
    let sent = order.to_proto();
    assert_eq!(
        (sent.order_id.as_str(), sent.r#try),
        (order_id_text(WEB, &version("1.0")).as_str(), 1)
    );
    assert_eq!(
        sent.verb,
        Some(agent::order::Verb::ForceRollback(agent::ForceRollback {
            service: WEB.to_owned(),
            version: "1.0".to_owned(),
            package_digest: digest(7),
            index_digest: String::new(),
            target: Some(native_target(WEB, 7).target().clone()),
        }))
    );
}

/// Two builds of one release are told apart as the daemon tells them apart: a host that runs
/// `1.0+b2` is ordered `1.0+b1` as a `force_rollback`, and one that runs `1.0+b1` is ordered
/// `1.0+b2` as an `update`.
///
/// Catches: the downgrade judged by the release numbers alone, which call the two builds the same
/// release; the update to the lower build would then go out as an `update` and be refused
/// `below_running`.
#[tokio::test]
async fn a_lower_build_of_the_same_release_is_a_rollback() {
    let lower = rig("rollback-build", "");
    set(&lower, WEB, "1.0+b1", 7).await;
    assert_eq!(
        told(&lower, DAEMON, vec![runs(WEB, "1.0+b2")]).1,
        Some(rollback_order("1.0+b1", 7))
    );
    let higher = rig("rollback-build-up", "");
    set(&higher, WEB, "1.0+b2", 8).await;
    assert!(matches!(
        told(&higher, DAEMON, vec![runs(WEB, "1.0+b1")]).1,
        Some(Order::Update { version: ref to, .. }) if *to == version("1.0+b2")
    ));
}

/// A host whose daemon announced `force-rollback-v1` and runs a version below the desired one is
/// ordered an `update`, not a rollback.
///
/// Catches: every order to a daemon that takes the rollback sent as one, which would skip the
/// daemon's refusal of an update below the running version for orders that are no rollback.
#[tokio::test]
async fn an_update_above_the_running_version_stays_an_update() {
    let rig = rig("rollback-above", "");
    set(&rig, WEB, "2.0", 7).await;
    let (reply, order) = told(&rig, DAEMON, vec![runs(WEB, "1.0")]);
    assert_eq!(reply, update_reply("2.0"));
    let Some(Order::Update {
        version: to,
        order_try,
        ..
    }) = &order
    else {
        panic!("not an update: {order:?}");
    };
    assert_eq!((to, *order_try), (&version("2.0"), 1));
}

/// A host that runs `web` 2.0 and whose daemon has not announced `force-rollback-v1` (an earlier
/// daemon, or one in its first heartbeat since it started) is ordered nothing for the desired
/// version set back to 1.0, and the gate says why: `unsupported`. Its next heartbeat that announces
/// the feature is ordered the `force_rollback`.
///
/// Catches: the rollback sent as an `update` to a daemon that does not take the `force_rollback`:
/// it refuses the update `below_running`, and the coordinator, which does not order a version
/// again to a host that failed it, then leaves the host on the newer version for good.
#[tokio::test]
async fn a_daemon_that_does_not_take_a_rollback_is_ordered_none_until_it_does() {
    force_rollback_v1_is_acted_on().await;
}

/// The proof that `force-rollback-v1` is acted on, for the test that every advertised feature is
/// ([`crate::http_tests`]): a host whose daemon does not announce it is ordered no rollback and is
/// told `unsupported`; announced, the same host is ordered the `force_rollback`.
pub(crate) async fn force_rollback_v1_is_acted_on() {
    let rig = rig("rollback-unannounced", "");
    set(&rig, WEB, "1.0", 7).await;
    assert_eq!(
        told(&rig, &without_feature(), vec![runs(WEB, "2.0")]),
        (ServiceReply::Nothing, None)
    );
    assert_eq!(why_of(&rig, WEB, "d1"), Some(Why::Skip(Skip::Unsupported)));
    assert_eq!(
        told(&rig, DAEMON, vec![runs(WEB, "2.0")]),
        (update_reply("1.0"), Some(rollback_order("1.0", 7)))
    );
}

/// An operator's hold of the host holds its rollback as it holds an update: the held host is
/// ordered nothing and the gate says `held`; released, it is ordered the `force_rollback`.
///
/// Catches: a rollback that goes past the rules of the update plan, as the hookless force does,
/// so that holding some hosts back (the last of a storage cluster's masters, say) does not keep
/// them from being rolled back with the rest.
#[tokio::test]
async fn a_held_host_is_ordered_no_rollback_until_it_is_released() {
    let rig = rig("rollback-held", "");
    set(&rig, WEB, "1.0", 7).await;
    hold(&rig, WEB, scope_host("d1")).expect("held");
    assert_eq!(
        told(&rig, DAEMON, vec![runs(WEB, "2.0")]),
        (ServiceReply::Nothing, None)
    );
    assert_eq!(why_of(&rig, WEB, "d1"), Some(Why::Gate(Gate::Held)));
    unhold(&rig, WEB, scope_host("d1")).expect("released");
    assert_eq!(
        told(&rig, DAEMON, vec![runs(WEB, "2.0")]),
        (update_reply("1.0"), Some(rollback_order("1.0", 7)))
    );
}

/// A host that reports the desired version 1.0 failed with the reason `below_running` (the
/// daemon's answer to an `update` that a coordinator from before `force_rollback` sent it) while
/// it runs 2.0 is ordered the `force_rollback`; the same failure with any other reason holds it,
/// told `failed_here`, as any failed update does.
///
/// Catches: a host left on the newer version for good by the refusal of the `update` it was sent
/// before its coordinator sent rollbacks as `force_rollback`; and a real failure of the rollback
/// ordered again.
#[tokio::test]
async fn a_refusal_below_running_does_not_hold_the_rollback_and_another_failure_does() {
    let refused = |reason: &str| {
        let mut one = runs(WEB, "2.0");
        let mut verdict = UpdateResult::new(version("1.0"), Outcome::Failed);
        verdict.reason = Token::parse(reason);
        verdict.order_id = OrderId::parse(&order_id_text(WEB, &version("1.0")));
        verdict.order_try = Some(1);
        one.last_update = Some(verdict);
        one
    };
    let rig_below = rig("rollback-stale-refusal", "");
    set(&rig_below, WEB, "1.0", 7).await;
    let Some(Order::ForceRollback { order_try, .. }) =
        told(&rig_below, DAEMON, vec![refused("below_running")]).1
    else {
        panic!("no rollback ordered");
    };
    assert_eq!(order_try, 2);
    let rig_failed = rig("rollback-failed-here", "");
    set(&rig_failed, WEB, "1.0", 7).await;
    assert_eq!(
        told(&rig_failed, DAEMON, vec![refused("verify_failed")]),
        (ServiceReply::Nothing, None)
    );
    assert_eq!(
        why_of(&rig_failed, WEB, "d1"),
        Some(Why::Skip(Skip::FailedHere))
    );
}
