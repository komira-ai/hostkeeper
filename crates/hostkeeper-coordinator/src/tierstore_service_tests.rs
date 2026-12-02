//! tierstore as a service of the coordinator: its recorded definition, and what a coordinator
//! that runs it does. Every time is explicit; the hosts are six of the storage role and one
//! daemon, each beating every fifteen seconds.

use std::collections::BTreeSet;

use hostkeeper_wire::RoleName;
use hostkeeper_wire::wire::{
    Class, Heartbeat, Outcome, Phase, ServiceBeat, ServiceReply, UpdateResult,
};
use serde_json::{Value, json};

use crate::canary::Canary;
use crate::identity::Identity;
use crate::membership::{RawSelector, Selector};
use crate::ops::ServiceOps;
use crate::reconcile::{FailThreshold, Rollback};
use crate::services::{Services, VersionScheme};
use crate::testutil::{OPERATOR, Rig, TIERSTORE_ENTRY, beat, id, role, version};

/// The recorded rollout file: kbf's entry, then tierstore's.
const ROLLOUT_FILE: &str = include_str!("../tests/fixtures/recorded/services.toml");
const KBF_ENTRY: &str = include_str!("../tests/fixtures/recorded/kbf.services.toml");

const STORAGE: [&str; 6] = ["s1", "s2", "s3", "s4", "s5", "s6"];
const ONE: &str = r#"{"service":"tierstore","version":"1.0"}"#;
const TWO: &str = r#"{"service":"tierstore","version":"2.0"}"#;

fn def() -> crate::services::ServiceDef {
    Services::parse(TIERSTORE_ENTRY)
        .expect("the recorded definition parses")
        .get("tierstore")
        .expect("it defines tierstore")
        .clone()
}

/// The recorded entry is a definition of tierstore that the rollout file parser accepts and
/// that says each of the values the rollout rests on: the storage role, a canary of one, a
/// bake of three beats, automatic rollback at the default threshold, and a host that never
/// registered is not ordered. A change to the recorded data shows here.
#[test]
fn the_recorded_definition_says_what_the_rollout_rests_on() {
    let def = def();
    assert_eq!(def.name, "tierstore");
    assert_eq!(def.version_scheme, VersionScheme::Semver);
    assert_eq!(def.roles, BTreeSet::from(["storage".to_owned()]));
    let raw: RawSelector = toml::from_str("roles = [\"storage\"]").expect("a selector");
    let selector = Selector::new(raw, &BTreeSet::from(["storage".to_owned()])).expect("valid");
    assert_eq!(def.selector, Some(selector));
    assert_eq!(def.bake_beats, 3);
    assert_eq!(def.canary, Some(Canary { count: 1 }));
    assert_eq!(def.rollback, Rollback::Automatic);
    assert_eq!(
        def.rollback_after_failed,
        FailThreshold {
            percent: 25,
            min_hosts: 2
        }
    );
}

/// The definition is a rollout-file entry that may follow kbf's: alone it defines tierstore
/// and nothing else, after kbf's own entry it defines both, and the recorded file of the two
/// is exactly that.
#[test]
fn the_definition_follows_kbf_in_one_rollout_file() {
    let alone = Services::parse(TIERSTORE_ENTRY).expect("alone");
    assert_eq!(alone.names().collect::<Vec<_>>(), ["tierstore"]);
    let joined = format!("{KBF_ENTRY}\n{TIERSTORE_ENTRY}");
    let both = Services::parse(&joined).expect("after kbf's own entry");
    assert_eq!(both.names().collect::<Vec<_>>(), ["kbf", "tierstore"]);
    assert_eq!(both.get("tierstore"), alone.get("tierstore"));
    assert_eq!(Services::parse(ROLLOUT_FILE).expect("recorded file"), both);
}

// ---- a coordinator that runs it ----------------------------------------------------------

/// A rig whose coordinator runs the recorded definitions and whose CI token may set kbf and
/// tierstore.
fn rig(test: &str) -> Rig {
    let mut rig = Rig::new(test);
    let list = format!(
        "{}services = [\"kbf\", \"tierstore\"]\n",
        hostkeeper_oidc::testkit::config_text(hostkeeper_oidc::testkit::STATIC_ISSUER)
    );
    rig.coordinator = Rig::start_with_allow_list(&rig.dir, &rig.clock, &list)
        .with_services(Services::parse(ROLLOUT_FILE).expect("the definitions"));
    rig
}

fn who(host: &str, role: RoleName) -> Identity {
    Identity {
        host_id: id(host),
        role,
    }
}

/// The heartbeat of a v2 agent whose only service is tierstore at `running`, updating to
/// `updating`, with `last` as its last update.
fn beat_of(running: &str, updating: Option<&str>, last: Option<UpdateResult>) -> Heartbeat {
    let mut b = beat("1.0");
    b.agent_features = vec!["heartbeat-v2".to_owned()];
    let mut service: ServiceBeat = serde_json::from_value(json!({
        "name": "tierstore", "version": running, "health": "healthy", "updating": updating
    }))
    .expect("a service beat");
    service.last_update = last;
    b.services = Some(vec![service]);
    b
}

fn failed(target: &str) -> UpdateResult {
    UpdateResult {
        target: version(target),
        outcome: Outcome::Failed,
        phase: Some(Phase::AfterCommit),
        class: Some(Class::Release),
        reason: None,
        order_id: None,
        order_try: None,
        detail: None,
        log_tail: Vec::new(),
    }
}

/// One round at `at`: every storage host then the daemon beats, in node order. `shown` says
/// what a storage host reports as (running, updating, last); the others run `1.0`. The
/// answer is the hosts that were ordered, and what the daemon was told.
fn round(
    rig: &Rig,
    at: u64,
    shown: &[(&str, &str, Option<&str>, Option<UpdateResult>)],
) -> (Vec<String>, ServiceReply) {
    round_without(rig, at, shown, &[])
}

/// [`round`], with the storage hosts in `silent` not beating.
fn round_without(
    rig: &Rig,
    at: u64,
    shown: &[(&str, &str, Option<&str>, Option<UpdateResult>)],
    silent: &[&str],
) -> (Vec<String>, ServiceReply) {
    rig.at(at);
    let mut ordered = Vec::new();
    for host in STORAGE.into_iter().filter(|h| !silent.contains(h)) {
        let (running, updating, last) = shown
            .iter()
            .find(|(h, ..)| *h == host)
            .map_or(("1.0", None, None), |(_, r, u, l)| (*r, *u, l.clone()));
        let reply = rig
            .coordinator
            .heartbeat_native(who(host, role("storage")), beat_of(running, updating, last))
            .expect("answered")
            .reply;
        if let ServiceReply::Update { service, version } = reply {
            assert_eq!(service.as_deref(), Some("tierstore"));
            assert_eq!(version, crate::testutil::version("2.0"));
            ordered.push(host.to_owned());
        }
    }
    let daemon = rig
        .coordinator
        .heartbeat_native(who("d1", role("daemon")), beat_of("1.0", None, None))
        .expect("answered")
        .reply;
    (ordered, daemon)
}

fn at_two(host: &str) -> (&str, &str, Option<&str>, Option<UpdateResult>) {
    (host, "2.0", None, None)
}

fn going(host: &str) -> (&str, &str, Option<&str>, Option<UpdateResult>) {
    (host, "1.0", Some("2.0"), None)
}

/// A coordinator that runs the recorded definition orders tierstore to the storage hosts and
/// to them only; one host first (the canary), and no other until the canary has beaten
/// healthy three times at the new version; then, in the stage of three hosts, one storage host
/// at a time (the role's `max_updating` is 1), the next as soon as the last has come up; and
/// the stage of six only after all three of the stage have baked. A daemon that announces
/// tierstore is never ordered it, and the convergence counts the storage role alone.
#[tokio::test]
async fn a_canary_goes_first_then_a_stage_updates_storage_hosts_one_at_a_time() {
    let rig = rig("ts-roll");
    rig.set(TWO).await;
    // The first round already orders the canary, s1; the assertions below follow it.
    let _ = round(&rig, 2_000, &[]);

    let (ordered, daemon) = round(&rig, 2_015, &[]);
    assert_eq!(ordered, ["s1"], "the canary alone");
    assert_eq!(daemon, ServiceReply::Nothing);

    let (ordered, _) = round(&rig, 2_030, &[going("s1")]);
    assert_eq!(ordered, Vec::<String>::new(), "the canary is updating");

    for (beats, at) in [(1, 2_045), (2, 2_060)] {
        let (ordered, _) = round(&rig, at, &[at_two("s1")]);
        assert_eq!(
            ordered,
            Vec::<String>::new(),
            "the canary has baked {beats}"
        );
    }
    let (ordered, daemon) = round(&rig, 2_075, &[at_two("s1")]);
    assert_eq!(
        ordered,
        ["s2"],
        "the canary baked three beats; the second stage orders one host at a time"
    );
    assert_eq!(daemon, ServiceReply::Nothing);

    let (ordered, _) = round(&rig, 2_090, &[at_two("s1"), going("s2")]);
    assert_eq!(ordered, Vec::<String>::new(), "one at a time");
    let (ordered, _) = round(&rig, 2_105, &[at_two("s1"), at_two("s2")]);
    assert_eq!(ordered, ["s3"], "s2 is up, and the stage has a place left");
    let (ordered, _) = round(&rig, 2_120, &[at_two("s1"), at_two("s2"), going("s3")]);
    assert_eq!(ordered, Vec::<String>::new(), "the stage is full");
    for at in [2_135, 2_150] {
        let (ordered, _) = round(&rig, at, &[at_two("s1"), at_two("s2"), at_two("s3")]);
        assert_eq!(ordered, Vec::<String>::new(), "s3 is baking");
    }
    let (ordered, _) = round(&rig, 2_165, &[at_two("s1"), at_two("s2"), at_two("s3")]);
    assert_eq!(
        ordered,
        ["s4"],
        "the stage has baked; the last stage starts"
    );

    let status = rig.coordinator.status(Some(OPERATOR)).expect("status");
    let convergence =
        serde_json::to_value(&status.per_service["tierstore"].convergence).expect("json");
    let roles: Vec<&Value> = convergence["roles"]
        .as_array()
        .expect("roles")
        .iter()
        .collect();
    assert_eq!(roles.len(), 1);
    assert_eq!(roles[0]["role"], "storage");
}

/// One storage host of six that does not beat (drained, or out for a measurement) does not
/// hold the roll: the canary goes on the five that do.
#[tokio::test]
async fn one_storage_host_out_does_not_hold_the_roll() {
    let rig = rig("ts-one-out");
    rig.set(TWO).await;
    let _ = round_without(&rig, 2_000, &[], &["s6"]);

    let (ordered, daemon) = round_without(&rig, 2_015, &[], &["s6"]);
    assert_eq!(ordered, ["s1"], "the canary goes with s6 out");
    assert_eq!(daemon, ServiceReply::Nothing);
}

/// Two of six storage hosts failing a release after the commit roll tierstore back by
/// itself, to the version recorded as last good; one failure alone does not. The failed
/// version is marked bad, and desired and the marks are on disk. The failures come after the
/// canary has baked at the new version: a canary's failure meets the threshold alone
/// (`state_safety_rollout_tests`).
#[tokio::test]
async fn two_failed_hosts_of_six_roll_tierstore_back_and_one_does_not() {
    let rig = rig("ts-rollback");
    rig.set(ONE).await;
    // Converged needs every host to have baked: three healthy beats at the version.
    for at in [2_000, 2_015, 2_030, 2_045] {
        let _ = round(&rig, at, &[]);
    }
    let marks = |rig: &Rig| -> ServiceOps {
        rig.coordinator
            .status(Some(OPERATOR))
            .expect("status")
            .ops
            .services
            .get("tierstore")
            .cloned()
            .unwrap_or_default()
    };
    let wanted = |rig: &Rig| {
        rig.coordinator
            .status(Some(OPERATOR))
            .expect("status")
            .services["tierstore"]
            .version
            .clone()
    };
    assert_eq!(marks(&rig).last_good, Some(version("1.0")));

    rig.set(TWO).await;
    for at in [2_060, 2_075, 2_090] {
        let _ = round(&rig, at, &[at_two("s1")]);
    }
    let bad = |host: &'static str| (host, "1.0", None, Some(failed("2.0")));
    let _ = round(&rig, 2_105, &[at_two("s1"), bad("s2")]);
    assert_eq!(wanted(&rig), version("2.0"), "one failed host of six");
    assert!(marks(&rig).bad.is_empty());

    let _ = round(&rig, 2_120, &[at_two("s1"), bad("s2"), bad("s3")]);
    assert_eq!(wanted(&rig), version("1.0"), "two failed hosts of six");
    assert_eq!(marks(&rig).bad, vec![version("2.0")]);
    let on_disk =
        crate::ops::OpsStore::open(&rig.dir.path().join("desired.json.ops")).expect("the ops file");
    assert_eq!(
        on_disk.marks("tierstore").bad,
        vec![version("2.0")],
        "the mark is on disk"
    );
}
