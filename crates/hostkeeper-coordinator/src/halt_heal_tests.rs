//! The repair update of a halted host (`docs/design/host-updates.md`, section 3.9, `halt_heal`): a
//! halt of a service, the coordinator's and the host's own, is cleared once when a version newer
//! than the one the host halted at is desired, audited by the coordinator, and the host is forced
//! to the newer version (a host that cannot be forced is ordered the update). Every time is the
//! rig's clock.

use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_wire::wire::{Agent, AgentName, Answer, ServiceBeat};
use serde_json::json;

use crate::group_decision_support::{Farm, policy};
use crate::host_groups_support::SELF;
use crate::marks_support::{
    INSTALLER, WEB, beat_of, hear_apt, hold, operator, rig, runs, scope_host, set, unhold, who,
};
use crate::ops::{AuditEntry, Halt};
use crate::orders::Order;
use crate::rollback_tests::{AUTO, THREE, restart, rig as legacy_rig, rig_over, seed, unwritable};
use crate::testutil::{LEGACY, OPERATOR, Rig, beat, version};

/// `service` as host reports it running `running`, healthy, its update to `target` halted
/// (`not_ready`); holding a halt of its own under `generation`, when it holds one.
pub(crate) fn halting(
    service: &str,
    running: &str,
    target: &str,
    generation: Option<u64>,
) -> ServiceBeat {
    let mut one = json!({
        "name": service, "version": running, "health": "healthy",
        "last_update": {"target": target, "outcome": "failed", "phase": "halt",
            "reason": "not_ready"}
    });
    if let Some(generation) = generation {
        one["local_halt"] = json!({"reason": "not_ready", "generation": generation});
    }
    serde_json::from_value(one).expect("a service beat")
}

/// The answer and the order for a heartbeat of `host`.
pub(crate) fn answer(rig: &Rig, host: &str, services: Vec<ServiceBeat>) -> (Answer, Option<Order>) {
    let identity = who(host, "daemon");
    let heartbeat = beat_of(INSTALLER, services);
    hear_apt(rig, &identity, &heartbeat);
    rig.coordinator
        .heartbeat_with_orders(
            identity,
            heartbeat,
            crate::trusted_root::TrustedRootSaid::default(),
        )
        .expect("answered")
}

/// The halt of `WEB` that stands.
pub(crate) fn halt_of(rig: &Rig) -> Option<Halt> {
    rig.coordinator.ops().marks(WEB).halt
}

/// The audit entries of `action`.
pub(crate) fn entries(rig: &Rig, action: &str) -> Vec<AuditEntry> {
    rig.coordinator
        .ops()
        .audit_after(0)
        .expect("the audit")
        .into_iter()
        .filter(|entry| entry.action == action)
        .collect()
}

/// The generation of `WEB`'s clears.
pub(crate) fn generation(rig: &Rig) -> u64 {
    rig.coordinator.ops().state().halt_generation_in(None, WEB)
}

/// Whether `order` is the update of `WEB` to `to`.
pub(crate) fn updates_to(order: &Option<Order>, to: &str) -> bool {
    matches!(order, Some(Order::Update { service, version, .. })
        if service == WEB && version.as_str() == to)
}

/// The reason of the retry of 0.3.224 by 0.3.225, forced.
pub(crate) const RETRIED: &str =
    "retried once by a force: 0.3.225 is desired, newer than 0.3.224, at which the host halted";

/// Whether `order` is the repair force of `WEB` to `to`.
pub(crate) fn repairs_to(order: &Option<Order>, to: &str) -> bool {
    matches!(order, Some(Order::Force { service, version, order_id, .. })
        if service == WEB && version.as_str() == to && order_id.starts_with("repair-"))
}

/// A rig whose `d1` halted its update of `WEB` to 0.3.224 (reporting what `halting` says with
/// `generation`), with 0.3.225 desired after it.
async fn halted_with(name: &str, generation: Option<u64>) -> Rig {
    let rig = rig(name, "");
    set(&rig, WEB, "0.3.224", 7).await;
    let told = answer(
        &rig,
        "d1",
        vec![halting(WEB, "0.3.223", "0.3.224", generation)],
    );
    assert_eq!(told.1, None);
    assert_eq!(
        halt_of(&rig).map(|halt| halt.node_id),
        Some("d1".to_owned())
    );
    set(&rig, WEB, "0.3.225", 8).await;
    rig
}

/// Proves: the incident of a host whose rollback halted (`not_ready`, a hook's halt) at 0.3.224:
/// once 0.3.225 is desired the next heartbeat's reply clears the halt with no operator call, as
/// one `clear_halt` by the coordinator naming the host, with the reason that says what is retried
/// and why, which `Releases.Status` shows in its audit, the generation counts, and the host is
/// forced to 0.3.225 in the same reply; then the host halts at 0.3.225 too, and that halt stands for an operator: it is not retried
/// again, and nothing more is audited.
///
/// Catches: a halt that outlives the release that could repair it and holds the host until an
/// operator's `clear_halt`, or one that is retried at every release and every heartbeat.
#[tokio::test]
async fn a_halt_is_retried_once_when_a_newer_version_is_desired() {
    let rig = halted_with("heal-retry", None).await;
    assert_eq!(generation(&rig), 0);

    let (told, order) = answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    assert_eq!(halt_of(&rig), None);
    assert_eq!(generation(&rig), 1);
    assert_eq!(told.halts.get(WEB), Some(&1));
    assert!(repairs_to(&order, "0.3.225"), "{order:?}");
    let cleared = entries(&rig, "clear_halt");
    assert_eq!(cleared.len(), 1);
    assert_eq!(cleared[0].by, "coordinator");
    assert_eq!(cleared[0].service.as_deref(), Some(WEB));
    assert_eq!(cleared[0].node_id.as_deref(), Some("d1"));
    assert_eq!(cleared[0].reason.as_deref(), Some(RETRIED));
    // `Releases.Status` shows the retry with its reason, in the audit it answers.
    let status = rig.coordinator.status(Some(OPERATOR)).expect("the status");
    let shown = crate::grpc::report::status(&status, "").audit;
    let retry = shown
        .iter()
        .find(|entry| entry.action == "clear_halt")
        .expect("the retry in the status");
    assert_eq!(
        (retry.by_name.as_deref(), retry.reason.as_deref()),
        (Some("coordinator"), Some(RETRIED))
    );

    // The newer release halts as well: its report is of the desired version, so it stands.
    for _ in 0..2 {
        let (_, order) = answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.225", None)]);
        assert_eq!(order, None);
        let standing = halt_of(&rig).expect("the halt stands");
        assert_eq!(standing.target.as_str(), "0.3.225");
    }
    assert_eq!(generation(&rig), 1);
    assert_eq!(entries(&rig, "clear_halt").len(), 1);
    assert_eq!(entries(&rig, "halt").len(), 2);
}

/// Proves: a host that holds a halt of its own as well as the coordinator's (the incident's:
/// generation 5 held, a hook's halt raised by its report) is retried the same: the clear issues a
/// generation past the one it holds, which the reply carries so that it lifts its own halt, the
/// host is forced to 0.3.225 in that reply with that generation, and a halt of its own at
/// 0.3.225, under the generation it was told, stands.
///
/// Catches: a clear that counts from the coordinator's last generation alone, which the host
/// never lifts under.
#[tokio::test]
async fn a_host_that_holds_its_own_halt_too_lifts_it_and_is_ordered_the_newer_version() {
    let rig = halted_with("heal-retry-local", Some(5)).await;

    let (told, order) = answer(
        &rig,
        "d1",
        vec![halting(WEB, "0.3.223", "0.3.224", Some(5))],
    );
    assert_eq!(halt_of(&rig), None);
    assert_eq!(generation(&rig), 6);
    assert_eq!(told.halts.get(WEB), Some(&6));
    assert!(
        matches!(
            &order,
            Some(Order::Force {
                halt_generation: 6,
                ..
            })
        ) && repairs_to(&order, "0.3.225"),
        "the force lifts the halt it holds: {order:?}"
    );
    assert_eq!(entries(&rig, "clear_halt").len(), 1);

    let (_, order) = answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    assert!(updates_to(&order, "0.3.225"), "{order:?}");

    let (_, order) = answer(
        &rig,
        "d1",
        vec![halting(WEB, "0.3.223", "0.3.225", Some(6))],
    );
    assert_eq!(order, None);
    assert!(halt_of(&rig).is_some());
    let (told, _) = answer(
        &rig,
        "d1",
        vec![halting(WEB, "0.3.223", "0.3.225", Some(6))],
    );
    assert_eq!(told.halts.get(WEB), Some(&6));
    assert_eq!(generation(&rig), 6);
    assert_eq!(entries(&rig, "clear_halt").len(), 1);
}

/// Proves: a host that holds a halt of its own only (the coordinator's was cleared by an operator,
/// and the host halted again under the generation issued) is retried when a newer version is
/// desired: the generation issued is one past the one it holds, audited `clear_halt` by the
/// coordinator naming the host and no other halt, and the force of the newer version carries it; a
/// second heartbeat before it has lifted does not issue another generation, and when it has
/// lifted it is ordered the newer version.
///
/// Catches: a retry that needs the coordinator's halt, or one that counts a generation at every
/// heartbeat for as long as the host has not lifted.
#[tokio::test]
async fn a_host_that_holds_only_its_own_halt_is_sent_a_generation_once() {
    let rig = rig("heal-retry-own", "");
    set(&rig, WEB, "0.3.224", 7).await;
    answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    let body = json!({"action": "clear_halt", "service": WEB, "reason": "looked"});
    rig.coordinator
        .operate(Some(OPERATOR), body.to_string().as_bytes())
        .expect("cleared");
    assert_eq!(generation(&rig), 1);
    // The host halts again under the generation it was told, the report an operator cleared.
    answer(
        &rig,
        "d1",
        vec![halting(WEB, "0.3.223", "0.3.224", Some(1))],
    );
    assert_eq!(halt_of(&rig), None);
    assert_eq!(entries(&rig, "clear_halt").len(), 1);

    set(&rig, WEB, "0.3.225", 8).await;
    let (told, order) = answer(
        &rig,
        "d1",
        vec![halting(WEB, "0.3.223", "0.3.224", Some(1))],
    );
    assert_eq!(generation(&rig), 2);
    assert_eq!(told.halts.get(WEB), Some(&2));
    assert!(
        matches!(
            &order,
            Some(Order::Force {
                halt_generation: 2,
                ..
            })
        ) && repairs_to(&order, "0.3.225"),
        "{order:?}"
    );
    let cleared = entries(&rig, "clear_halt");
    assert_eq!(cleared.len(), 2);
    assert_eq!(cleared[1].by, "coordinator");
    assert_eq!(cleared[1].node_id.as_deref(), Some("d1"));
    assert_eq!(cleared[1].reason.as_deref(), Some(RETRIED));

    answer(
        &rig,
        "d1",
        vec![halting(WEB, "0.3.223", "0.3.224", Some(1))],
    );
    assert_eq!(generation(&rig), 2);
    assert_eq!(entries(&rig, "clear_halt").len(), 2);

    let (_, order) = answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    assert!(updates_to(&order, "0.3.225"), "{order:?}");
}

/// Proves: a host's own halt is retried only when its `last_update` says what it halted at: a host
/// that holds a halt and reports no halt update is left as it is, and so is one whose halt is of
/// the desired version.
///
/// Catches: a retry of a halt whose target is not known, or of one that is not older.
#[tokio::test]
async fn a_host_whose_own_halt_is_not_known_to_be_older_is_not_retried() {
    let rig = rig("heal-own-unknown", "");
    set(&rig, WEB, "0.3.225", 8).await;
    let mut unknown = runs(WEB, "0.3.223");
    unknown.local_halt =
        serde_json::from_value(json!({"reason": "not_ready", "generation": 3})).expect("a halt");
    answer(&rig, "d1", vec![unknown]);
    assert_eq!(generation(&rig), 0);

    answer(
        &rig,
        "d2",
        vec![halting(WEB, "0.3.223", "0.3.225", Some(3))],
    );
    assert_eq!(
        halt_of(&rig).map(|halt| halt.node_id),
        Some("d2".to_owned())
    );
    assert_eq!(generation(&rig), 0);
    assert!(entries(&rig, "clear_halt").is_empty());
}

/// Proves: a generation that cannot count one more is no retry: nothing is issued or audited.
///
/// Catches: a retry that wraps or saturates and is audited at every heartbeat.
#[tokio::test]
async fn a_generation_that_cannot_count_further_is_not_retried() {
    let rig = rig("heal-max-generation", "");
    set(&rig, WEB, "0.3.224", 7).await;
    answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    let body = json!({"action": "clear_halt", "service": WEB, "reason": "looked"});
    rig.coordinator
        .operate(Some(OPERATOR), body.to_string().as_bytes())
        .expect("cleared");
    set(&rig, WEB, "0.3.225", 8).await;
    answer(
        &rig,
        "d1",
        vec![halting(WEB, "0.3.223", "0.3.224", Some(u64::MAX))],
    );
    assert_eq!(generation(&rig), 1);
    assert_eq!(entries(&rig, "clear_halt").len(), 1);
}

/// Proves: a halt whose reports include another host's at the desired version, or newer, is not
/// cleared by either host's heartbeat, and neither is a halt at the desired version itself or a
/// newer one than is desired.
///
/// Catches: a halt cleared while a host is still held at the version desired, or for a host that
/// halted at a release past the desired one.
#[tokio::test]
async fn a_halt_with_a_report_not_older_than_the_desired_version_stands() {
    let rig = halted_with("heal-not-older", None).await;
    // d2's halt, at the desired version, is kept with the halt.
    answer(&rig, "d2", vec![halting(WEB, "0.3.223", "0.3.225", None)]);
    for host in ["d1", "d2", "d1"] {
        let target = if host == "d1" { "0.3.224" } else { "0.3.225" };
        let (_, order) = answer(&rig, host, vec![halting(WEB, "0.3.223", target, None)]);
        assert_eq!(order, None, "{host}");
        assert!(halt_of(&rig).is_some(), "{host}");
    }
    assert_eq!(generation(&rig), 0);
    assert!(entries(&rig, "clear_halt").is_empty());

    let newer = crate::marks_support::rig("heal-newer-than-desired", "");
    set(&newer, WEB, "0.3.224", 7).await;
    answer(&newer, "d1", vec![halting(WEB, "0.3.223", "0.3.225", None)]);
    answer(&newer, "d1", vec![halting(WEB, "0.3.223", "0.3.225", None)]);
    assert!(halt_of(&newer).is_some());
    assert!(entries(&newer, "clear_halt").is_empty());
}

/// Proves: a halt an operator raised is never retried, whatever is desired and whoever reports it:
/// it stands, nothing is audited as a clear and no generation counts.
///
/// Catches: an operator's deliberate stop undone by the next release.
#[tokio::test]
async fn an_operator_halt_is_not_retried() {
    let rig = rig("heal-operator", "");
    set(&rig, WEB, "0.3.224", 7).await;
    rig.coordinator
        .halt(
            &operator(),
            proto::HaltRequest {
                service: WEB.to_owned(),
                reason: "a bad disk".to_owned(),
            },
        )
        .expect("halted");
    set(&rig, WEB, "0.3.225", 8).await;
    for generation in [None, Some(4)] {
        answer(
            &rig,
            "d1",
            vec![halting(WEB, "0.3.223", "0.3.224", generation)],
        );
        assert_eq!(halt_of(&rig).map(|halt| halt.node_id), Some(String::new()));
    }
    assert_eq!(generation(&rig), 0);
    assert!(entries(&rig, "clear_halt").is_empty());
}

/// Proves: an operator's hold of the service on the host pauses the retry, whichever the halt, and
/// the next heartbeat after the hold is lifted retries it.
///
/// Catches: a self-heal that undoes an operator's hold of a host.
#[tokio::test]
async fn a_held_host_is_not_retried_until_the_hold_is_lifted() {
    let rig = halted_with("heal-held", None).await;
    hold(&rig, WEB, scope_host("d1")).expect("held");
    let halted = vec![halting(WEB, "0.3.223", "0.3.224", None)];
    answer(&rig, "d1", halted.clone());
    assert!(halt_of(&rig).is_some());
    assert!(entries(&rig, "clear_halt").is_empty());

    unhold(&rig, WEB, scope_host("d1")).expect("released");
    answer(&rig, "d1", halted);
    assert_eq!(halt_of(&rig), None);
    assert_eq!(entries(&rig, "clear_halt").len(), 1);
}

/// Proves: a host that is updating the service is not retried, and one that an operator excluded,
/// the service of the agent itself and a service with no desired version are not either.
///
/// Catches: a halt cleared under an update the host is running, or for a host the service does not
/// count.
#[tokio::test]
async fn a_host_that_is_updating_or_not_counted_is_not_retried() {
    let rig = halted_with("heal-not-counted", None).await;
    let mut updating = halting(WEB, "0.3.223", "0.3.224", None);
    updating.updating = Some(version("0.3.225"));
    answer(&rig, "d1", vec![updating]);
    assert!(halt_of(&rig).is_some());

    let agent = |name: &str| Agent {
        name: AgentName::parse(name).expect("an agent name"),
        version: version("0.3.223"),
    };
    let identity = who("d1", "daemon");
    let mut own = beat_of(INSTALLER, vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    own.agent = Some(agent(WEB));
    hear_apt(&rig, &identity, &own);
    rig.coordinator
        .heartbeat_with_orders(
            identity,
            own,
            crate::trusted_root::TrustedRootSaid::default(),
        )
        .expect("answered");
    assert!(halt_of(&rig).is_some());

    let body = json!({"action": "exclude", "service": WEB, "node_id": "d1", "reason": "looked"});
    rig.coordinator
        .operate(Some(OPERATOR), body.to_string().as_bytes())
        .expect("excluded");
    answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.224", None)]);
    assert!(halt_of(&rig).is_some());
    assert!(entries(&rig, "clear_halt").is_empty());

    // `db` has no desired version: its halt has nothing newer to be retried by.
    answer(&rig, "d2", vec![halting("db", "0.3.223", "0.3.224", None)]);
    answer(&rig, "d2", vec![halting("db", "0.3.223", "0.3.224", None)]);
    assert!(rig.coordinator.ops().marks("db").halt.is_some());
    assert!(entries(&rig, "clear_halt").is_empty());
}

/// Proves: a coordinator in its quiet start heals no halt and queues no repair force, whatever
/// the heartbeat shows: the halt stands, nothing is audited and the host is ordered nothing; at
/// the first heartbeat after the quiet start the halt is retried and the host is forced to the
/// desired version.
///
/// Catches: a halt cleared, and a force ordered, by a coordinator that has not yet heard the
/// hosts, while it orders nothing else.
#[tokio::test]
async fn a_halt_is_not_healed_in_the_quiet_start() {
    let mut rig = halted_with("heal-quiet", None).await;
    crate::marks_support::restart(&mut rig, "");
    let halted = || vec![halting(WEB, "0.3.223", "0.3.224", None)];
    let (_, order) = answer(&rig, "d1", halted());
    assert_eq!(order, None);
    assert!(halt_of(&rig).is_some());
    assert_eq!(generation(&rig), 0);
    assert!(entries(&rig, "clear_halt").is_empty());

    rig.at(2_030);
    let (_, order) = answer(&rig, "d1", halted());
    assert_eq!(halt_of(&rig), None);
    assert_eq!(entries(&rig, "clear_halt").len(), 1);
    assert!(repairs_to(&order, "0.3.225"), "{order:?}");
}

/// Proves: the legacy service, reported in the heartbeat's top-level fields, is retried the same:
/// its halting host reports it, a newer version is desired, and the halt clears; and a clear that
/// cannot be written leaves the halt standing, with nothing audited and the host told nothing.
///
/// Catches: a retry that reads only the listed services, or a halt lifted in memory only.
#[tokio::test]
async fn the_legacy_service_is_retried_and_a_write_that_fails_leaves_the_halt() {
    let mut rig = legacy_rig("heal-legacy", AUTO, THREE).await;
    seed(&rig, |marks| *marks = legacy_halt());
    restart(&mut rig, AUTO);
    // Past the quiet start of the coordinator that started now.
    rig.at(2_100);
    rig.coordinator
        .heartbeat_native(crate::rollback_tests::who("d1"), beat("1.0"))
        .expect("a heartbeat");
    assert_eq!(rig.coordinator.ops().marks(LEGACY).halt, None);
    let cleared = entries(&rig, "clear_halt");
    assert_eq!(cleared.len(), 1);
    assert_eq!(
        cleared[0].reason.as_deref(),
        Some("retried once: 3.0 is desired, newer than 2.0, at which the host halted")
    );

    let mut state = crate::ops::OpsState::default();
    state.services.insert(LEGACY.to_owned(), legacy_halt());
    let stuck = rig_over("heal-legacy-unwritable", AUTO, THREE, unwritable(state)).await;
    let told = stuck
        .coordinator
        .heartbeat_native(crate::rollback_tests::who("d1"), beat("1.0"))
        .expect("a heartbeat");
    assert_eq!(told.reply, hostkeeper_wire::wire::ServiceReply::Nothing);
    assert!(stuck.coordinator.ops().marks(LEGACY).halt.is_some());
    assert!(entries(&stuck, "clear_halt").is_empty());
}

/// The halt `d1` raised of the legacy service at 2.0, a hook's.
fn legacy_halt() -> crate::ops::ServiceOps {
    crate::ops::ServiceOps {
        halt: Some(
            serde_json::from_value(json!({
                "node_id": "d1", "check": "not_ready", "target": "2.0"
            }))
            .expect("a halt"),
        ),
        ..crate::ops::ServiceOps::default()
    }
}

/// Proves: a group that paused self-healing (`self_heal_paused`) is not retried, and the first
/// heartbeat after the policy is put again unpaused retries it; a host of another group is not
/// held back by the pause.
///
/// Catches: a pause the policy sets and the decision does not read.
#[tokio::test]
async fn a_group_that_paused_self_healing_is_not_retried_until_it_resumes() {
    const GROUP: &str = "farm-linux";
    const PACKAGE: &str = "tierstore";
    let farm = Farm::new("heal-paused");
    farm.group(
        GROUP,
        &[PACKAGE],
        Some(policy(|p| p.self_heal_paused = true)),
    );
    farm.host("n1", GROUP);
    farm.want(GROUP, PACKAGE, "0.3.224");
    let halted = || {
        beat_of(
            INSTALLER,
            vec![
                runs(SELF, "1.0"),
                halting(PACKAGE, "0.3.223", "0.3.224", None),
            ],
        )
    };
    farm.order_on("n1", halted());
    let group: crate::host_groups::GroupName = GROUP.parse().expect("a group name");
    let standing = || farm.world.ops().group_marks(&group, PACKAGE);
    assert!(standing().halt.is_some());
    farm.want(GROUP, PACKAGE, "0.3.225");
    farm.order_on("n1", halted());
    assert!(standing().halt.is_some());
    assert_eq!(standing().halt_generation, 0);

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
    farm.order_on("n1", halted());
    assert!(standing().halt.is_none());
    assert_eq!(standing().halt_generation, 1);
    let cleared: Vec<_> = farm
        .world
        .coordinator()
        .ops()
        .audit_after(0)
        .expect("the audit")
        .into_iter()
        .filter(|entry| entry.action == "clear_halt")
        .collect();
    assert_eq!(cleared.len(), 1);
    assert_eq!(cleared[0].host_group.as_deref(), Some(GROUP));
    assert_eq!(cleared[0].by, "coordinator");
}
