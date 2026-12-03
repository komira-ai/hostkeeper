//! The features of a reply over HTTP: only to an agent that announced `agent_features`, and
//! never to one whose strict reader would refuse them. The JSON route carries no order, so a
//! reply over it is `nothing`; the replies that order an update are those of a transport that
//! carries typed orders ([`typed_text`]).

use super::*;

use hostkeeper_wire::wire::{ORDER_FEATURE, Reply, ServiceReply};

use crate::grpc::GRPC_FEATURE;
use crate::service::FEATURES;
use crate::testutil::version;

const SERVICES_TEXT: &str = "[[service]]\nname = \"other\"\nroles = [\"daemon\"]\n";

/// The reply structs of the updaters before `features`, frozen with their strict reads.
mod frozen {
    use serde::Deserialize;

    #[derive(Debug, Deserialize)]
    #[serde(deny_unknown_fields)]
    #[allow(dead_code, reason = "the fields are read by serde only")]
    pub struct Reply {
        pub reply: String,
        pub version: Option<String>,
    }

    #[derive(Debug, Deserialize)]
    #[serde(deny_unknown_fields)]
    #[allow(dead_code, reason = "the fields are read by serde only")]
    pub struct ServiceReply {
        pub reply: String,
        pub service: Option<String>,
        pub version: Option<String>,
    }
}

/// A heartbeat of a host running kbf `running`, with `extra` after its fields.
fn beat(running: &str, extra: &str) -> String {
    format!(r#"{{"platform":"linux-x86_64","version":"{running}","health":"healthy"{extra}}}"#)
}

const OTHER: &str = r#","services":[{"name":"other","version":"1.0","health":"healthy"}]"#;

/// A rig past the quiet start that advertises `advertised`, with kbf and `other` both
/// desired at 2.0 / 3.0.
async fn rig(name: &str, advertised: &[&str]) -> Rig {
    let mut rig = Rig::new(name);
    let list = format!(
        "{}services = [\"kbf\", \"other\"]\n",
        hostkeeper_oidc::testkit::config_text(hostkeeper_oidc::testkit::STATIC_ISSUER)
    );
    rig.coordinator = Rig::start_with_allow_list(&rig.dir, &rig.clock, &list)
        .with_services(crate::testutil::with_kbf(SERVICES_TEXT))
        .with_features(advertised);
    for body in [
        r#"{"version":"2.0","min_up":{"storage":1,"frontend":1}}"#,
        r#"{"service":"other","version":"3.0","min_up":{"storage":0,"frontend":0}}"#,
    ] {
        rig.set(body).await;
    }
    rig.at(2_000);
    rig
}

/// The reply the heartbeat `body` of `host` is answered with over a transport that carries typed
/// orders, as the JSON the route would answer, by a coordinator that lists `apt` for a daemon that
/// announces `target-v1`.
async fn typed_text(rig: &Rig, host: &str, role: &str, body: &str) -> String {
    let beat: hostkeeper_wire::wire::Heartbeat = serde_json::from_str(body).expect("a heartbeat");
    let (answer, _) = rig
        .coordinator
        .heartbeat_with_orders_native(
            crate::marks_support::who(host, role),
            beat,
            crate::trusted_root::TrustedRootSaid::default(),
        )
        .expect("answered");
    serde_json::to_string(&answer).expect("JSON")
}

async fn beat_text(rig: &Rig, host: &str, role: &str, body: &str) -> String {
    let (code, bytes) = raw(
        rig,
        Surface::Heartbeat,
        &updater(host, role),
        request("POST", HEARTBEAT_PATH, None, body),
    )
    .await;
    assert_eq!(code, 200);
    String::from_utf8(bytes).expect("text")
}

/// Catches: `features` sent to an agent that never asked, even by a coordinator that
/// advertises some: the bytes to an agent without `agent_features` are the reply alone, for
/// nothing, a kbf order and a service order, and each frozen strict reader of the old agents
/// parses them.
#[tokio::test]
async fn an_agent_that_announced_nothing_gets_the_reply_alone() {
    let rig = rig("http-features-none", &["deferred-v1"]).await;
    let nothing = beat_text(&rig, "d1", "daemon", &beat("2.0", "")).await;
    assert_eq!(nothing, r#"{"reply":"nothing"}"#);
    // The JSON route carries no order: a host behind is answered `nothing` too.
    let behind = beat_text(&rig, "d2", "daemon", &beat("1.0", "")).await;
    assert_eq!(behind, r#"{"reply":"nothing"}"#);
    // The updates a transport that carries typed orders answers, in the bytes they always had.
    let kbf_order = serde_json::to_string(&Reply::Update {
        version: version("2.0"),
    })
    .expect("JSON");
    assert_eq!(kbf_order, r#"{"reply":"update","version":"2.0"}"#);
    let service_order = serde_json::to_string(&ServiceReply::Update {
        service: Some("other".to_owned()),
        version: version("3.0"),
    })
    .expect("JSON");
    assert_eq!(
        service_order,
        r#"{"reply":"update","service":"other","version":"3.0"}"#
    );
    for text in [&nothing, &kbf_order] {
        serde_json::from_str::<frozen::Reply>(text).expect("the v0.0.18 reader");
    }
    for text in [&nothing, &kbf_order, &service_order] {
        serde_json::from_str::<frozen::ServiceReply>(text).expect("the services reader");
    }
}

/// Catches: an announcement ignored, or the coordinator echoing what it does not support:
/// an agent that announced is answered with `features`, the ones it announced that the
/// coordinator advertises, in the coordinator's order, and no other.
#[tokio::test]
async fn an_agent_that_announced_features_gets_the_supported_subset() {
    let rig = rig("http-features-subset", &["deferred-v1", "halt-v1"]).await;
    let both = beat(
        "2.0",
        r#","agent_features":["halt-v1","unknown-v9","deferred-v1"]"#,
    );
    assert_eq!(
        beat_text(&rig, "d1", "daemon", &both).await,
        r#"{"reply":"nothing","features":["deferred-v1","halt-v1"]}"#
    );
    let unknown = beat("2.0", r#","agent_features":["unknown-v9"]"#);
    assert_eq!(
        beat_text(&rig, "d1", "daemon", &unknown).await,
        r#"{"reply":"nothing","features":[]}"#
    );
    let behind = beat("1.0", r#","agent_features":["halt-v1"]"#);
    assert_eq!(
        beat_text(&rig, "d2", "daemon", &behind).await,
        r#"{"reply":"nothing","features":["halt-v1"]}"#
    );
}

/// Proves: `maintenance-v1` is advertised, so an agent that announces it with another name is
/// answered both, in the coordinator's order.
///
/// Catches: a feature that is read and kept but not advertised, which no daemon would announce.
#[tokio::test]
async fn maintenance_v1_is_advertised() {
    assert!(FEATURES.contains(&crate::maintenance::FEATURE));
    let rig = rig("http-features-maintenance", FEATURES).await;
    let announcing = beat("2.0", r#","agent_features":["maintenance-v1","halt-v1"]"#);
    assert_eq!(
        beat_text(&rig, "d1", "daemon", &announcing).await,
        r#"{"reply":"nothing","features":["halt-v1","maintenance-v1"]}"#
    );
}

/// Catches: a coordinator that advertises nothing staying silent to a new agent: it answers
/// `features: []`, which tells the agent this coordinator knows the field and supports none.
#[tokio::test]
async fn a_coordinator_that_advertises_nothing_answers_an_announcing_agent_with_an_empty_list() {
    let rig = rig("http-features-empty", &[]).await;
    let announcing = beat("2.0", r#","agent_features":["deferred-v1","halt-v1"]"#);
    assert_eq!(
        beat_text(&rig, "d1", "daemon", &announcing).await,
        r#"{"reply":"nothing","features":[]}"#
    );
}

/// Catches: a bad announcement costing the host its heartbeat or being answered as a good one:
/// the heartbeat is still read, and the answer carries no `features` (a bad list is no
/// announcement). A list one name over the bound of 32 is bad; a list of seventeen, what a daemon
/// with every port and `ssh-v1` names, is read.
#[tokio::test]
async fn a_bad_announcement_is_dropped_and_the_host_is_answered_as_an_old_agent() {
    let rig = rig("http-features-bad", &["halt-v1"]).await;
    let names = |n: usize| {
        let list: Vec<String> = (0..n).map(|i| format!("f{i}")).collect();
        format!(r#","agent_features":{}"#, serde_json::json!(list))
    };
    let seventeen = names(17).replacen("\"f0\"", "\"halt-v1\"", 1);
    assert_eq!(
        beat_text(&rig, "d3", "daemon", &beat("2.0", &seventeen)).await,
        r#"{"reply":"nothing","features":["halt-v1"]}"#
    );
    let over = names(hostkeeper_wire::wire::MAX_FEATURES + 1);
    let bad = [
        r#","agent_features":["Halt-V1"]"#,
        r#","agent_features":["halt-v1","halt-v1"]"#,
        over.as_str(),
        r#","agent_features":[""]"#,
    ];
    assert_eq!(
        beat_text(&rig, "d1", "daemon", &beat("1.0", bad[0])).await,
        r#"{"reply":"nothing"}"#
    );
    for list in bad {
        assert_eq!(
            beat_text(&rig, "d2", "daemon", &beat("2.0", list)).await,
            r#"{"reply":"nothing"}"#,
            "{list}"
        );
    }
}

/// Catches: a new agent's heartbeat with every new fact refused, or its facts changing what
/// it is answered: the heartbeat is accepted and answered as the same heartbeat without them.
#[tokio::test]
async fn a_heartbeat_with_every_new_fact_is_accepted_and_ordered_as_without_them() {
    let rig = rig("http-features-facts", &[]).await;
    let facts = concat!(
        r#","step":{"name":"verify","attempt":2},"commit":"committed","#,
        r#""step_secs":{"cutover":41},"promotion_pending":false,"#,
        r#""deferred":{"target":"1.2","reason":"drain_bound","retry_after_secs":300}"#
    );
    assert_eq!(
        beat_text(&rig, "d1", "daemon", &beat("1.0", facts)).await,
        beat_text(&rig, "d2", "daemon", &beat("1.0", "")).await,
    );
}

/// Catches: the advertised set going vacuous: every name the coordinator advertises must be
/// handled, and a name is added in the change that handles it. For each advertised name that
/// a heartbeat can use, the heartbeat that uses it is answered differently from the same
/// heartbeat without it; `heartbeat-v2` is not seen in a reply, so its proof is the
/// membership one, and `forced-v1`'s is the force's and `force-rollback-v1`'s the rollback's, on
/// the typed heartbeat. The table of what
/// uses a name has no entry for a name that is not advertised.
#[tokio::test]
async fn advertised_features_equal_the_handled_set() {
    let uses = std::collections::BTreeMap::from([
        (
            "deferred-v1",
            r#","deferred":{"target":"2.0","reason":"drain_bound","retry_after_secs":300}"#,
        ),
        // A halt report: the host that makes it is ordered nothing, where the host without
        // it is ordered the update. It is the last name, since the halt stands afterwards.
        (
            "halt-v1",
            r#","last_update":{"target":"2.0","outcome":"failed","phase":"halt","reason":"tainted"}"#,
        ),
        // A verdict that names its order and try: the answer acknowledges it.
        (
            "verdict-acks-v1",
            r#","last_update":{"target":"0.9","outcome":"failed","order_id":"o-1","order_try":1}"#,
        ),
    ]);
    // An `order-v1` agent's top level is not kbf, so a heartbeat with no services is refused:
    // the agents below announce the others and `order-v1` is proven apart.
    let others: Vec<&str> = FEATURES
        .iter()
        .copied()
        .filter(|name| *name != ORDER_FEATURE)
        .collect();
    let announced = others.join(r#"",""#);
    let announce = format!(r#","agent_features":["{announced}"]"#);
    let rig = rig("http-features-handled", FEATURES).await;
    let mut proven = Vec::new();
    for name in FEATURES {
        if *name == ORDER_FEATURE {
            order_v1_is_acted_on().await;
        } else if *name == GRPC_FEATURE {
            grpc_v1_is_acted_on().await;
        } else if *name == crate::force::FEATURE {
            // The force is a typed order, which only the gRPC route carries.
            crate::force_tests::forced_v1_is_acted_on().await;
        } else if *name == crate::force_rollback::FEATURE {
            // The rollback is a typed order, which only the gRPC route carries.
            crate::force_rollback_tests::force_rollback_v1_is_acted_on().await;
        } else if *name == crate::picks::TARGET_FEATURE {
            // The entry picked for a host goes only in a typed order.
            crate::picks_tests::target_v1_is_acted_on().await;
        } else if *name == crate::repository_push::FEATURE {
            // The repositories of a host go only in the answer over gRPC.
            crate::repository_push_tests::repositories_v1_is_acted_on().await;
        } else if *name == crate::facts::FEATURE {
            // The facts of a host go only in the answer over gRPC.
            crate::facts_tests::facts_v1_is_acted_on().await;
        } else if *name == crate::operator_keys::FEATURE {
            // The operator keys of a host go only in the answer over gRPC.
            crate::operator_keys::tests::operator_keys_v1_is_acted_on();
        } else if *name == crate::ssh_heartbeat::FEATURE {
            // The sshd access of a host goes only in the answer over gRPC.
            crate::ssh_heartbeat::tests::ssh_v1_is_acted_on().await;
        } else if *name == crate::prerequisites::FEATURE {
            // The host prerequisites of a host go only in the answer over gRPC.
            crate::prerequisites::tests::prerequisites_v1_is_acted_on();
        } else if *name == crate::maintenance::FEATURE {
            // The report of a host is kept and shown, whatever the route.
            crate::maintenance::tests::maintenance_v1_is_acted_on();
        } else if *name == crate::host_health::FEATURE {
            // The health of a host is written, kept and judged from a gRPC heartbeat's field.
            crate::host_health::tests::host_health_v1_is_acted_on();
        } else if let Some(extra) = uses.get(name) {
            let without = typed_text(&rig, "d1", "daemon", &beat("1.0", &announce)).await;
            let with_it = beat("1.0", &format!("{announce}{extra}"));
            let with = typed_text(&rig, "d2", "daemon", &with_it).await;
            assert_ne!(with, without, "{name} changes nothing");
        } else {
            assert_eq!(*name, "heartbeat-v2");
            crate::membership_tests::heartbeat_v2_is_acted_on().await;
        }
        proven.push(*name);
    }
    let mut handled: Vec<&str> = uses.keys().copied().collect();
    handled.push("heartbeat-v2");
    handled.push(ORDER_FEATURE);
    handled.push(GRPC_FEATURE);
    handled.push(crate::force::FEATURE);
    handled.push(crate::force_rollback::FEATURE);
    handled.push(crate::picks::TARGET_FEATURE);
    handled.push(crate::repository_push::FEATURE);
    handled.push(crate::facts::FEATURE);
    handled.push(crate::operator_keys::FEATURE);
    handled.push(crate::ssh_heartbeat::FEATURE);
    handled.push(crate::prerequisites::FEATURE);
    handled.push(crate::maintenance::FEATURE);
    handled.push(crate::host_health::FEATURE);
    handled.sort_unstable();
    proven.sort_unstable();
    assert_eq!(proven, handled);
}

/// Catches: `order-v1` advertised and gated but not acted on: the agent that announced it is
/// answered with it in `features`, and the one that did not is not.
async fn order_v1_is_acted_on() {
    let rig = rig("http-features-order", FEATURES).await;
    let announcing = format!(r#","agent_features":["order-v1"]{OTHER}"#);
    assert_eq!(
        beat_text(&rig, "d1", "daemon", &beat("2.0", &announcing)).await,
        r#"{"reply":"nothing","features":["order-v1"]}"#
    );
    assert_eq!(
        beat_text(&rig, "d2", "daemon", &beat("2.0", OTHER)).await,
        r#"{"reply":"nothing"}"#
    );
}

/// Catches: `grpc-v1` advertised to an agent that did not announce it, or not advertised to
/// one that did: it is in `features` of exactly the replies to a heartbeat that announces it,
/// and the gRPC route is the code that handles it.
async fn grpc_v1_is_acted_on() {
    let rig = rig("http-features-grpc", FEATURES).await;
    let announcing = beat("2.0", r#","agent_features":["grpc-v1"]"#);
    assert_eq!(
        beat_text(&rig, "d1", "daemon", &announcing).await,
        r#"{"reply":"nothing","features":["grpc-v1"]}"#
    );
    let other = beat("2.0", r#","agent_features":["halt-v1"]"#);
    assert_eq!(
        beat_text(&rig, "d1", "daemon", &other).await,
        r#"{"reply":"nothing","features":["halt-v1"]}"#
    );
    assert_eq!(
        beat_text(&rig, "d1", "daemon", &beat("2.0", "")).await,
        r#"{"reply":"nothing"}"#
    );
}
