//! `fixtures/agent_wire.hex`, the bytes of a heartbeat and its answer that both encoders of the agent's
//! messages write: prost, which the Rust crates use, and komira's proto_codec, which the Mojo package
//! src/hostkeeper_proto uses (its tests hold proto_codec to the same file). Each message here encodes to
//! its entry, byte for byte, and the entries with fields this schema does not have decode to the
//! message without them.

use std::collections::{BTreeMap, HashMap};

use prost::Message as _;

use hostkeeper_proto::hostkeeper::agent::v1::{
    AgentInfo, CommitState, FailureClass, FailurePhase, FullDiskAccess, Health, HeartbeatRequest,
    HeartbeatResponse, HostFacts, OperatorKeys, Order, Outcome, Platform, RepositoriesReport,
    ServiceBeat, SshReport, StepRun, TrustedRootReason, Update, UpdateResult, VerdictAck, order,
};

/// The fixture: each entry's bytes by its name. An entry starts at a line `Name:`, and the hex
/// pairs after the colon and on the lines below it, up to the next entry, are its bytes; what
/// follows `#` on a line is a comment.
fn golden() -> BTreeMap<&'static str, Vec<u8>> {
    let mut entries: BTreeMap<&'static str, Vec<u8>> = BTreeMap::new();
    let mut current = None;
    for line in include_str!("fixtures/agent_wire.hex").lines() {
        let mut body = line.split('#').next().unwrap_or_default();
        if let Some((name, rest)) = body.split_once(':') {
            let name = name.trim();
            assert!(
                entries.insert(name, Vec::new()).is_none(),
                "{name} is in the fixture twice"
            );
            current = Some(name);
            body = rest;
        }
        for pair in body.split_whitespace() {
            assert_eq!(pair.len(), 2, "{pair:?} is not one byte in hex");
            let byte = u8::from_str_radix(pair, 16).expect("a hex pair");
            let name = current.expect("bytes after an entry's name");
            entries.entry(name).or_default().push(byte);
        }
    }
    entries
}

/// The entry `name` of the fixture.
fn entry(name: &str) -> Vec<u8> {
    golden()
        .remove(name)
        .unwrap_or_else(|| panic!("{name} is an entry of the fixture"))
}

/// The heartbeat of the entry `HeartbeatRequest`: a Linux host with one service whose last
/// update failed, every field without presence of its own set to a value other than its
/// default.
fn heartbeat() -> HeartbeatRequest {
    HeartbeatRequest {
        platform: Platform::LinuxX8664 as i32,
        agent: Some(AgentInfo {
            name: "hostkeeper".to_owned(),
            version: "1.4.0".to_owned(),
        }),
        features: vec!["halt-v1".to_owned(), "forced-v1".to_owned()],
        services: vec![ServiceBeat {
            name: "hello".to_owned(),
            version: "2.0".to_owned(),
            health: Health::Healthy as i32,
            last_update: Some(UpdateResult {
                target: "2.1".to_owned(),
                outcome: Outcome::Failed as i32,
                phase: FailurePhase::BeforeCommit as i32,
                class: FailureClass::Release as i32,
                reason: "hook_failed".to_owned(),
                order_try: Some(2),
                order_id: Some("o-1".to_owned()),
                forced: true,
                log_tail: vec!["exit 1".to_owned()],
                ..UpdateResult::default()
            }),
            updating: Some("2.1".to_owned()),
            step: Some(StepRun {
                name: "verify".to_owned(),
                attempt: 2,
                deferrals: None,
            }),
            commit: CommitState::Uncommitted as i32,
            step_secs: HashMap::from([("prepare".to_owned(), 3)]),
            promotion_pending: true,
            installer: Some("deb".to_owned()),
            ..ServiceBeat::default()
        }],
        sent_unix: Some(1_800_000_000),
        cert_not_after_unix: Some(1_800_604_800),
        trusted_root_age_secs: Some(30),
        trusted_root_reason: TrustedRootReason::None as i32,
        installers: vec!["deb".to_owned()],
        repositories: Some(RepositoriesReport {
            generation: 3,
            digest: "sha256:ab".to_owned(),
            refused: None,
        }),
        facts_generation: Some(7),
        ssh: Some(SshReport {
            applied_generation: 2,
            state: "applied".to_owned(),
            host_key_fingerprints: vec!["SHA256:hostkey".to_owned()],
            detail: "ok".to_owned(),
        }),
        full_disk_access: FullDiskAccess::NotApplicable as i32,
        ..HeartbeatRequest::default()
    }
}

/// The answer of the entry `HeartbeatResponse`: an update order, a clear generation, an
/// acknowledged verdict, the host's facts and the operator keys.
fn answer() -> HeartbeatResponse {
    HeartbeatResponse {
        order: Some(Order {
            order_id: "o-2".to_owned(),
            r#try: 1,
            verb: Some(order::Verb::Update(Update {
                service: "hello".to_owned(),
                version: "2.1".to_owned(),
                package_digest: "sha256:aa".to_owned(),
                index_digest: "sha256:bb".to_owned(),
                target: None,
            })),
        }),
        features: vec!["halt-v1".to_owned()],
        halt_generations: HashMap::from([("hello".to_owned(), 4)]),
        acks: vec![VerdictAck {
            service: "hello".to_owned(),
            order_id: "o-1".to_owned(),
            order_try: 2,
        }],
        facts: Some(HostFacts {
            generation: 5,
            host_id: "host-1".to_owned(),
            host_group: "lab".to_owned(),
            labels: HashMap::from([("rack".to_owned(), "r1".to_owned())]),
        }),
        operator_keys: Some(OperatorKeys {
            digest: "sha256:cc".to_owned(),
            keys: vec!["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5".to_owned()],
        }),
        health_written: vec!["hello".to_owned()],
        ..HeartbeatResponse::default()
    }
}

/// Asserts that prost encodes the heartbeat to the entry `HeartbeatRequest`, byte for byte, and
/// reads the entry back as that heartbeat. The Mojo test holds proto_codec to the same entry, so
/// a heartbeat a Mojo daemon sends is the one a Rust daemon sends. It catches an entry that is
/// not what a Rust daemon writes, which would let the Mojo test pass on bytes no Rust peer reads
/// that way.
#[test]
fn prost_writes_the_heartbeat_of_the_fixture() {
    let want = entry("HeartbeatRequest");
    assert_eq!(heartbeat().encode_to_vec(), want);
    assert_eq!(
        HeartbeatRequest::decode(want.as_slice()).map_err(|e| e.to_string()),
        Ok(heartbeat())
    );
}

/// Asserts that prost encodes the answer to the entry `HeartbeatResponse`, byte for byte, and
/// reads the entry back as that answer. It catches an entry that is not what a Rust coordinator
/// writes.
#[test]
fn prost_writes_the_answer_of_the_fixture() {
    let want = entry("HeartbeatResponse");
    assert_eq!(answer().encode_to_vec(), want);
    assert_eq!(
        HeartbeatResponse::decode(want.as_slice()).map_err(|e| e.to_string()),
        Ok(answer())
    );
}

/// Asserts that the heartbeat with unknown fields of every wire type, at the top, in `agent`
/// and in a service, reads as the heartbeat without them, and is not the heartbeat's bytes.
/// The Mojo test reads the same entry. It catches an entry whose extra fields are not unknown to
/// this schema, or whose known fields differ from `HeartbeatRequest`.
#[test]
fn prost_skips_the_unknown_fields_of_the_fixture() {
    let with_unknown = entry("HeartbeatRequestUnknownFields");
    assert_ne!(with_unknown, entry("HeartbeatRequest"));
    assert_eq!(
        HeartbeatRequest::decode(with_unknown.as_slice()).map_err(|e| e.to_string()),
        Ok(heartbeat())
    );
}

/// Asserts that an order whose verb is a field this schema does not have reads as an order with
/// no verb, its id and try kept. It catches an entry whose unknown verb is one of the verbs this
/// schema has.
#[test]
fn prost_reads_an_unknown_verb_as_no_verb() {
    let read = HeartbeatResponse::decode(entry("HeartbeatResponseUnknownVerb").as_slice())
        .map_err(|e| e.to_string());
    assert_eq!(
        read,
        Ok(HeartbeatResponse {
            order: Some(Order {
                order_id: "o-3".to_owned(),
                r#try: 1,
                verb: None,
            }),
            features: vec!["halt-v1".to_owned()],
            ..HeartbeatResponse::default()
        })
    );
}

/// Asserts that the fixture holds exactly the entries the Rust and the Mojo tests read. It
/// catches an entry added for one side only, or renamed on one side.
#[test]
fn the_fixture_holds_the_entries_both_tests_read() {
    let names: Vec<&str> = golden().keys().copied().collect();
    assert_eq!(
        names,
        [
            "HeartbeatRequest",
            "HeartbeatRequestUnknownFields",
            "HeartbeatResponse",
            "HeartbeatResponseUnknownVerb",
        ]
    );
}
