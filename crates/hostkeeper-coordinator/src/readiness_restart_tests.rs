//! The readiness restart (`docs/design/host-updates.md`, section 3.9, `readiness_restart`): a
//! service that runs and does not answer its health URL is restarted by a force of the version it
//! runs, ordered by the coordinator once it has been seen so for the manifest's `restart_after_secs`, at most
//! `max_restarts_per_hour` times an hour, each audited before it is queued. Every time is the
//! rig's clock.

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::path::PathBuf;

use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_proto::hostkeeper::release::v1::Readiness;
use hostkeeper_wire::wire::{Agent, AgentName, Answer, ServiceBeat};
use serde_json::{Value, json};

use crate::force::FEATURE;
use crate::group_decision_support::{Farm, policy};
use crate::host_groups_support::SELF;
use crate::marks_support::{
    INSTALLER, WEB, beat_of, digest, hear_apt, hold, native_targets, operator, restart, rig, runs,
    scope_host, set_targets, who,
};
use crate::ops::AuditEntry;
use crate::orders::Order;
use crate::registry::Digest;
use crate::releases::Targets;
use crate::rollback_tests::unwritable;
use crate::testutil::{OPERATOR, Rig, id, version};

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

/// The entry of [`targets`] the pick finds for the rig's host, as an order carries it.
fn picked() -> crate::orders::PickedTarget {
    let list = targets(readiness(None));
    crate::orders::PickedTarget::new(list["linux-x86_64"].entries[0].clone())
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

/// The features of a daemon that takes the force.
fn restarting() -> Vec<&'static str> {
    INSTALLER.to_vec()
}

/// The features of a daemon that did not announce `forced-v1`.
fn without_force() -> Vec<&'static str> {
    INSTALLER
        .iter()
        .copied()
        .filter(|name| *name != FEATURE)
        .collect()
}

/// Seconds between the heartbeats of a live host.
const PERIOD: u64 = 15;

/// What a host said in its last heartbeat of the helpers below: its features and its services.
pub(crate) type Said = (Vec<String>, Vec<ServiceBeat>);

/// The heartbeats hosts said last, by the directory of the rig and the host.
type Memory = BTreeMap<(PathBuf, String), Said>;

thread_local! {
    static SAID: RefCell<Memory> = const { RefCell::new(BTreeMap::new()) };
}

/// What `host` said in its last heartbeat of [`beat_at`], if it said any.
pub(crate) fn said(rig: &Rig, host: &str) -> Option<Said> {
    SAID.with(|said| {
        said.borrow()
            .get(&(rig.dir.path().to_path_buf(), host.to_owned()))
            .cloned()
    })
}

/// Notes that `host` said `features` and `services` in its last heartbeat.
pub(crate) fn remember(rig: &Rig, host: &str, features: &[&str], services: &[ServiceBeat]) {
    SAID.with(|said| {
        said.borrow_mut().insert(
            (rig.dir.path().to_path_buf(), host.to_owned()),
            (
                features.iter().map(|name| (*name).to_owned()).collect(),
                services.to_vec(),
            ),
        );
    });
}

/// Sends the heartbeats a live host sends between its last heartbeat and `at`, one every
/// [`PERIOD`] seconds, by `send` at their times, so that no silence of the host ends a window the
/// test means to keep open. A host the coordinator has not heard sends none.
pub(crate) fn between(rig: &Rig, host: &str, at: u64, mut send: impl FnMut(u64)) {
    let seen = rig
        .coordinator
        .lock_fleet()
        .node(&id(host))
        .map(|node| node.seen.as_secs());
    let Some(seen) = seen else {
        return;
    };
    let mut next = seen + PERIOD;
    while next < at {
        send(next);
        next += PERIOD;
    }
}

/// Repeats the last heartbeat of `host` every [`PERIOD`] seconds until `at` ([`between`]): the
/// host says what it said last until the heartbeat at `at`. The orders sent to these are the
/// orders of the heartbeats of a host that is kept waiting; none is a test's answer.
fn settle(rig: &Rig, host: &str, at: u64) {
    let Some((features, services)) = said(rig, host) else {
        return;
    };
    let features: Vec<&str> = features.iter().map(String::as_str).collect();
    between(rig, host, at, |time| {
        beat_at(rig, time, host, &features, services.clone());
    });
}

/// The answer and the order for one heartbeat of `host` at `at` that announces `features`, after
/// a silence if the host was silent.
fn beat_at(
    rig: &Rig,
    at: u64,
    host: &str,
    features: &[&str],
    services: Vec<ServiceBeat>,
) -> (Answer, Option<Order>) {
    rig.at(at);
    remember(rig, host, features, &services);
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

/// The answer and the order for a heartbeat of `host` at `at` that announces `features`, the host
/// having repeated its last heartbeat every [`PERIOD`] seconds since it said it ([`settle`]).
fn tell(
    rig: &Rig,
    at: u64,
    host: &str,
    features: &[&str],
    services: Vec<ServiceBeat>,
) -> (Answer, Option<Order>) {
    settle(rig, host, at);
    beat_at(rig, at, host, features, services)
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

/// Whether `order` is the restart of `WEB`: a force of the running 2.0 under a restart's order id.
fn restarts_web(order: &Option<Order>) -> bool {
    matches!(order, Some(Order::Force { service, version: at, order_id, .. })
        if service == WEB && *at == version("2.0") && order_id.starts_with("readiness-restart-"))
}

/// Proves: a service that stays unhealthy with `status_non_2xx` is not ordered anything before
/// the manifest's window is over; at the window the reply carries the `force` of that service at
/// the version it runs, with the entry picked for it, the generation no halt has raised and the
/// order id `readiness-restart-<n>` of the audit line, `readiness_restart` by the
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
        Some(Order::Force {
            service: WEB.to_owned(),
            version: version("2.0"),
            digest: Digest::parse(&digest(7)).expect("a digest"),
            index_digest: None,
            halt_generation: 0,
            order_id: format!("readiness-restart-{}", first[0].seq),
            order_try: 1,
            target: Some(picked()),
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

/// Proves: a heartbeat in the coordinator's quiet start starts no window, whether or not it shows
/// the service unready: the unready beats of the quiet start are not counted, the window opens at
/// the first unready beat after it, and the restart comes a whole window later.
///
/// Catches: a restart decided from a fleet the coordinator is still hearing, or a window that
/// opens in the quiet start and is over a window later.
#[tokio::test]
async fn a_heartbeat_in_the_quiet_start_opens_no_window() {
    let mut rig = desired("restart-quiet", readiness(None)).await;
    restart(&mut rig, "");
    let first = tell(&rig, START, "d1", &restarting(), vec![runs(WEB, "2.0")]);
    assert_eq!(first.1, None);
    assert_eq!(unready_at(&rig, START + 10), None);
    // The first unready heartbeat after the quiet start opens the window.
    assert_eq!(unready_at(&rig, START + 40), None);
    assert_eq!(unready_at(&rig, START + 10 + AFTER), None);
    assert!(audited(&rig, "readiness_restart").is_empty());
    let order = unready_at(&rig, START + 40 + AFTER);
    assert!(restarts_web(&order), "{order:?}");
}

/// Proves: a host that was silent for 45 seconds or more and is heard unready again starts its
/// window at that heartbeat: no restart is ordered at it however long the window it opened
/// before, and the restart comes a whole window after it; a silence of 44 seconds keeps the
/// window.
///
/// Catches: a window held open over a host that went quiet or rebooted, whose service is starting
/// when it is heard again, restarted at once.
#[tokio::test]
async fn a_host_that_was_silent_starts_its_window_again() {
    let rig = desired("restart-silence", readiness(None)).await;
    assert_eq!(unready_at(&rig, START), None);
    let silent = beat_at(
        &rig,
        START + 2 * AFTER,
        "d1",
        &restarting(),
        vec![unready(Some("unreachable"))],
    );
    assert_eq!(silent.1, None);
    assert!(audited(&rig, "readiness_restart").is_empty());
    assert_eq!(unready_at(&rig, START + 3 * AFTER - 1), None);
    let order = unready_at(&rig, START + 3 * AFTER);
    assert!(restarts_web(&order), "{order:?}");

    let brief = desired("restart-brief-silence", readiness(None)).await;
    assert_eq!(unready_at(&brief, START), None);
    for at in [START + 44, START + 88] {
        let told = beat_at(
            &brief,
            at,
            "d1",
            &restarting(),
            vec![unready(Some("status_non_2xx"))],
        );
        assert_eq!(told.1, None);
    }
    let order = unready_at(&brief, START + AFTER);
    assert!(restarts_web(&order), "{order:?}");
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
        assert!(!matches!(order, Some(Order::Force { .. })), "{order:?}");
    }
}

/// Proves: a daemon that did not announce `forced-v1` is never ordered a restart, and nor is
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
            &without_force(),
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
    assert_eq!(unready_at(&rig, START + 2 * AFTER + PERIOD), None);
    assert_eq!(unready_at(&rig, START + 3 * AFTER + PERIOD - 1), None);
    assert!(restarts_web(&unready_at(&rig, START + 3 * AFTER + PERIOD)));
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
        let rig = &farm.world.rig;
        between(rig, "n1", at, |time| {
            rig.at(time);
            farm.order_on("n1", unready_package());
        });
        rig.at(at);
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
    // The window starts at the first heartbeat after the pause is lifted.
    assert_eq!(ask(START + 2 * AFTER + PERIOD), None);
    assert_eq!(ask(START + 3 * AFTER + PERIOD - 1), None);
    let order = ask(START + 3 * AFTER + PERIOD);
    assert!(
        matches!(&order, Some(Order::Force { service, .. }) if service == PACKAGE),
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

/// Proves: a host a standing halt names only as a later report of its own (`halt_seen`, the halt
/// raised by another host) is not restarted, and nor is a host an operator excluded from the
/// service, though each stays unready over three windows.
///
/// Catches: a restart of a host whose halt an operator is to look at because another host raised
/// the halt first, or of a host the coordinator does not count for the service.
#[tokio::test]
async fn a_host_a_halt_saw_or_an_excluded_host_is_not_restarted() {
    let rig = desired("restart-seen", readiness(None)).await;
    let halting: ServiceBeat = serde_json::from_value(json!({
        "name": WEB, "version": "2.0", "health": "unhealthy",
        "health_reason": "status_non_2xx",
        "last_update": {"target": "2.1", "outcome": "failed", "phase": "halt",
            "reason": "not_ready"}
    }))
    .expect("a service beat");
    assert_eq!(
        tell(&rig, START, "d1", &restarting(), vec![halting.clone()]).1,
        None
    );
    let first = tell(&rig, START + 1, "d3", &restarting(), vec![runs(WEB, "2.0")]);
    assert_eq!(first.1, None);
    for at in [START + 2, START + 2 + AFTER, START + 2 + 2 * AFTER] {
        assert_eq!(
            tell(&rig, at, "d3", &restarting(), vec![halting.clone()]).1,
            None
        );
    }
    let marks = rig.coordinator.ops().marks(WEB);
    assert_eq!(marks.halt.map(|halt| halt.node_id), Some("d1".to_owned()));
    assert!(marks.halt_seen.iter().any(|seen| seen.node_id == "d3"));

    let other = desired("restart-excluded", readiness(None)).await;
    other
        .coordinator
        .exclude(
            &operator(),
            proto::ExcludeRequest {
                service: WEB.to_owned(),
                node_id: "d1".to_owned(),
                reason: "a disk swap".to_owned(),
                abandon: false,
            },
        )
        .expect("excluded");
    for at in [START, START + AFTER, START + 2 * AFTER] {
        assert_eq!(unready_at(&other, at), None);
    }
    assert!(audited(&other, "readiness_restart").is_empty());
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
/// running 1.0 is ordered the update, and nothing is restarted however long the service is
/// unready (no release of 1.0 is kept, and the order outstanding keeps the rest back).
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
    settle(&rig, "d1", START + AFTER);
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
/// carry it (its daemon no longer announces `forced-v1`): it is not sent when the host announces
/// it again, and the window starts again from that heartbeat.
///
/// Catches: a queued restart kept for a host that cannot take it, which holds back every later
/// restart of the service there and is sent stale when the host comes back.
#[tokio::test]
async fn a_queued_restart_is_dropped_for_a_heartbeat_that_cannot_carry_it() {
    let rig = desired("restart-queued-dropped", readiness(None)).await;
    unready_at(&rig, START);
    settle(&rig, "d1", START + AFTER);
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
        &without_force(),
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

/// Proves: the restart is a force of the version the host runs, with the entry the pick finds
/// for it (the policy is read from that entry's manifest), and a host that runs a version the
/// coordinator keeps no release of (1.0, with 2.0 desired) is forced nothing, however long it is
/// unready: a restart is ordered only where an entry is picked.
///
/// Catches: a restart ordered of a version the coordinator cannot pick an entry of.
#[tokio::test]
async fn a_running_version_with_no_pick_is_not_restarted() {
    let rig = desired("restart-no-pick", readiness(None)).await;
    unready_at(&rig, START);
    let order = unready_at(&rig, START + AFTER);
    assert!(restarts_web(&order), "{order:?}");

    let mut old = unready(Some("status_non_2xx"));
    old.version = version("1.0");
    for at in [START + 2 * AFTER, START + 3 * AFTER, START + 4 * AFTER] {
        let order = tell(&rig, at, "d2", &restarting(), vec![old.clone()]).1;
        assert!(!matches!(order, Some(Order::Force { .. })), "{order:?}");
    }
    assert_eq!(audited(&rig, "readiness_restart").len(), 1);
}

/// Proves: a standing force of an operator that orders the host wins over the restart: the host
/// is sent the operator's `force-<n>` at every heartbeat in place of the restart, and no restart
/// is audited, though the service stays unready past its window.
///
/// Catches: a restart that goes in front of the operator's force, or is audited while the
/// operator's force orders the host.
#[tokio::test]
async fn a_standing_force_of_an_operator_wins_over_the_restart() {
    let rig = desired("restart-operator-force", readiness(None)).await;
    crate::marks_support::set(&rig, WEB, "3.0", 8).await;
    unready_at(&rig, START);
    rig.coordinator
        .force(
            &operator(),
            crate::marks_support::force_request(
                WEB,
                "3.0",
                crate::marks_support::hosts_target(&["d1"]),
                false,
            ),
        )
        .expect("forced");
    for at in [START + AFTER, START + 2 * AFTER] {
        let order = unready_at(&rig, at);
        assert!(
            matches!(&order, Some(Order::Force { order_id, version: at, .. })
                if order_id == "force-1" && *at == version("3.0")),
            "{order:?}"
        );
    }
    assert!(audited(&rig, "readiness_restart").is_empty());
}

/// Proves: the force of a restart carries the halt generation the coordinator has issued for the
/// service, never a higher one: after an operator's halt and `clear_halt` raised it, a restart is
/// ordered with that generation, and the restart does not raise it.
///
/// Catches: a restart that raises the generation, which would lift a hold a daemon has.
#[tokio::test]
async fn a_restart_carries_the_generation_issued_and_raises_none() {
    let rig = desired("restart-generation", readiness(None)).await;
    rig.coordinator
        .halt(
            &operator(),
            proto::HaltRequest {
                service: WEB.to_owned(),
                reason: "a bad disk".to_owned(),
            },
        )
        .expect("halted");
    let body = json!({"action": "clear_halt", "service": WEB, "reason": "fixed"});
    rig.coordinator
        .operate(Some(OPERATOR), body.to_string().as_bytes())
        .expect("cleared");
    let generation = rig.coordinator.ops().marks(WEB).halt_generation;
    assert!(generation >= 1);
    unready_at(&rig, START);
    let order = unready_at(&rig, START + AFTER);
    assert!(
        matches!(&order, Some(Order::Force { halt_generation, .. }) if *halt_generation == generation),
        "{order:?}"
    );
    assert_eq!(rig.coordinator.ops().marks(WEB).halt_generation, generation);
}
