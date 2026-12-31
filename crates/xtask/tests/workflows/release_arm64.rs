//! The rules of the linux-arm64 stage of `release.yml` ([`FILE`]): the Linux test suite on the
//! native arm64 runner, which no pull request runs (AGENTS.md B9; [`super::lint`] refuses a job on a
//! runner that is not Linux x86_64 in every workflow that runs for a pull request), run here, after
//! the build, for the newest release of a run, before any deb or rpm of the release is published.
//! A release is one version for every architecture in one signed index of each suite, so the
//! package channels wait for the arm64 tests whole, both architectures: a red arm64 test holds the
//! apt and rpm packages of the release, and with them the deploy that waits for the `testing`
//! suite (set-desired), and is fixed forward like any red test. One job, [`JOB`], which
//! [`problems`] holds to this shape:
//! - it needs exactly [`NEEDS`] and runs under the release's `if:` ([`RELEASE_IF`]), on the
//!   runner [`RUNNER`], and checks out the commit of the release (`needs.newest.outputs.commit`)
//!   once;
//! - it holds `contents: read` alone, with no environment, no secret and no token, no container
//!   and no outputs, and its one service is [`SERVICE`], the coordinator's store tests' Postgres;
//! - it runs in the two shards of [`SHARDS`], with no fail-fast, and no other matrix value;
//! - its tests are the workspace's, the set ci.yml's test shards run: exactly one step that builds
//!   them ([`BUILD`]) and one that runs them ([`RUN`]), and no other `cargo test` or
//!   `cargo nextest` step, so no crate, test or filter is left out;
//! - no step of it sets `continue-on-error`, so a failing test fails the job;
//! - the jobs of [`GATED`], the first job of each chain that writes the release's packages into
//!   the suite `testing` (and from there into `stable`), wait for it, under an `if:` with no
//!   status function, so they run only when it succeeded (their rows in `packages.rs` hold the
//!   exact `if:`), and no other job of the file names it as a dependency: the release's files and
//!   image, the Mac's stage and its installers' upload into `testing` do not wait for arm64 (the
//!   promotions to stable wait for it through the writes into `testing`, as they wait for those).
//!
//! [`ci_problems`] holds its cargo-nextest version and its Postgres image to those of ci.yml's job
//! `test-shard`, so the two platforms run the suite with the same runner against the same server.

use super::lint::{entries, entry, scalars};
use super::release::{RELEASE_IF, job, names, steps, text_of};
use super::yaml::{Node, Value};

/// The workflow.
pub const FILE: &str = "release.yml";
/// The job that runs the Linux tests on arm64, as the runner's user.
pub const JOB: &str = "linux-arm64-test";
/// Its runner: GitHub's hosted arm64 Linux image of a fixed version.
pub const RUNNER: &str = "ubuntu-24.04-arm";
/// What the job needs, sorted: the plan said to release, and the newest release's commit.
pub const NEEDS: [&str; 2] = ["newest", "plan"];
/// The checkout of the commit of the release.
pub const CHECKOUT_REF: &str = "${{ needs.newest.outputs.commit }}";
/// The one service of the job.
pub const SERVICE: &str = "postgres";
/// The step that builds the tests of the workspace.
pub const BUILD: &str = "cargo nextest run --workspace --locked --no-run";
/// The step that runs them, every one of them, reporting every failure: each shard of
/// [`SHARDS`] runs its half of them, which nextest makes by a hash of each test's binary and name,
/// so each test runs in exactly one.
pub const RUN: &str =
    "cargo nextest run --workspace --locked --no-fail-fast --partition hash:${{ matrix.shard }}/2";
/// The shards of the job, the matrix values its [`RUN`] partitions the tests by.
pub const SHARDS: [&str; 2] = ["1", "2"];
/// The job of ci.yml whose cargo-nextest and Postgres the job's are held to.
pub const CI_JOB: &str = "test-shard";
/// The jobs that wait for [`JOB`], sorted: the first job of the apt chain and of the rpm chain of
/// the suite `testing`, and of the apt chain of `testing-fail` (hello's failing build, for both
/// architectures). Every other job that writes a deb or an rpm waits for one of them.
pub const GATED: [&str; 3] = [
    "testing-apt-read",
    "testing-fail-apt-read",
    "testing-rpm-read",
];

/// Whether the job `name` of release.yml is the job of the linux-arm64 stage, which builds and
/// tests the repository with `cargo` as a test run and not as a release build.
pub fn is_stage_job(name: &str) -> bool {
    name == JOB
}

/// What is wrong with the linux-arm64 stage in the release.yml document `doc`, one line per
/// problem.
pub fn problems(doc: &Node) -> Vec<String> {
    let mut problems = Vec::new();
    if let Some(j) = job(doc, JOB) {
        problems.extend(job_problems(j));
    }
    // The list of jobs reports a missing job.
    problems.extend(waiters(doc));
    problems
}

/// What is wrong with the job `j` itself.
fn job_problems(j: &Node) -> Vec<String> {
    let mut problems = Vec::new();
    let say = |what: &str| format!("release.yml: job {JOB} {what}");
    if text_of(Some(j), "runs-on") != Some(RUNNER) {
        problems.push(say(&format!("must run on {RUNNER}")));
    }
    if names(entry(j, "needs")) != NEEDS {
        problems.push(say(&format!("must need exactly {NEEDS:?}")));
    }
    if text_of(Some(j), "if") != Some(RELEASE_IF) {
        problems.push(say(&format!("needs the exact `if: {RELEASE_IF}`")));
    }
    let permissions: Vec<(&str, &str)> = entry(j, "permissions")
        .map_or(&[][..], entries)
        .iter()
        .filter_map(|(k, v)| Some((k.as_str()?, v.as_str()?)))
        .collect();
    if permissions != [("contents", "read")] {
        problems.push(say("must hold `contents: read` alone"));
    }
    if !sharded(entry(j, "strategy")) {
        problems.push(say(&format!(
            "must run in the shards {SHARDS:?} of `strategy.matrix.shard`, with `fail-fast: false` and nothing else"
        )));
    }
    for key in ["environment", "container", "outputs", "continue-on-error"] {
        if entry(j, key).is_some() {
            problems.push(say(&format!("must not have `{key}`")));
        }
    }
    let services: Vec<&str> = entry(j, "services")
        .map_or(&[][..], entries)
        .iter()
        .filter_map(|(k, _)| k.as_str())
        .collect();
    if services != [SERVICE] {
        problems.push(say(&format!(
            "must have the one service {SERVICE}, not {services:?}"
        )));
    }
    let all = steps(Some(j));
    let checkouts: Vec<&Node> = all
        .iter()
        .filter(|s| text_of(Some(s), "uses").is_some_and(|u| u.starts_with("actions/checkout@")))
        .collect();
    let at_release = checkouts
        .iter()
        .all(|s| text_of(entry(s, "with"), "ref") == Some(CHECKOUT_REF));
    if checkouts.len() != 1 || !at_release {
        problems.push(say(&format!(
            "must check out the commit of the release once (`ref: {CHECKOUT_REF}`)"
        )));
    }
    let tests: Vec<&str> = all
        .iter()
        .filter_map(|s| text_of(Some(s), "run"))
        .filter(|run| run.starts_with("cargo test") || run.starts_with("cargo nextest"))
        .collect();
    if tests != [BUILD, RUN] {
        problems.push(say(&format!(
            "must build the tests with `{BUILD}`, then run them with `{RUN}`, and run no other test step, not {tests:?}"
        )));
    }
    if all.iter().any(|s| entry(s, "continue-on-error").is_some()) {
        problems.push(say("must not let a step fail with `continue-on-error`"));
    }
    let mut values = Vec::new();
    scalars(j, &mut values);
    let secret = values.iter().flat_map(|v| v.lines()).find(|line| {
        let lower = line.to_ascii_lowercase();
        lower.contains("secrets")
            || lower.contains("github.token")
            || lower.contains("tojson(github")
    });
    if let Some(line) = secret {
        problems.push(say(&format!("names a secret or the token (`{line}`)")));
    }
    problems
}

/// Whether `strategy` is exactly `fail-fast: false` and a matrix of the one key `shard` with the
/// values of [`SHARDS`], in order.
fn sharded(strategy: Option<&Node>) -> bool {
    let Some(strategy) = strategy else {
        return false;
    };
    let keys: Vec<&str> = entries(strategy)
        .iter()
        .filter_map(|(k, _)| k.as_str())
        .collect();
    let matrix = entry(strategy, "matrix");
    let matrix_keys: Vec<&str> = matrix
        .map_or(&[][..], entries)
        .iter()
        .filter_map(|(k, _)| k.as_str())
        .collect();
    let shards: Vec<&str> = match matrix.and_then(|m| entry(m, "shard")).map(|n| &n.value) {
        Some(Value::Seq(items)) => items.iter().filter_map(Node::as_str).collect(),
        _ => Vec::new(),
    };
    keys == ["fail-fast", "matrix"]
        && text_of(Some(strategy), "fail-fast") == Some("false")
        && matrix_keys == ["shard"]
        && shards == SHARDS
}

/// What is wrong with the jobs of release.yml that wait for the job of the stage: each of
/// [`GATED`] must name it in its `needs`, so no package is published before the arm64 tests
/// passed, and no other job may, so they hold nothing else of the run.
fn waiters(doc: &Node) -> Vec<String> {
    let mut problems = Vec::new();
    for (name, j) in entry(doc, "jobs").map_or(&[][..], entries) {
        let name = name.as_str().unwrap_or_default();
        let waits = names(entry(j, "needs")).iter().any(|n| is_stage_job(n));
        let gated = GATED.contains(&name);
        if gated && !waits {
            problems.push(format!(
                "release.yml: job {name} must wait for {JOB}: no package is published before the arm64 tests pass"
            ));
        }
        if waits && !gated {
            problems.push(format!(
                "release.yml: job {name} waits for {JOB}; only {GATED:?} wait for the linux-arm64 stage"
            ));
        }
    }
    problems
}

/// The value of `key` in the `env:` of the job `name` of `doc`.
fn job_env<'a>(doc: &'a Node, name: &str, key: &str) -> Option<&'a str> {
    text_of(job(doc, name).and_then(|j| entry(j, "env")), key)
}

/// The image of the service `name` of the job `job_name` of `doc`.
fn service_image<'a>(doc: &'a Node, job_name: &str, name: &str) -> Option<&'a str> {
    let service = job(doc, job_name)
        .and_then(|j| entry(j, "services"))
        .and_then(|s| entry(s, name));
    text_of(service, "image")
}

/// What differs between the job of the stage in the release.yml document `release` and the job
/// [`CI_JOB`] of the ci.yml document `ci`: the cargo-nextest version and the Postgres image.
pub fn ci_problems(release: &Node, ci: &Node) -> Vec<String> {
    let mut problems = Vec::new();
    let version = job_env(release, JOB, "NEXTEST_VERSION");
    if version.is_none() || version != job_env(ci, CI_JOB, "NEXTEST_VERSION") {
        problems.push(format!(
            "release.yml: job {JOB} must run the NEXTEST_VERSION of ci.yml's job {CI_JOB}, not {version:?}"
        ));
    }
    let image = service_image(release, JOB, SERVICE);
    if image.is_none() || image != service_image(ci, CI_JOB, SERVICE) {
        problems.push(format!(
            "release.yml: job {JOB} must run the {SERVICE} image of ci.yml's job {CI_JOB}, not {image:?}"
        ));
    }
    problems
}
