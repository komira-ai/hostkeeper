//! The readiness restart (`docs/design/host-updates.md`, section 3.9, `readiness_restart`): a
//! service that runs and does not answer its health URL is restarted by an order of the
//! coordinator once it has been seen so for the manifest's `restart_after_secs`, at most
//! `max_restarts_per_hour` times an hour, each audited before it is queued. Every time is the
//! rig's clock.

use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_proto::hostkeeper::release::v1::Readiness;
use hostkeeper_wire::wire::{Agent, AgentName, Answer, ServiceBeat};
use serde_json::{Value, json};

use crate::group_decision_support::{Farm, policy};
use crate::host_groups_support::SELF;
use crate::marks_support::{
    INSTALLER, WEB, beat_of, hear_apt, hold, native_targets, operator, rig, runs, scope_host,
    set_targets, who,
};
use crate::ops::AuditEntry;
use crate::orders::Order;
use crate::readiness_restart::FEATURE;
use crate::releases::Targets;
use crate::rollback_tests::unwritable;
use crate::testutil::{OPERATOR, Rig, version};

/// The window of the manifests of these tests, in seconds.
const AFTER: u64 = 300;

/// The time the rig starts at, and every test's first heartbeat.
const START: u64 = 2_000;

/// The targets of `WEB` whose manifest asks for `readiness` and has a health URL.
fn targets(readiness: Option<Readiness>) -> Targets {
    let mut targets = native_targets(WEB, 7);
    for list in targets.values_mut() {
        for entry in &mut list.entries {
            let manifest = entry.manifest.as_mut().expect("a manifest");
            manifest.health_url = Some("http://127.0.0.1:9300/readyz".to_owned());
            manifest.readiness = readiness;
        }
    }
    targets
}

/// A readiness of the window [`AFTER`] and at most `max` restarts an hour (3 when none).
fn readiness(max: Option<u32>) -> Option<Readiness> {
    Some(Readiness {
        restart_after_secs: AFTER,
        max_restarts_per_hour: max,
    })
}

/// A rig whose `WEB` is desired at 2.0 with `readiness` in the manifest, at [`START`].
async fn desired(name: &str, readiness: Option<Readiness>) -> Rig {
    let rig = rig(name, "");
    set_targets(&rig, WEB, "2.0", targets(readiness)).await;
    prime(&rig, "d1");
    rig.at(START);
    rig
}

/// The first heartbeat of `host` the coordinator hears, at `at`, which names its platform and
/// starts no window: the service is healthy.
fn prime(rig: &Rig, host: &str) {
    let first = tell(rig, START - 1, host, &restarting(), vec![runs(WEB, "2.0")]);
    assert_eq!(first.1, None);
}

/// `WEB` at the desired 2.0, which does not answer: unhealthy for `reason`.
fn unready(reason: Option<&str>) -> ServiceBeat {
    let mut one = json!({"name": WEB, "version": "2.0", "health": "unhealthy"});
    if let Some(reason) = reason {
        one["health_reason"] = Value::String(reason.to_owned());
    }
    serde_json::from_value(one).expect("a service beat")
}

/// The features of a daemon that takes the restart.
fn restarting() -> Vec<&'static str> {
    let mut features = INSTALLER.to_vec();
    features.push(FEATURE);
    features
}

/// The answer and the order for a heartbeat of `host` at `at` that announces `features`.
fn tell(
    rig: &Rig,
    at: u64,
    host: &str,
    features: &[&str],
    services: Vec<ServiceBeat>,
) -> (Answer, Option<Order>) {
    rig.at(at);
    let identity = who(host, "daemon");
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

/// The order `d1` is sent at `at` when it reports `WEB` unready for `status_non_2xx`.
fn unready_at(rig: &Rig, at: u64) -> Option<Order> {
    tell(
        rig,
        at,
        "d1",
        &restarting(),
        vec![unready(Some("status_non_2xx"))],
    )
    .1
}

/// The audit entries of `action`.
fn audited(rig: &Rig, action: &str) -> Vec<AuditEntry> {
    crate::halt_heal_tests::entries(rig, action)
}

/// Whether `order` is the restart of `WEB`.
fn restarts_web(order: &Option<Order>) -> bool {
    matches!(order, Some(Order::Restart { service, .. }) if service == WEB)
}

/// Proves: a service that stays unhealthy with `status_non_2xx` is not ordered anything before
/// the manifest's window is over; at the window the reply carries the `restart` of that service
/// under the order id `readiness-restart-<n>` of the audit line, `readiness_restart` by the
/// coordinator naming the host, the service and why, which `Releases.Status` shows in its audit;
/// the next restart comes only after another
/// window, and numbers itself second.
///
/// Catches: a restart ordered at the first unhealthy beat, one with no audit line, or one ordered
/// at every heartbeat once the window is over.
#[tokio::test]
async fn an_unready_service_is_restarted_once_its_window_is_over_and_again_after_another() {
    let rig = desired("restart-window", readiness(None)).await;
    assert_eq!(unready_at(&rig, START), None);
    assert_eq!(unready_at(&rig, START + AFTER - 1), None);
    assert!(audited(&rig, "readiness_restart").is_empty());

    let order = unready_at(&rig, START + AFTER);
    let first = audited(&rig, "readiness_restart");
    assert_eq!(first.len(), 1);
    assert_eq!(
        order,
        Some(Order::Restart {
            service: WEB.to_owned(),
            order_id: format!("readiness-restart-{}", first[0].seq),
        })
    );
    assert_eq!(first[0].by, "coordinator");
    assert_eq!(first[0].service.as_deref(), Some(WEB));
    assert_eq!(first[0].node_id.as_deref(), Some("d1"));
    assert_eq!(
        first[0].reason.as_deref(),
        Some("not ready for 300 s (status_non_2xx): restart 1 of at most 3 in an hour")
    );
    // `Releases.Status` shows the restart with its reason, in the audit it answers.
    let status = rig.coordinator.status(Some(OPERATOR)).expect("the status");
    let shown = crate::grpc::report::status(&status, "").audit;
    let restart = shown
        .iter()
        .find(|entry| entry.action == "readiness_restart")
        .expect("the restart in the status");
    assert_eq!(
        (restart.by_name.as_deref(), restart.reason.as_deref()),
        (Some("coordinator"), first[0].reason.as_deref())
    );

    // Sent once, and the window starts again.
    assert_eq!(unready_at(&rig, START + AFTER), None);
    assert_eq!(unready_at(&rig, START + 2 * AFTER - 1), None);
    let order = unready_at(&rig, START + 2 * AFTER);
    assert!(restarts_web(&order), "{order:?}");
    let all = audited(&rig, "readiness_restart");
    assert_eq!(all.len(), 2);
    assert_eq!(
        all[1].reason.as_deref(),
        Some("not ready for 300 s (status_non_2xx): restart 2 of at most 3 in an hour")
    );
}

/// Proves: `unreachable` is restarted as `status_non_2xx` is, and the reason of the audit line
/// names it.
///
/// Catches: a restart that reads only one of the two reasons.
#[tokio::test]
async fn an_unreachable_service_is_restarted() {
    let rig = desired("restart-unreachable", readiness(None)).await;
    for at in [START, START + AFTER] {
        let order = tell(
            &rig,
            at,
            "d1",
            &restarting(),
            vec![unready(Some("unreachable"))],
        )
        .1;
        assert_eq!(restarts_web(&order), at == START + AFTER, "{order:?}");
    }
    assert_eq!(
        audited(&rig, "readiness_restart")[0].reason.as_deref(),
        Some("not ready for 300 s (unreachable): restart 1 of at most 3 in an hour")
    );
}

/// Proves: with at most 2 restarts an hour, the third window of an unready service is not
/// restarted: `readiness_restart_capped` is audited once, however many heartbeats follow, no
/// order is sent until an hour after the oldest restart, and then the next restart is ordered
/// and numbers itself past the one that aged out.
///
/// Catches: a cap that is not kept, one audited at every heartbeat, or one that never ends.
#[tokio::test]
async fn the_restarts_of_an_hour_are_capped_and_the_cap_said_once() {
    let rig = desired("restart-cap", readiness(Some(2))).await;
    let first = START + AFTER;
    unready_at(&rig, START);
    assert!(restarts_web(&unready_at(&rig, first)));
    assert!(restarts_web(&unready_at(&rig, first + AFTER)));

    for at in [first + 2 * AFTER, first + 3 * AFTER, first + 4 * AFTER] {
        assert_eq!(unready_at(&rig, at), None);
    }
    let capped = audited(&rig, "readiness_restart_capped");
    assert_eq!(capped.len(), 1);
    assert_eq!(capped[0].by, "coordinator");
    assert_eq!(capped[0].node_id.as_deref(), Some("d1"));
    assert_eq!(
        capped[0].reason.as_deref(),
        Some(
            "not ready for 300 s (status_non_2xx): 2 restarts in the last hour already; no more until an hour after the oldest"
        )
    );
    assert_eq!(audited(&rig, "readiness_restart").len(), 2);

    // The first restart ages out an hour after it was ordered, not before.
    assert_eq!(unready_at(&rig, first + 3_599), None);
    let order = unready_at(&rig, first + 3_600);
    assert!(restarts_web(&order), "{order:?}");
    let all = audited(&rig, "readiness_restart");
    assert_eq!(all.len(), 3);
    assert_eq!(
        all[2].reason.as_deref(),
        Some("not ready for 3300 s (status_non_2xx): restart 2 of at most 2 in an hour")
    );
}

/// Proves: a heartbeat that shows the service healthy ends the window: the service that is
/// unready again is restarted a whole window after it was first seen so again, not before.
///
/// Catches: a window that keeps counting through a healthy beat.
#[tokio::test]
async fn a_healthy_heartbeat_starts_the_window_again() {
    let rig = desired("restart-healthy", readiness(None)).await;
    unready_at(&rig, START);
    let healthy = tell(
        &rig,
        START + 200,
        "d1",
        &restarting(),
        vec![runs(WEB, "2.0")],
    );
    assert_eq!(healthy.1, None);
    assert_eq!(unready_at(&rig, START + 250), None);
    assert_eq!(unready_at(&rig, START + AFTER), None);
    assert_eq!(unready_at(&rig, START + 250 + AFTER - 1), None);
    assert!(restarts_web(&unready_at(&rig, START + 250 + AFTER)));
}

/// Proves: no other health reason is restarted, nor an unhealthy service that gives none:
/// `url_invalid`, `stopped`, `redirect` and a missing reason order nothing in any window, and
/// audit nothing; nor does a service that gives a reason and is not unhealthy.
///
/// Catches: a restart of a service whose restart cannot help (the URL is wrong, the unit is
/// stopped on purpose).
#[tokio::test]
async fn other_reasons_are_never_restarted() {
    let rig = desired("restart-reasons", readiness(None)).await;
    for reason in [Some("url_invalid"), Some("stopped"), Some("redirect"), None] {
        for at in [START, START + AFTER, START + 2 * AFTER] {
            let order = tell(&rig, at, "d1", &restarting(), vec![unready(reason)]).1;
            assert_eq!(order, None, "{reason:?} at {at}");
        }
    }
    let mut healthy = unready(Some("status_non_2xx"));
    healthy.health = hostkeeper_wire::wire::Health::Healthy;
    for at in [START, START + AFTER] {
        assert_eq!(
            tell(&rig, at, "d1", &restarting(), vec![healthy.clone()]).1,
            None
        );
    }
    assert!(audited(&rig, "readiness_restart").is_empty());
}

/// Proves: a service whose manifest has no `readiness` is never restarted, and nor is one whose
/// release the coordinator holds no entry of for the host.
///
/// Catches: a restart of every unhealthy service.
#[tokio::test]
async fn a_manifest_without_readiness_is_never_restarted() {
    let rig = desired("restart-no-readiness", None).await;
    for at in [START, START + AFTER, START + 2 * AFTER] {
        assert_eq!(unready_at(&rig, at), None);
    }
    assert!(audited(&rig, "readiness_restart").is_empty());

    // `db` has no desired version at all.
    let mut one = unready(Some("status_non_2xx"));
    one.name = "db".parse().expect("a name");
    for at in [START + 3 * AFTER, START + 4 * AFTER] {
        let order = tell(&rig, at, "d1", &restarting(), vec![one.clone()]).1;
        assert!(!matches!(order, Some(Order::Restart { .. })), "{order:?}");
    }
}

/// Proves: a daemon that did not announce `restart-v1` is never ordered a restart, and nor is
/// one that heartbeats over the JSON route, which carries no order.
///
/// Catches: an order sent to a daemon that refuses the verb, or queued for a transport that
/// cannot carry it.
#[tokio::test]
async fn a_daemon_that_cannot_take_a_restart_is_never_sent_one() {
    let rig = desired("restart-old-daemon", readiness(None)).await;
    for at in [START, START + AFTER, START + 2 * AFTER] {
        let order = tell(
            &rig,
            at,
            "d1",
            INSTALLER,
            vec![unready(Some("status_non_2xx"))],
        )
        .1;
        assert_eq!(order, None);
    }
    for at in [START + 3 * AFTER, START + 4 * AFTER] {
        rig.at(at);
        let heartbeat = beat_of(&restarting(), vec![unready(Some("status_non_2xx"))]);
        rig.coordinator
            .heartbeat(who("d1", "daemon"), heartbeat)
            .expect("answered");
    }
    assert!(audited(&rig, "readiness_restart").is_empty());
    // The daemon that takes it is ordered it once the window of its own heartbeats is over.
    assert_eq!(unready_at(&rig, START + 5 * AFTER), None);
    assert!(restarts_web(&unready_at(&rig, START + 6 * AFTER)));
}

/// Proves: an operator's hold of the service on the host pauses the restart, and the first
/// heartbeat after it is lifted starts the window.
///
/// Catches: a restart that undoes an operator's hold of a host.
#[tokio::test]
async fn a_held_service_is_not_restarted() {
    let rig = desired("restart-held", readiness(None)).await;
    hold(&rig, WEB, scope_host("d1")).expect("held");
    for at in [START, START + AFTER, START + 2 * AFTER] {
        assert_eq!(unready_at(&rig, at), None);
    }
    crate::marks_support::unhold(&rig, WEB, scope_host("d1")).expect("released");
    assert_eq!(unready_at(&rig, START + 3 * AFTER), None);
    assert!(restarts_web(&unready_at(&rig, START + 4 * AFTER)));
    assert!(audited(&rig, "readiness_restart").len() == 1);
}

/// Proves: a group that paused self-healing (`self_heal_paused`) is not restarted, and the host
/// is restarted once the policy is put again unpaused, a window after.
///
/// Catches: a pause the policy sets that the restart does not read.
#[tokio::test]
async fn a_group_that_paused_self_healing_is_not_restarted() {
    const GROUP: &str = "farm-linux";
    const PACKAGE: &str = "tierstore";
    let farm = Farm::new("restart-paused");
    farm.group(
        GROUP,
        &[PACKAGE],
        Some(policy(|p| p.self_heal_paused = true)),
    );
    farm.host("n1", GROUP);
    farm.world.seed_targets(GROUP, PACKAGE, "2.0", {
        let mut list = targets(readiness(None));
        for platform in list.values_mut() {
            for entry in &mut platform.entries {
                let manifest = entry.manifest.as_mut().expect("a manifest");
                manifest.package = Some(PACKAGE.to_owned());
                manifest.run = vec![format!("{PACKAGE}.service")];
            }
        }
        list
    });
    farm.world.rig.at(START - 1);
    let primed = farm.order_on(
        "n1",
        beat_of(&restarting(), vec![runs(SELF, "1.0"), runs(PACKAGE, "2.0")]),
    );
    assert_eq!(primed, None);
    let unready_package = || {
        let mut one = unready(Some("status_non_2xx"));
        one.name = PACKAGE.parse().expect("a name");
        beat_of(&restarting(), vec![runs(SELF, "1.0"), one])
    };
    let ask = |at: u64| {
        farm.world.rig.at(at);
        farm.order_on("n1", unready_package())
    };
    for at in [START, START + AFTER, START + 2 * AFTER] {
        assert_eq!(ask(at), None);
    }
    let group: crate::host_groups::GroupName = GROUP.parse().expect("a group name");
    let generation = farm
        .world
        .coordinator()
        .desired
        .host_group(&group)
        .expect("the group")
        .generation;
    farm.world
        .put_with(GROUP, &[SELF, PACKAGE], None, Some(generation))
        .expect("put again");
    assert_eq!(ask(START + 3 * AFTER), None);
    let order = ask(START + 4 * AFTER);
    assert!(
        matches!(&order, Some(Order::Restart { service, .. }) if service == PACKAGE),
        "{order:?}"
    );
    let audit = farm
        .world
        .coordinator()
        .ops()
        .audit_after(0)
        .expect("the audit");
    let restarted: Vec<_> = audit
        .iter()
        .filter(|entry| entry.action == "readiness_restart")
        .collect();
    assert_eq!(restarted.len(), 1);
    assert_eq!(restarted[0].host_group.as_deref(), Some(GROUP));
}

/// Proves: a host that is updating the service, one that holds a halt of its own, one a halt of
/// the coordinator names, and one under an operator's halt are never restarted.
///
/// Catches: a restart that interrupts an update or a halt, which an operator is to look at.
#[tokio::test]
async fn an_updating_or_halted_service_is_not_restarted() {
    let rig = desired("restart-halted", readiness(None)).await;
    let mut updating = unready(Some("status_non_2xx"));
    updating.updating = Some(version("2.1"));
    let mut halted = unready(Some("status_non_2xx"));
    halted.local_halt = Some(hostkeeper_wire::wire::LocalHalt {
        reason: None,
        generation: 1,
        age_secs: None,
    });
    for (n, one) in [updating, halted].into_iter().enumerate() {
        for at in [START, START + AFTER, START + 2 * AFTER] {
            let order = tell(&rig, at + n as u64, "d1", &restarting(), vec![one.clone()]).1;
            assert_eq!(order, None);
        }
    }

    // A halt of the coordinator d1 raised.
    let raised: ServiceBeat = serde_json::from_value(json!({
        "name": WEB, "version": "2.0", "health": "unhealthy",
        "health_reason": "status_non_2xx",
        "last_update": {"target": "2.1", "outcome": "failed", "phase": "halt",
            "reason": "not_ready"}
    }))
    .expect("a service beat");
    for at in [START + 3 * AFTER, START + 4 * AFTER, START + 5 * AFTER] {
        assert_eq!(
            tell(&rig, at, "d1", &restarting(), vec![raised.clone()]).1,
            None
        );
    }
    assert!(rig.coordinator.ops().marks(WEB).halt.is_some());
    // The same for another host that the halt does not name: it is restarted, the service is
    // not held there.
    rig.at(START + 5 * AFTER - 1);
    let first = tell(
        &rig,
        START + 5 * AFTER - 1,
        "d2",
        &restarting(),
        vec![runs(WEB, "2.0")],
    );
    assert_eq!(first.1, None);
    tell(
        &rig,
        START + 5 * AFTER,
        "d2",
        &restarting(),
        vec![unready(Some("status_non_2xx"))],
    );
    let order = tell(
        &rig,
        START + 6 * AFTER,
        "d2",
        &restarting(),
        vec![unready(Some("status_non_2xx"))],
    )
    .1;
    assert!(restarts_web(&order), "{order:?}");

    // An operator's halt names no host and holds every one.
    let second = desired("restart-operator-halt", readiness(None)).await;
    second
        .coordinator
        .halt(
            &operator(),
            proto::HaltRequest {
                service: WEB.to_owned(),
                reason: "a bad disk".to_owned(),
            },
        )
        .expect("halted");
    for at in [START, START + AFTER, START + 2 * AFTER] {
        assert_eq!(unready_at(&second, at), None);
    }
}

/// Proves: the service of the agent itself (`hostkeeper`, whose name the agent gives) is never
/// restarted.
///
/// Catches: a restart of the daemon that is to carry the order out.
#[tokio::test]
async fn the_agents_own_service_is_not_restarted() {
    let rig = desired("restart-own", readiness(None)).await;
    let own = |at: u64| {
        rig.at(at);
        let identity = who("d1", "daemon");
        let mut heartbeat = beat_of(&restarting(), vec![unready(Some("status_non_2xx"))]);
        heartbeat.agent = Some(Agent {
            name: AgentName::parse(WEB).expect("an agent name"),
            version: version("2.0"),
        });
        hear_apt(&rig, &identity, &heartbeat);
        rig.coordinator
            .heartbeat_with_orders(
                identity,
                heartbeat,
                crate::trusted_root::TrustedRootSaid::default(),
            )
            .expect("answered")
            .1
    };
    for at in [START, START + AFTER, START + 2 * AFTER] {
        assert_eq!(own(at), None);
    }
}

/// Proves: a service whose update to the desired version is under way is not restarted: the host
/// running 1.0 is ordered the update, and the order outstanding keeps the restart back however
/// long the service is unready.
///
/// Catches: a restart that interrupts the update the host was just ordered.
#[tokio::test]
async fn a_service_with_an_update_outstanding_is_not_restarted() {
    let rig = desired("restart-ordered", readiness(None)).await;
    let mut old = unready(Some("status_non_2xx"));
    old.version = version("1.0");
    for at in [START, START + AFTER, START + 2 * AFTER] {
        let order = tell(&rig, at, "d1", &restarting(), vec![old.clone()]).1;
        assert!(
            matches!(order, Some(Order::Update { .. }) | None),
            "{order:?}"
        );
    }
    assert!(audited(&rig, "readiness_restart").is_empty());
}

/// Proves: a restart that waits behind another order (an operator's abort queued for the host)
/// is sent at the next heartbeat, once, and is audited once.
///
/// Catches: a restart queued twice for one window, or lost behind an order that goes first.
#[tokio::test]
async fn a_restart_waits_behind_an_abort_and_is_sent_at_the_next_heartbeat() {
    let rig = desired("restart-queued", readiness(None)).await;
    unready_at(&rig, START);
    rig.coordinator.lock_fleet().queue_abort(
        crate::testutil::id("d1"),
        WEB.to_owned(),
        "abort-1".to_owned(),
    );
    let first = unready_at(&rig, START + AFTER);
    assert!(matches!(first, Some(Order::Abort { .. })), "{first:?}");
    let second = unready_at(&rig, START + AFTER);
    assert!(restarts_web(&second), "{second:?}");
    assert_eq!(unready_at(&rig, START + AFTER), None);
    assert_eq!(audited(&rig, "readiness_restart").len(), 1);
}

/// Proves: a restart queued behind another order is dropped when the host's next heartbeat cannot
/// carry it (its daemon no longer announces `restart-v1`): it is not sent when the host announces
/// it again, and the window starts again from that heartbeat.
///
/// Catches: a queued restart kept for a host that cannot take it, which holds back every later
/// restart of the service there and is sent stale when the host comes back.
#[tokio::test]
async fn a_queued_restart_is_dropped_for_a_heartbeat_that_cannot_carry_it() {
    let rig = desired("restart-queued-dropped", readiness(None)).await;
    unready_at(&rig, START);
    rig.coordinator.lock_fleet().queue_abort(
        crate::testutil::id("d1"),
        WEB.to_owned(),
        "abort-1".to_owned(),
    );
    let first = unready_at(&rig, START + AFTER);
    assert!(matches!(first, Some(Order::Abort { .. })), "{first:?}");
    let order = tell(
        &rig,
        START + AFTER,
        "d1",
        INSTALLER,
        vec![unready(Some("status_non_2xx"))],
    )
    .1;
    assert_eq!(order, None);
    assert_eq!(unready_at(&rig, START + AFTER + 1), None);
    assert_eq!(unready_at(&rig, START + 2 * AFTER), None);
    assert!(restarts_web(&unready_at(&rig, START + 2 * AFTER + 1)));
    assert_eq!(audited(&rig, "readiness_restart").len(), 2);
}

/// Proves: a restart that cannot be audited orders nothing and queues nothing: the host is sent
/// nothing at the heartbeats after its window, and nothing is audited.
///
/// Catches: a restart ordered with no line in the audit.
#[tokio::test]
async fn a_restart_that_cannot_be_audited_is_not_ordered() {
    let mut rig = desired("restart-unwritable", readiness(None)).await;
    rig.coordinator = crate::marks_support::start(&rig.dir, &rig.clock, "")
        .with_ops(unwritable(crate::ops::OpsState::default()));
    prime(&rig, "d1");
    for at in [START, START + AFTER, START + AFTER + 1, START + 2 * AFTER] {
        assert_eq!(unready_at(&rig, at), None);
    }
    assert!(audited(&rig, "readiness_restart").is_empty());
}
