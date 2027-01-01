//! The inputs and outputs of the real `set-desired.yml` are the ones `docs/deploy/ci-client.md`
//! documents in its two tables.

use std::path::Path;

use super::lint::{entries, entry};
use super::set_desired_tests::real;
use super::with_in;
use super::yaml::{self, Node};

/// One input as the YAML declares it or the table documents it: name, type, whether it is
/// required, default.
type Input = (String, String, bool, String);

/// The inputs and outputs `set-desired.yml` declares.
fn declared(text: &str) -> (Vec<Input>, Vec<String>) {
    let doc = yaml::load(text).expect("parses");
    let call = entry(&doc, "on")
        .and_then(|on| entry(on, "workflow_call"))
        .expect("on.workflow_call");
    let field = |node: &Node, key: &str| {
        entry(node, key)
            .and_then(Node::as_str)
            .unwrap_or_default()
            .to_owned()
    };
    let inputs = entry(call, "inputs")
        .map_or(&[][..], entries)
        .iter()
        .map(|(name, input)| {
            (
                name.as_str().unwrap_or_default().to_owned(),
                field(input, "type"),
                field(input, "required") == "true",
                field(input, "default"),
            )
        })
        .collect();
    let outputs = entry(call, "outputs")
        .map_or(&[][..], entries)
        .iter()
        .map(|(name, _)| name.as_str().unwrap_or_default().to_owned())
        .collect();
    (inputs, outputs)
}

/// The cells of each row of the first markdown table whose header row starts `| <first> |`.
fn table(markdown: &str, first: &str) -> Vec<Vec<String>> {
    let head = format!("| {first} |");
    let mut lines = markdown.lines().skip_while(|l| !l.starts_with(&head));
    assert!(lines.next().is_some(), "no table `{head}`");
    lines
        .skip(1)
        .take_while(|l| l.starts_with('|'))
        .map(|l| {
            l.trim()
                .trim_matches('|')
                .split('|')
                .map(|cell| cell.trim().trim_matches('`').to_owned())
                .collect()
        })
        .collect()
}

/// The inputs and outputs `docs/deploy/ci-client.md` documents.
fn documented(markdown: &str) -> (Vec<Input>, Vec<String>) {
    let inputs = table(markdown, "input")
        .into_iter()
        .map(|row| {
            let cell = |i: usize| row.get(i).cloned().unwrap_or_default();
            (cell(0), cell(1), cell(2) == "yes", cell(3))
        })
        .collect();
    let outputs = table(markdown, "output")
        .into_iter()
        .map(|row| row.first().cloned().unwrap_or_default())
        .collect();
    (inputs, outputs)
}

#[test]
fn the_inputs_and_outputs_match_the_documented_table() {
    // Catches: an input or output added, removed, retyped or given another default in the
    // workflow without the docs, or in the docs without the workflow.
    let docs = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../docs/deploy/ci-client.md");
    let markdown = std::fs::read_to_string(docs).expect("read docs/deploy/ci-client.md");
    let text = real();
    let (inputs, outputs) = declared(&text);
    assert_eq!(documented(&markdown), (inputs.clone(), outputs.clone()));
    let names: Vec<&str> = inputs.iter().map(|i| i.0.as_str()).collect();
    for name in [
        "service",
        "version",
        "targets",
        "hostkeeper_version",
        "hostkeeper_commit",
        "coordinator_url",
        "wait",
        "max_polls",
    ] {
        assert!(names.contains(&name), "no input {name}");
    }
    for name in ["package_digest", "release_index", "release_index_digest"] {
        assert!(!names.contains(&name), "input {name} is back");
    }
    assert_eq!(outputs, ["desired_version", "converged", "reason"]);
    // Either side changed alone no longer matches.
    let row = "| `max_polls` | number | no | `180` |";
    let docs_changed = with_in(&markdown, row, "| `max_polls` | number | no | `120` |");
    assert_ne!(documented(&docs_changed), declared(&text));
    let yaml_changed = with_in(&text, "        default: 180\n", "        default: 120\n");
    assert_ne!(documented(&markdown), declared(&yaml_changed));
    let output_row = "| `reason` |";
    let start = markdown.find(output_row).expect("the reason row");
    let end = start + markdown[start..].find('\n').expect("the row ends");
    let docs_dropped = format!("{}{}", &markdown[..start], &markdown[end + 1..]);
    assert_ne!(documented(&docs_dropped), declared(&text));
    let yaml_added = with_in(
        &text,
        "      wait:\n",
        "      dry_run:\n        type: boolean\n        required: false\n      wait:\n",
    );
    assert_ne!(documented(&markdown), declared(&yaml_added));
}
