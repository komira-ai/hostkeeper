//! The heartbeat JSON fixtures, both ways: `tests/fixtures/wire_json.txt` (its format is in
//! `tests/fixtures/README.md`) holds the bytes the wire reads and writes, and the Mojo package
//! `src/hostkeeper_wire` holds itself to the same file. Every test here reads the file and holds
//! the crate to each entry of a kind, through the public API alone.

use hostkeeper_wire::wire::{Answer, Heartbeat, Reply, ServiceReply, read_heartbeat};
use serde::Serialize;
use serde::de::DeserializeOwned;

/// The fixture, as the Mojo test reads it.
const FIXTURE: &str = include_str!("fixtures/wire_json.txt");

/// One entry of the fixture.
struct Entry {
    name: String,
    kind: String,
    legacy: Option<String>,
    input: String,
    /// The compact JSON the type writes after reading the input; `None` when the read refuses it.
    output: Option<String>,
    strict: bool,
    services_dropped: bool,
    dropped: Vec<String>,
}

/// The entry the `key: value` lines in `fields` make.
fn entry(fields: &[(&str, &str)]) -> Entry {
    let get = |key: &str| {
        fields
            .iter()
            .find(|(name, _)| *name == key)
            .map(|(_, value)| *value)
    };
    let name = get("entry").expect("an entry names itself first");
    let need = |key: &str| get(key).unwrap_or_else(|| panic!("entry {name}: no `{key}` line"));
    let flag = |key: &str| match need(key) {
        "yes" => true,
        "no" => false,
        other => panic!("entry {name}: `{key}` is yes or no, not {other:?}"),
    };
    let output = need("output");
    let kept = output != "refused";
    let heartbeat = need("kind") == "heartbeat";
    Entry {
        name: name.to_owned(),
        kind: need("kind").to_owned(),
        legacy: get("legacy").map(str::to_owned),
        input: need("input").to_owned(),
        output: kept.then(|| output.to_owned()),
        strict: kept && heartbeat && flag("strict"),
        services_dropped: kept && heartbeat && flag("services_dropped"),
        dropped: match (kept && heartbeat).then(|| need("dropped")) {
            None | Some("none") => Vec::new(),
            Some(names) => names.split(',').map(str::to_owned).collect(),
        },
    }
}

/// Every entry of the fixture, in file order.
fn entries() -> Vec<Entry> {
    let mut all = Vec::new();
    let mut fields: Vec<(&str, &str)> = Vec::new();
    for line in FIXTURE.split('\n').chain(std::iter::once("")) {
        if line.starts_with('#') {
            continue;
        }
        if line.is_empty() {
            if !fields.is_empty() {
                all.push(entry(&fields));
                fields.clear();
            }
            continue;
        }
        let pair = line
            .split_once(": ")
            .unwrap_or_else(|| panic!("a line of the fixture is no `key: value`: {line}"));
        fields.push(pair);
    }
    all
}

/// The entries of one kind.
fn of_kind(kind: &str) -> Vec<Entry> {
    entries()
        .into_iter()
        .filter(|entry| entry.kind == kind)
        .collect()
}

/// `T` read from the entry's input is refused, or is written as its output, and the output read
/// again is written as the same bytes.
fn hold_to<T: Serialize + DeserializeOwned>(entry: &Entry) {
    let name = &entry.name;
    let read = serde_json::from_str::<T>(&entry.input);
    let Some(want) = &entry.output else {
        assert!(
            read.is_err(),
            "{name}: the read takes an input it must refuse"
        );
        return;
    };
    let value = read.unwrap_or_else(|why| panic!("{name}: the read refuses its input: {why}"));
    let written = serde_json::to_string(&value).expect("json");
    assert_eq!(&written, want, "{name}: the bytes written");
    let again = serde_json::from_str::<T>(want)
        .unwrap_or_else(|why| panic!("{name}: the output does not read back: {why}"));
    let rewritten = serde_json::to_string(&again).expect("json");
    assert_eq!(&rewritten, want, "{name}: the output read again");
}

/// Catches: a fixture that stopped being read whole: an entry lost to the reader, a kind that
/// no longer has a case, or two entries of one name (a test reports an entry by its name).
#[test]
fn the_fixture_holds_every_kind_and_each_name_once() {
    let all = entries();
    assert!(all.len() >= 40, "{} entries", all.len());
    for kind in ["heartbeat", "answer", "reply", "service_reply"] {
        let of = all.iter().filter(|entry| entry.kind == kind);
        assert!(
            of.clone().any(|entry| entry.output.is_some()),
            "{kind}: none is read"
        );
        assert!(
            of.clone().any(|entry| entry.output.is_none()),
            "{kind}: none is refused"
        );
    }
    let mut names: Vec<&str> = all.iter().map(|entry| entry.name.as_str()).collect();
    names.sort_unstable();
    let before = names.len();
    names.dedup();
    assert_eq!(names.len(), before, "an entry name is used twice");
    let known = ["heartbeat", "answer", "reply", "service_reply"];
    assert!(all.iter().all(|entry| known.contains(&entry.kind.as_str())));
}

/// Catches: a heartbeat the crate reads, drops a fact of, writes or refuses differently from the
/// fixture: the fields and their order, the cuts of a detail, a log tail and a renew error, the
/// escapes, the lenient fields, the bounds of the services and facts, the legacy service's list,
/// and the facts `read_heartbeat` drops, by name.
#[test]
fn every_heartbeat_is_read_and_written_as_the_fixture_says() {
    let beats = of_kind("heartbeat");
    assert!(beats.len() >= 40, "{} heartbeats", beats.len());
    for entry in beats {
        let name = &entry.name;
        let read = read_heartbeat(entry.input.as_bytes(), entry.legacy.as_deref());
        let strict = serde_json::from_str::<Heartbeat>(&entry.input);
        let Some(want) = &entry.output else {
            assert!(
                read.is_err(),
                "{name}: read_heartbeat takes an input it must refuse"
            );
            assert!(
                strict.is_err(),
                "{name}: the strict read takes an input it must refuse"
            );
            continue;
        };
        let read = read.unwrap_or_else(|why| panic!("{name}: read_heartbeat refuses it: {why}"));
        let written = serde_json::to_string(&read.beat).expect("json");
        assert_eq!(&written, want, "{name}: the bytes written");
        assert_eq!(strict.is_ok(), entry.strict, "{name}: the strict read");
        assert_eq!(
            read.services_dropped.is_some(),
            entry.services_dropped,
            "{name}: services dropped"
        );
        let facts: Vec<&str> = entry.dropped.iter().map(String::as_str).collect();
        assert_eq!(
            read.extras_dropped_facts, facts,
            "{name}: the facts dropped"
        );
        assert_eq!(
            read.extras_dropped.is_some(),
            !facts.is_empty(),
            "{name}: the why"
        );
        let again = serde_json::from_str::<Heartbeat>(want)
            .unwrap_or_else(|why| panic!("{name}: the output does not read back: {why}"));
        let rewritten = serde_json::to_string(&again).expect("json");
        assert_eq!(&rewritten, want, "{name}: the output read again");
    }
}

/// Catches: an answer the crate reads or writes differently from the fixture: the flat key
/// order (the reply, the order terms, the features, the halts by service name, the acks), what is
/// skipped when empty, and every refusal (the gated fields that must come together, the bounds, the
/// names, the unknown members and a key named twice).
#[test]
fn every_answer_is_read_and_written_as_the_fixture_says() {
    let answers = of_kind("answer");
    assert!(answers.len() >= 20, "{} answers", answers.len());
    for entry in &answers {
        hold_to::<Answer>(entry);
    }
}

/// Catches: a reply the crate reads or writes differently from the fixture, or one that takes a
/// field only a service reply or an answer carries.
#[test]
fn every_reply_is_read_and_written_as_the_fixture_says() {
    let replies = of_kind("reply");
    assert!(!replies.is_empty());
    for entry in &replies {
        hold_to::<Reply>(entry);
    }
}

/// Catches: a service reply the crate reads or writes differently from the fixture: an update
/// without a service written with none, a service that is no service name, a nothing that
/// carries a service or a version.
#[test]
fn every_service_reply_is_read_and_written_as_the_fixture_says() {
    let replies = of_kind("service_reply");
    assert!(!replies.is_empty());
    for entry in &replies {
        hold_to::<ServiceReply>(entry);
    }
}
