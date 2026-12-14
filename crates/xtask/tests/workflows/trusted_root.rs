//! The rules of the Sigstore trusted root in the workflows: every package carries the one
//! committed root, and `trusted-root.yml` alone fetches the live one, to hold the committed
//! one against it (`cargo xtask trusted-root`). Each rule is shown on the real files and on
//! [`SMALL`], a small `trusted-root.yml` that keeps every rule, each case adding one defect to
//! it and reading the exact problems.
//!
//! [`root_problems`] refuses a workflow (any file of `.github/workflows`) when:
//! - a `run:` other than [`FILE`]'s prints a live root (`attestation trusted-root`): a release
//!   that fetches its own root stops when Sigstore or GitHub rotate a key, and ships a root the
//!   other platforms' packages of the same release do not hold;
//! - a `--trusted-root` (given as a separate word or with `=`) is not [`COMMITTED`]: every
//!   package, of every platform, carries the same bytes.
//!
//! [`problems`] refuses [`FILE`] when:
//! - its `on` is not exactly `schedule` (with at least one `cron`) and `workflow_dispatch`: no
//!   pull request, no push;
//! - its top-level `permissions` holds any scope;
//! - a job holds a write scope and is not [`JOB`], or [`JOB`]'s `permissions` is not exactly
//!   `contents: read` and `issues: write`, or its `if:` is not exactly [`ISSUE_IF`];
//! - no step runs [`FETCH`] or [`VERB`], or a `run:` holds more than one line: the logic is
//!   the verb's, in Rust.

use super::downloads::collect_runs;
use super::lint::{entries, entry, triggers};
use super::yaml::{self, Node};
use super::{with_in, workflows};

/// The workflow that holds the committed root against the live one.
pub const FILE: &str = "trusted-root.yml";
/// Its one job.
pub const JOB: &str = "compare";
/// The `if:` of the job that writes the issue: a run of main.
pub const ISSUE_IF: &str = "${{ github.ref == 'refs/heads/main' }}";
/// The root every package carries, from the checkout.
pub const COMMITTED: &str = "packaging/sigstore/trusted_root.json";
/// The step that prints the live root.
pub const FETCH: &str = "gh attestation trusted-root > \"$RUNNER_TEMP/trusted_root.json\"";
/// The step that compares the two and keeps the issue.
pub const VERB: &str = "cargo xtask trusted-root --repo \"$GITHUB_REPOSITORY\" --committed packaging/sigstore/trusted_root.json --live \"$RUNNER_TEMP/trusted_root.json\"";

/// The text of a scalar entry of `map`, if there is one.
fn text<'a>(map: &'a Node, key: &str) -> Option<&'a str> {
    entry(map, key).and_then(Node::as_str)
}

/// The `(scope, level)` pairs of a `permissions` mapping, sorted.
fn scopes(permissions: Option<&Node>) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = permissions
        .map(entries)
        .unwrap_or_default()
        .iter()
        .map(|(k, v)| {
            (
                k.as_str().unwrap_or_default().to_owned(),
                v.as_str().unwrap_or_default().to_owned(),
            )
        })
        .collect();
    out.sort();
    out
}

/// The values of `--trusted-root` in `run`, quotes taken off.
fn trusted_roots(run: &str) -> Vec<String> {
    let words: Vec<&str> = run.split_whitespace().collect();
    let unquote = |w: &str| w.trim_matches(['"', '\'']).to_owned();
    let mut out = Vec::new();
    for (at, word) in words.iter().enumerate() {
        if *word == "--trusted-root" {
            out.push(words.get(at + 1).map(|w| unquote(w)).unwrap_or_default());
        } else if let Some(value) = word.strip_prefix("--trusted-root=") {
            out.push(unquote(value));
        }
    }
    out
}

/// One line per rule of [`root_problems`] the workflow `name` (its text `workflow`) breaks.
pub fn root_problems(name: &str, workflow: &str) -> Vec<String> {
    let doc = match yaml::load(workflow) {
        Ok(doc) => doc,
        Err(e) => return vec![format!("{name}: {e}")],
    };
    let mut runs = Vec::new();
    collect_runs(&doc, &mut runs);
    let mut problems = Vec::new();
    for (line, run) in runs {
        if name != FILE && run.contains("attestation trusted-root") {
            problems.push(format!(
                "{name}:{line}: prints a live trusted root; every package carries {COMMITTED}, and only {FILE} fetches the live one"
            ));
        }
        for value in trusted_roots(run) {
            if value != COMMITTED {
                problems.push(format!(
                    "{name}:{line}: --trusted-root {value:?} is not {COMMITTED}"
                ));
            }
        }
    }
    problems
}

/// One line per rule of [`problems`] that `workflow`, the text of [`FILE`], breaks.
pub fn problems(workflow: &str) -> Vec<String> {
    let doc = match yaml::load(workflow) {
        Ok(doc) => doc,
        Err(e) => return vec![e],
    };
    let mut problems = Vec::new();
    match entry(&doc, "on") {
        None => problems.push("no `on`".to_owned()),
        Some(on) => {
            let mut names = triggers(on);
            names.sort();
            if names != ["schedule", "workflow_dispatch"] {
                problems.push(format!(
                    "on must be schedule and workflow_dispatch only, not {names:?}"
                ));
            }
            let crons = entry(on, "schedule")
                .and_then(|s| match &s.value {
                    yaml::Value::Seq(items) => {
                        Some(items.iter().filter(|i| text(i, "cron").is_some()).count())
                    }
                    _ => None,
                })
                .unwrap_or_default();
            if names.iter().any(|n| n == "schedule") && crons == 0 {
                problems.push("schedule has no `cron`".to_owned());
            }
        }
    }
    if !scopes(entry(&doc, "permissions")).is_empty() {
        problems.push("the top-level `permissions` holds a scope".to_owned());
    }
    let jobs = entry(&doc, "jobs").map(entries).unwrap_or_default();
    for (name, job) in jobs {
        let name = name.as_str().unwrap_or_default();
        let held = scopes(entry(job, "permissions"));
        if name != JOB {
            if held.iter().any(|(_, level)| level == "write") {
                problems.push(format!("job {name}: holds a write scope; only {JOB} may"));
            }
            continue;
        }
        let want = [
            ("contents".to_owned(), "read".to_owned()),
            ("issues".to_owned(), "write".to_owned()),
        ];
        if held != want {
            problems.push(format!(
                "job {name}: permissions must be exactly contents: read and issues: write"
            ));
        }
        if text(job, "if") != Some(ISSUE_IF) {
            problems.push(format!("job {name}: needs the exact `if: {ISSUE_IF}`"));
        }
    }
    if !jobs.iter().any(|(k, _)| k.as_str() == Some(JOB)) {
        problems.push(format!("no job {JOB}"));
    }
    let mut runs = Vec::new();
    collect_runs(&doc, &mut runs);
    for (_, run) in &runs {
        if run.trim_end().lines().count() > 1 {
            problems.push(format!("a `run:` holds more than one line: {run:?}"));
        }
    }
    for want in [FETCH, VERB] {
        if !runs.iter().any(|(_, run)| *run == want) {
            problems.push(format!("no step runs `{want}`"));
        }
    }
    problems
}

/// A `trusted-root.yml` that keeps every rule.
const SMALL: &str = "\
name: trusted-root
on:
  schedule:
    - cron: '41 5 * * *'
  workflow_dispatch:
permissions: {}
jobs:
  compare:
    runs-on: ubuntu-24.04
    if: ${{ github.ref == 'refs/heads/main' }}
    permissions:
      contents: read
      issues: write
    steps:
      - run: gh attestation trusted-root > \"$RUNNER_TEMP/trusted_root.json\"
      - env:
          GH_TOKEN: ${{ github.token }}
        run: cargo xtask trusted-root --repo \"$GITHUB_REPOSITORY\" --committed packaging/sigstore/trusted_root.json --live \"$RUNNER_TEMP/trusted_root.json\"
";

/// A release workflow whose Linux and Mac packages carry the committed root.
const RELEASE: &str = "\
on:
  push:
    branches: [main]
permissions: {}
jobs:
  linux:
    runs-on: ubuntu-24.04
    steps:
      - run: cargo xtask release nfpm-stage --arch amd64 --trusted-root packaging/sigstore/trusted_root.json --out target/nfpm
  mac:
    runs-on: macos-15
    steps:
      - run: cargo xtask release macos-pkg --trusted-root=packaging/sigstore/trusted_root.json --out pkg
";

fn assert_problems(text: &str, want: &[&str]) {
    assert_eq!(problems(text), want, "in:\n{text}");
}

#[test]
fn every_real_workflow_packs_the_committed_root_and_only_the_check_fetches_the_live_one() {
    // Catches: a release (artifacts.yml), a device or network-install test, or any other
    // workflow that prints a live root into its packages or stages a root of its own, so a
    // rotation stops it or its platforms ship different roots; and a trusted-root.yml that no
    // longer fetches the live root, runs the verb, or holds its issue scope off main.
    let all = workflows();
    assert!(all.iter().any(|(name, _)| name == FILE), "{FILE} exists");
    let problems_of_all: Vec<String> = all
        .iter()
        .flat_map(|(name, text)| root_problems(name, text))
        .collect();
    assert_eq!(problems_of_all, Vec::<String>::new());
    let packs: Vec<&str> = all
        .iter()
        .filter(|(_, text)| text.contains(&format!("--trusted-root {COMMITTED}")))
        .map(|(name, _)| name.as_str())
        .collect();
    // Each workflow that builds a package with a trusted root names the committed one.
    for name in [
        "artifacts.yml",
        "net-install.yml",
        "pr-device.yml",
        "privileged.yml",
    ] {
        assert!(packs.contains(&name), "{name} packs {COMMITTED}: {packs:?}");
    }
    let real = all
        .iter()
        .find(|(name, _)| name == FILE)
        .map(|(_, text)| text.as_str())
        .unwrap_or_default();
    assert_problems(real, &[]);
}

#[test]
fn the_small_check_and_release_keep_every_rule() {
    // Catches: a rule that refuses a good workflow, so every case below would fail for that
    // reason instead of the defect it adds.
    assert_problems(SMALL, &[]);
    assert_eq!(root_problems(FILE, SMALL), Vec::<String>::new());
    assert_eq!(
        root_problems("artifacts.yml", RELEASE),
        Vec::<String>::new()
    );
}

#[test]
fn a_release_that_prints_a_live_root_or_packs_another_root_is_refused() {
    // Catches: the release's Linux legs printing the live root into their packages and its
    // Mac leg checking a printed root against a pinned hash (one platform red, or the
    // platforms shipping different roots after a rotation), in either flag spelling.
    let linux = "--trusted-root packaging/sigstore/trusted_root.json --out target/nfpm";
    let printed = "      - run: gh attestation trusted-root > \"$RUNNER_TEMP/trusted_root.json\"\n      - run: cargo xtask release nfpm-stage --arch amd64 --trusted-root \"$RUNNER_TEMP/trusted_root.json\" --out target/nfpm\n";
    let release = with_in(
        RELEASE,
        &format!("      - run: cargo xtask release nfpm-stage --arch amd64 {linux}\n"),
        printed,
    );
    assert_eq!(
        root_problems("artifacts.yml", &release),
        [
            "artifacts.yml:9: prints a live trusted root; every package carries packaging/sigstore/trusted_root.json, and only trusted-root.yml fetches the live one",
            "artifacts.yml:10: --trusted-root \"$RUNNER_TEMP/trusted_root.json\" is not packaging/sigstore/trusted_root.json",
        ]
    );
    let mac = with_in(
        RELEASE,
        "--trusted-root=packaging/sigstore/trusted_root.json",
        "--trusted-root='trusted_root.download'",
    );
    assert_eq!(
        root_problems("artifacts.yml", &mac),
        [
            "artifacts.yml:13: --trusted-root \"trusted_root.download\" is not packaging/sigstore/trusted_root.json"
        ]
    );
    let dangling = with_in(RELEASE, linux, "--trusted-root");
    assert_eq!(
        root_problems("artifacts.yml", &dangling),
        ["artifacts.yml:9: --trusted-root \"\" is not packaging/sigstore/trusted_root.json"]
    );
    // The check itself may print the live root; under any other name the same step is refused.
    let fetch = "gh attestation trusted-root > \"$RUNNER_TEMP/trusted_root.json\"";
    assert!(SMALL.contains(fetch));
    assert_eq!(
        root_problems("net-install.yml", SMALL),
        [
            "net-install.yml:15: prints a live trusted root; every package carries packaging/sigstore/trusted_root.json, and only trusted-root.yml fetches the live one"
        ]
    );
    assert_eq!(
        root_problems("artifacts.yml", "on: [unclosed\n").len(),
        1,
        "a workflow that does not parse is refused"
    );
}

#[test]
fn a_trigger_other_than_the_schedule_and_dispatch_is_refused() {
    // Catches: the check run on a pull request (it would write the issue from a branch, or
    // become a gate) or on a push, and a schedule with no cron.
    let on = "on:\n  schedule:\n    - cron: '41 5 * * *'\n  workflow_dispatch:\n";
    let cases: [(&str, &[&str]); 4] = [
        (
            "on:\n  pull_request:\n  schedule:\n    - cron: '41 5 * * *'\n  workflow_dispatch:\n",
            &[
                "on must be schedule and workflow_dispatch only, not [\"pull_request\", \"schedule\", \"workflow_dispatch\"]",
            ],
        ),
        (
            "on:\n  push:\n    branches: [main]\n  workflow_dispatch:\n",
            &[
                "on must be schedule and workflow_dispatch only, not [\"push\", \"workflow_dispatch\"]",
            ],
        ),
        (
            "on:\n  schedule:\n  workflow_dispatch:\n",
            &["schedule has no `cron`"],
        ),
        (
            "on: [schedule, workflow_dispatch]\n",
            &["schedule has no `cron`"],
        ),
    ];
    for (to, want) in cases {
        assert_problems(&with_in(SMALL, on, to), want);
    }
    assert_problems(&with_in(SMALL, on, ""), &["no `on`"]);
}

#[test]
fn a_write_scope_at_the_top_or_off_the_main_guarded_job_is_refused() {
    // Catches: issues: write for every job, a second job that writes, the issue job run for
    // any ref (a branch run by hand would write the issue), and a job wider or narrower than
    // reading the code and writing the issue.
    assert_problems(
        &with_in(
            SMALL,
            "permissions: {}\n",
            "permissions:\n  issues: write\n",
        ),
        &["the top-level `permissions` holds a scope"],
    );
    let guard = "    if: ${{ github.ref == 'refs/heads/main' }}\n";
    let want_if = "job compare: needs the exact `if: ${{ github.ref == 'refs/heads/main' }}`";
    assert_problems(&with_in(SMALL, guard, ""), &[want_if]);
    assert_problems(
        &with_in(SMALL, guard, "    if: ${{ always() }}\n"),
        &[want_if],
    );
    let scopes = "      contents: read\n      issues: write\n";
    let wrong = "job compare: permissions must be exactly contents: read and issues: write";
    for to in [
        "      contents: write\n      issues: write\n",
        "      contents: read\n      issues: write\n      id-token: write\n",
        "      contents: read\n",
    ] {
        assert_problems(&with_in(SMALL, scopes, to), &[wrong]);
    }
    let second = "jobs:\n  notify:\n    runs-on: ubuntu-24.04\n    permissions:\n      issues: write\n    steps: []\n  reader:\n    runs-on: ubuntu-24.04\n    permissions:\n      contents: read\n    steps: []\n  compare:\n";
    assert_problems(
        &with_in(SMALL, "jobs:\n  compare:\n", second),
        &["job notify: holds a write scope; only compare may"],
    );
    assert_problems(
        &with_in(SMALL, "  compare:\n    runs-on", "  check:\n    runs-on"),
        &[
            "job check: holds a write scope; only compare may",
            "no job compare",
        ],
    );
}

#[test]
fn a_check_that_does_not_fetch_the_live_root_or_run_the_verb_or_writes_shell_is_refused() {
    // Catches: a check that compares the committed root with itself (no fetch), logic written
    // as a shell script in the workflow (`cmp`, `gh issue`) in place of the verb, and a verb
    // pointed at another committed file.
    let fetch = "      - run: gh attestation trusted-root > \"$RUNNER_TEMP/trusted_root.json\"\n";
    assert_problems(
        &with_in(SMALL, fetch, ""),
        &["no step runs `gh attestation trusted-root > \"$RUNNER_TEMP/trusted_root.json\"`"],
    );
    let verb = "        run: cargo xtask trusted-root --repo \"$GITHUB_REPOSITORY\" --committed packaging/sigstore/trusted_root.json --live \"$RUNNER_TEMP/trusted_root.json\"\n";
    assert_problems(
        &with_in(
            SMALL,
            verb,
            "        run: |\n          cmp packaging/sigstore/trusted_root.json live.json\n          gh issue create\n",
        ),
        &[
            "a `run:` holds more than one line: \"cmp packaging/sigstore/trusted_root.json live.json\\ngh issue create\\n\"",
            "no step runs `cargo xtask trusted-root --repo \"$GITHUB_REPOSITORY\" --committed packaging/sigstore/trusted_root.json --live \"$RUNNER_TEMP/trusted_root.json\"`",
        ],
    );
    assert_problems(
        &with_in(
            SMALL,
            "--committed packaging/sigstore/trusted_root.json",
            "--committed old_root.json",
        ),
        &[
            "no step runs `cargo xtask trusted-root --repo \"$GITHUB_REPOSITORY\" --committed packaging/sigstore/trusted_root.json --live \"$RUNNER_TEMP/trusted_root.json\"`",
        ],
    );
    assert_eq!(problems("on: [unclosed\n").len(), 1);
}
