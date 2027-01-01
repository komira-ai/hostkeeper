//! The rules of the macOS stage of `release.yml` ([`FILE`]): the Mac's tests, which no pull request
//! runs (AGENTS.md B9; [`super::lint`] refuses a macOS job in every workflow that runs for a pull
//! request), run here, after the build and before the Mac's installer is promoted to stable, for
//! the newest release of a run. Two jobs, [`JOBS`], and the Linux job [`MOJO_JOB`] that brings them
//! the Mojo programs the farm built:
//! - [`TEST_JOB`]: the tests of the crates the `hostkeeper` and `hello` binaries are built from,
//!   as the runner's user ([`crate_problems`] holds the crate list to the binaries' path
//!   dependencies), and, where the farm built the Mojo programs, each program's runnable directory
//!   signed ad hoc, verified and run under an empty environment, each by a one-line step of its own
//!   ([`sign_adhoc`], [`verify_signed`], [`run_empty`]: the xtask this job runs is the release's
//!   own, which may be as old as the floor, so no `cargo xtask` verb is called);
//! - [`DEVICE_JOB`]: the device tests under launchd as root, the one job of the file that runs as
//!   root ([`root_allowed`]); the workflow lint holds its test targets to the files of
//!   `crates/hostkeeper-privileged/tests` that start with the macOS attribute, its single `sudo`
//!   there and its previous-release download (`previous_release.rs`), and, where the farm built
//!   the Mojo programs, one more `sudo`, of exactly [`DEVICE_RUN`];
//! - [`MOJO_JOB`]: on Linux, with `actions: read` for the one token it holds (the Mac jobs hold
//!   none), it downloads the Mojo programs from the artifacts run of the commit and uploads them as
//!   an artifact of this run, which the two Mac jobs download. A farm outage leaves no artifact:
//!   the job succeeds, says so and sets its output `built` false ([`mojo_problems`]).
//!
//! [`problems`] holds each of them to this shape, so that a failure of the Mac holds back the
//! Mac's installer and nothing else:
//! - it needs exactly [`NEEDS`] (the third being [`MOJO_JOB`]) and runs under the release's `if:` ([`RELEASE_IF`]), on the
//!   runner [`RUNNER`], and checks out the commit of the release (`needs.newest.outputs.commit`);
//! - it holds `contents: read` alone, with no environment, no secret and no token;
//! - the job `promote-pkg` waits for both and runs only when both succeeded (the row of
//!   `packages.rs`), and no other job of the file names either as a dependency (the Linux
//!   packages, the coordinator and the fleet's desired version never wait for a Mac).

use std::collections::BTreeSet;

use super::lint::{MACOS_DEVICE_JOB, MACOS_DEVICE_RUNNERS, scalars};
use super::lint::{entries, entry};
use super::release::{RELEASE_IF, job, names, steps, text_of};
use super::yaml::{self, Node, Value};

/// The workflow.
pub const FILE: &str = "release.yml";
/// The job that runs the tests of the Mac's crates, as the runner's user.
pub const TEST_JOB: &str = "macos-test";
/// The job that runs the device tests under launchd, as root.
pub const DEVICE_JOB: &str = MACOS_DEVICE_JOB;
/// The jobs of the macOS stage.
pub const JOBS: [&str; 2] = [TEST_JOB, DEVICE_JOB];
/// The runner of both: a standard hosted arm64 macOS image of a fixed version.
pub const RUNNER: &str = MACOS_DEVICE_RUNNERS[0];
/// The Linux job that brings the Mojo programs of the artifacts run to the Mac's jobs.
pub const MOJO_JOB: &str = "mojo-macos";
/// The artifact of the farm's Mojo programs, in the artifacts run and again in this run.
pub const MOJO_ARTIFACT: &str = "mojo-unsigned-macos-arm64";
/// The directory the Mac jobs download it into.
pub const MOJO_DIR: &str = "mojo";
/// What each job needs, sorted: the Mojo job, the newest release's commit and the plan that said
/// to release.
pub const NEEDS: [&str; 3] = [MOJO_JOB, "newest", "plan"];
/// The `if:` of a Mac job's Mojo step: the artifacts run had the programs.
pub const BUILT_IF: &str = "${{ needs.mojo-macos.outputs.built == 'true' }}";
/// The `if:` of the step that says why there is none.
pub const NOT_BUILT_IF: &str = "${{ needs.mojo-macos.outputs.built != 'true' }}";
/// The Mojo programs [`TEST_JOB`] checks, as the table of the release names them.
pub const MOJO_PROGRAMS: [&str; 4] = ["hostkeeper", "hk", "hello", "hostkeeper-bootstrap"];
/// The one `chmod` of [`TEST_JOB`] (an artifact does not keep a file's mode).
pub const CHMOD_PROGRAMS: &str = "chmod 0755 mojo/hostkeeper/hostkeeper mojo/hk/hk mojo/hello/hello mojo/hostkeeper-bootstrap/hostkeeper-bootstrap";
/// The `chmod` of [`DEVICE_JOB`].
pub const CHMOD_DEVICE: &str = "chmod 0755 mojo/launchd_device/launchd_device";
/// The run as root of [`DEVICE_JOB`]: the launchd device program, which bootstraps a step job
/// through the real launchctl, boots it out, probes its own process and reads the boot id.
pub const DEVICE_RUN: &str = "sudo mojo/launchd_device/launchd_device";

/// The ad hoc signing of the Mojo program `name` in [`TEST_JOB`]: every library of its `lib/` (the
/// runtime's `.dylib`s and its one `.so`, each a Mach-O), then the program, with no
/// `--options runtime` and no entitlement.
pub fn sign_adhoc(name: &str) -> String {
    format!("codesign --force --sign - {MOJO_DIR}/{name}/lib/* {MOJO_DIR}/{name}/{name}")
}

/// The verification of what [`sign_adhoc`] signed.
pub fn verify_signed(name: &str) -> String {
    format!("codesign --verify --strict {MOJO_DIR}/{name}/lib/* {MOJO_DIR}/{name}/{name}")
}

/// The flag a run of the Mojo program `name` passes: `--version`, but `--help` for
/// hostkeeper-bootstrap, which, as the Rust one, has no `--version` (a flag it does not know exits
/// 2; `--help` exits 0). Either way the program starts, so the dynamic loader has taken its
/// libraries.
pub fn run_flag(name: &str) -> &'static str {
    if name == "hostkeeper-bootstrap" {
        "--help"
    } else {
        "--version"
    }
}

/// The run of the Mojo program `name` under an empty environment.
pub fn run_empty(name: &str) -> String {
    format!("env -i {MOJO_DIR}/{name}/{name} {}", run_flag(name))
}

/// What the Mojo job and the Mac jobs say when the farm built none.
pub const NOT_BUILT_SAYS: &str = "echo \"The Mojo programs are not tested because the artifacts run of this commit has none (the farm did not build them, because the variable FARM_ADDRESS of the organisation is not set, the repository is not komira-ai/hostkeeper, or RELEASE_FARM_DOWN is true), as docs/farm.md says of a farm outage.\"";
/// The checkout of the commit of the release.
pub const CHECKOUT_REF: &str = "${{ needs.newest.outputs.commit }}";

/// Whether the job `name` of `file` may run as root: the device job of the macOS stage.
pub fn root_allowed(file: &str, name: &str) -> bool {
    file == FILE && name == DEVICE_JOB
}

/// Whether the job `name` of release.yml is a job of the macOS stage, which builds and tests the
/// repository with `cargo` as a test run and not as a release build.
pub fn is_stage_job(name: &str) -> bool {
    JOBS.contains(&name)
}

/// What is wrong with the macOS stage in the release.yml document `doc`, one line per problem.
pub fn problems(doc: &Node) -> Vec<String> {
    let mut problems = Vec::new();
    for name in JOBS {
        let Some(j) = job(doc, name) else {
            // The list of jobs reports a missing job.
            continue;
        };
        let say = |what: &str| format!("release.yml: job {name} {what}");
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
        for key in [
            "environment",
            "strategy",
            "container",
            "services",
            "outputs",
        ] {
            if entry(j, key).is_some() {
                problems.push(say(&format!("must not have `{key}`")));
            }
        }
        let checkouts: Vec<&Node> = steps(Some(j))
            .iter()
            .filter(|s| {
                text_of(Some(s), "uses").is_some_and(|u| u.starts_with("actions/checkout@"))
            })
            .collect();
        let at_release = checkouts
            .iter()
            .all(|s| text_of(entry(s, "with"), "ref") == Some(CHECKOUT_REF));
        if checkouts.len() != 1 || !at_release {
            problems.push(say(&format!(
                "must check out the commit of the release once (`ref: {CHECKOUT_REF}`)"
            )));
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
        problems.extend(mac_mojo_problems(name, j));
    }
    problems.extend(mojo_problems(doc));
    problems.extend(waiters(doc));
    problems
}

/// The `with:` of `step` as sorted `key=value` pairs.
fn with_pairs(step: &Node) -> Vec<String> {
    let mut pairs: Vec<String> = entry(step, "with")
        .map_or(&[][..], entries)
        .iter()
        .filter_map(|(k, v)| Some(format!("{}={}", k.as_str()?, v.as_str()?)))
        .collect();
    pairs.sort();
    pairs
}

/// Whether `step` is the action `action` (by its name before the pin) with exactly the `with:`
/// pairs `with` (sorted) and the `if:` `condition`, and says nothing of `continue-on-error`.
fn action_is(step: &Node, action: &str, with: &[&str], condition: Option<&str>) -> bool {
    action_matches(step, action, with, condition) && entry(step, "continue-on-error").is_none()
}

/// [`action_is`] without its `continue-on-error` clause: for the one step that must have it
/// (the download of [`MOJO_JOB`], which a farm outage may fail), whose own clause is checked beside.
fn action_matches(step: &Node, action: &str, with: &[&str], condition: Option<&str>) -> bool {
    text_of(Some(step), "uses")
        .and_then(|u| u.split('@').next())
        .is_some_and(|u| u == action)
        && with_pairs(step) == with
        && text_of(Some(step), "if") == condition
}

/// What is wrong with the Mojo steps of the Mac job `name` (`j`): the download of the artifact
/// the Mojo job brought, with no token and no other input, under [`BUILT_IF`]; the one step that
/// says why there is none, under [`NOT_BUILT_IF`]; and, per job, the steps of its own, each run
/// exactly and under [`BUILT_IF`].
fn mac_mojo_problems(name: &str, j: &Node) -> Vec<String> {
    let all = steps(Some(j));
    let say = |what: &str| format!("release.yml: job {name} {what}");
    let mut problems = Vec::new();
    let path = format!("path={MOJO_DIR}");
    let artifact = format!("name={MOJO_ARTIFACT}");
    let downloads = all
        .iter()
        .filter(|s| {
            action_is(
                s,
                "actions/download-artifact",
                &[&artifact, &path],
                Some(BUILT_IF),
            )
        })
        .count();
    if downloads != 1 {
        problems.push(say(&format!(
            "must download {MOJO_ARTIFACT} into {MOJO_DIR} once, with no run id and no token, under `if: {BUILT_IF}`"
        )));
    }
    let runs_of = |run: &str, condition: &str| {
        all.iter()
            .filter(|s| {
                text_of(Some(s), "run") == Some(run)
                    && text_of(Some(s), "if") == Some(condition)
                    && entry(s, "continue-on-error").is_none()
            })
            .count()
    };
    if runs_of(NOT_BUILT_SAYS, NOT_BUILT_IF) != 1 {
        problems.push(say(&format!(
            "must say why no Mojo program is run, once, with `run: {NOT_BUILT_SAYS}` under `if: {NOT_BUILT_IF}`"
        )));
    }
    let wanted: Vec<String> = if name == TEST_JOB {
        std::iter::once(CHMOD_PROGRAMS.to_owned())
            .chain(
                MOJO_PROGRAMS
                    .iter()
                    .flat_map(|p| [sign_adhoc(p), verify_signed(p), run_empty(p)]),
            )
            .collect()
    } else {
        vec![CHMOD_DEVICE.to_owned(), DEVICE_RUN.to_owned()]
    };
    for run in &wanted {
        if runs_of(run, BUILT_IF) != 1 {
            problems.push(say(&format!(
                "must run `{run}` once, under `if: {BUILT_IF}`"
            )));
        }
    }
    // The only Mojo runs: a signing with another flag, a run of another directory, or a root run
    // of a program, is not this job's step.
    for run in all.iter().filter_map(|s| text_of(Some(s), "run")) {
        let mojo = run.contains(MOJO_DIR);
        if mojo && !wanted.iter().any(|w| w == run) && run != NOT_BUILT_SAYS {
            problems.push(say(&format!(
                "runs `{run}`, which is none of its Mojo steps"
            )));
        }
    }
    problems
}

/// What is wrong with [`MOJO_JOB`]: its runner, needs, condition, rights and output, and its
/// steps, which find the artifacts run of the commit, download the farm's Mojo programs from it
/// (a step that may fail, so that a farm outage ends the job green), say why there are none, and
/// upload them again for this run.
fn mojo_problems(doc: &Node) -> Vec<String> {
    let Some(j) = job(doc, MOJO_JOB) else {
        return vec![format!("release.yml: has no job {MOJO_JOB}")];
    };
    let say = |what: &str| format!("release.yml: job {MOJO_JOB} {what}");
    let mut problems = Vec::new();
    if text_of(Some(j), "runs-on") != Some("ubuntu-24.04") {
        problems.push(say("must run on ubuntu-24.04"));
    }
    if names(entry(j, "needs")) != ["newest", "plan"] {
        problems.push(say("must need exactly [\"newest\", \"plan\"]"));
    }
    if text_of(Some(j), "if") != Some(RELEASE_IF) {
        problems.push(say(&format!("needs the exact `if: {RELEASE_IF}`")));
    }
    let permissions: Vec<(&str, &str)> = entry(j, "permissions")
        .map_or(&[][..], entries)
        .iter()
        .filter_map(|(k, v)| Some((k.as_str()?, v.as_str()?)))
        .collect();
    if permissions != [("contents", "read"), ("actions", "read")] {
        problems.push(say("must hold `contents: read` and `actions: read` alone"));
    }
    let built = entry(j, "outputs")
        .map_or(&[][..], entries)
        .iter()
        .filter_map(|(k, v)| Some((k.as_str()?, v.as_str()?)))
        .collect::<Vec<_>>();
    if built != [("built", "${{ steps.download.outcome == 'success' }}")] {
        problems.push(say(
            "must have the one output `built: ${{ steps.download.outcome == 'success' }}`",
        ));
    }
    for key in ["environment", "strategy", "container", "services"] {
        if entry(j, key).is_some() {
            problems.push(say(&format!("must not have `{key}`")));
        }
    }
    let all = steps(Some(j));
    let locate = all
        .iter()
        .filter(|s| {
            text_of(Some(s), "id") == Some("locate")
                && text_of(Some(s), "run")
                    .is_some_and(|r| r.starts_with("cargo xtask release locate "))
        })
        .count();
    let download = all
        .iter()
        .filter(|s| {
            text_of(Some(s), "id") == Some("download")
                && text_of(Some(s), "continue-on-error") == Some("true")
                && action_matches(
                    s,
                    "actions/download-artifact",
                    &[
                        "github-token=${{ github.token }}",
                        &format!("name={MOJO_ARTIFACT}"),
                        &format!("path={MOJO_DIR}"),
                        "run-id=${{ steps.locate.outputs.run-id }}",
                    ],
                    None,
                )
        })
        .count();
    let says = all
        .iter()
        .filter(|s| {
            text_of(Some(s), "run") == Some(NOT_BUILT_SAYS)
                && text_of(Some(s), "if") == Some("${{ steps.download.outcome != 'success' }}")
        })
        .count();
    let uploads = all
        .iter()
        .filter(|s| {
            action_is(
                s,
                "actions/upload-artifact",
                &[
                    "if-no-files-found=error",
                    &format!("name={MOJO_ARTIFACT}"),
                    &format!("path={MOJO_DIR}"),
                    "retention-days=7",
                ],
                Some("${{ steps.download.outcome == 'success' }}"),
            )
        })
        .count();
    for (n, what) in [
        (
            locate,
            "one step `id: locate` that runs `cargo xtask release locate`",
        ),
        (
            download,
            "one download of the artifact from the located run, `id: download` with `continue-on-error: true`",
        ),
        (
            says,
            "one step that says why there is none, under `if: ${{ steps.download.outcome != 'success' }}`",
        ),
        (
            uploads,
            "one upload of the artifact under `if: ${{ steps.download.outcome == 'success' }}`",
        ),
    ] {
        if n != 1 {
            problems.push(say(&format!("must have {what}")));
        }
    }
    problems
}

/// The jobs of release.yml that name a job of the stage in their `needs`, other than the one that
/// is held to wait for them (`promote-pkg`, by its row in `packages.rs`): none may, so a Mac that
/// is red or a macOS runner that never comes holds nothing else back.
fn waiters(doc: &Node) -> Vec<String> {
    let mut problems = Vec::new();
    for (name, j) in entry(doc, "jobs").map_or(&[][..], entries) {
        let name = name.as_str().unwrap_or_default();
        if name == "promote-pkg" || is_stage_job(name) {
            continue;
        }
        for waited in names(entry(j, "needs")).iter().filter(|n| is_stage_job(n)) {
            problems.push(format!(
                "release.yml: job {name} waits for {waited}; only promote-pkg may wait for the macOS stage"
            ));
        }
    }
    problems
}

/// The packages a `cargo test` line names with `-p`.
fn packages(run: &str) -> BTreeSet<&str> {
    let words: Vec<&str> = run.split_whitespace().collect();
    words
        .windows(2)
        .filter(|pair| pair[0] == "-p")
        .map(|pair| pair[1])
        .collect()
}

/// What is wrong with the crates [`TEST_JOB`] of release.yml (`text`) tests, against `want`:
/// other than exactly one step that builds the tests (`cargo test --locked --no-run`) and one that
/// runs them (`cargo test --locked --no-fail-fast`), each naming exactly `want` with `-p` and
/// nothing else (no `--workspace`, no `--exclude`, no other flag).
pub fn crate_problems(text: &str, want: &BTreeSet<String>) -> Vec<String> {
    let doc = match yaml::load(text) {
        Ok(doc) => doc,
        Err(e) => return vec![e],
    };
    let runs: Vec<&str> = match entry(&doc, "jobs")
        .and_then(|jobs| entry(jobs, TEST_JOB))
        .and_then(|job| entry(job, "steps"))
        .map(|s| &s.value)
    {
        Some(Value::Seq(steps)) => steps
            .iter()
            .filter_map(|step| entry(step, "run").and_then(Node::as_str))
            .filter(|run| run.starts_with("cargo test"))
            .collect(),
        _ => Vec::new(),
    };
    let mut problems = Vec::new();
    for start in [
        "cargo test --locked --no-run",
        "cargo test --locked --no-fail-fast",
    ] {
        let found: Vec<&&str> = runs.iter().filter(|r| r.starts_with(start)).collect();
        let [run] = found[..] else {
            problems.push(format!(
                "job {TEST_JOB}: {} steps `{start} ...`, not one",
                found.len()
            ));
            continue;
        };
        let named: BTreeSet<String> = packages(run).into_iter().map(str::to_owned).collect();
        let rest: Vec<&str> = run[start.len()..]
            .split_whitespace()
            .filter(|w| *w != "-p" && !named.contains(*w))
            .collect();
        if named != *want || !rest.is_empty() {
            problems.push(format!(
                "job {TEST_JOB}: `{start}` must name exactly the crates {want:?} with -p, and nothing else"
            ));
        }
    }
    if runs.len() != 2 {
        problems.push(format!(
            "job {TEST_JOB}: {} `cargo test` steps, not two",
            runs.len()
        ));
    }
    problems
}
