//! The rule of the workflows that reach the build farm ([`FILES`]): every job has a
//! `timeout-minutes` of its own, and every step of it one too, a whole number of minutes from 1
//! and under the job's. A connection to the farm can die without a word, and a step without a
//! bound of its own waits on it until the job's limit; with one, a step that hangs ends at its
//! own bound. Each bound is sized from the longest successful run of its step (docs/farm.md,
//! "Time limits"); those numbers are reviewed, not checked here.
//!
//! One exception, named in [`UNCACHED`]: a step that builds a dependency pinned by commit in
//! `.buckconfig` is almost always a cache hit, so its longest successful run says nothing of the
//! run after a bump of that pin, which builds the dependency and its tests from scratch. Its bound
//! is sized from its uncached run instead, and the rule holds it at that floor or above. The
//! exception applies only to a buck2-farm step whose every target is in the pinned `buildrules`
//! cell.
//!
//! `step_bounds_tests.rs` shows each defect refused.

use super::farm::{BUCK2_FARM, pin};
use super::lint::{entries, entry};
use super::yaml::{Node, Value};

/// A step whose bound is sized from its uncached run, at least `floor` minutes.
#[derive(Debug, PartialEq, Eq)]
pub struct Uncached {
    /// The workflow, one of [`FILES`].
    pub file: &'static str,
    /// The job.
    pub job: &'static str,
    /// The step's `name:`.
    pub step: &'static str,
    /// The least bound, in minutes: the measured uncached run and the queue wait seen beside it.
    pub floor: u32,
}

/// The steps sized from their uncached run (docs/farm.md, "Time limits"). The one entry is the
/// build of the `buildrules` command line, which builds buildrules and its tests configured for
/// this repository's platform, so buildrules' own CI never warms those actions: its one
/// successful uncached run took 22.75 min (run 47461275138, the bump of the pin in
/// komira-ai/hostkeeper#653, `Commands: 74 (cached: 29, remote: 45, local: 0)`), and under a
/// full farm its tests were still in the job server's queue when the old bound of 30 min ended
/// the step (run 49108772757, attempts 2 to 5, on the bump of the pin in
/// komira-ai/hostkeeper#678: at least 30 min queued). 22.75 + 30, rounded up: 53.
pub const UNCACHED: [Uncached; 1] = [Uncached {
    file: super::farm::FILE,
    job: "build",
    step: "Build the buildrules command line on the farm, local 0",
    floor: 53,
}];

/// The cell `.buckconfig` pins by commit whose build is sized from its uncached run.
const PINNED_CELL: &str = "buildrules//";

/// The workflows the rule holds: the black-box suites' build on the farm, the farm lane and the
/// macOS build on a farm Mac.
pub const FILES: [&str; 3] = [
    super::blackbox::FILE,
    super::farm::FILE,
    super::mac_farm::FILE,
];

/// A `timeout-minutes` value read as a whole number of minutes from 1, `None` when it is not one
/// (an expression, a fraction, 0, text).
fn minutes(node: &Node) -> Option<u32> {
    let text = entry(node, "timeout-minutes")?.as_str()?;
    text.parse().ok().filter(|m| *m > 0)
}

/// How a step is named in a problem: its `name:`, else its `run:` or `uses:` up to the end of its
/// first line.
fn label(step: &Node) -> &str {
    ["name", "run", "uses"]
        .iter()
        .find_map(|key| entry(step, key).and_then(Node::as_str))
        .and_then(|text| text.lines().next())
        .unwrap_or_default()
}

/// Whether `step` is a buck2-farm step whose `args:` name targets, all of them in
/// [`PINNED_CELL`]: a build of the pinned dependency alone.
fn builds_the_pinned_cell(step: &Node) -> bool {
    let farm = entry(step, "uses")
        .and_then(Node::as_str)
        .and_then(|uses| pin(uses, BUCK2_FARM))
        .is_some();
    let args = entry(step, "with")
        .and_then(|with| entry(with, "args"))
        .and_then(Node::as_str)
        .unwrap_or_default();
    let mut targets = args
        .split_whitespace()
        .filter(|w| w.contains("//"))
        .peekable();
    farm && targets.peek().is_some() && targets.all(|t| t.starts_with(PINNED_CELL))
}

/// One line per job of `doc` without a bound of its own, and per step without one or with one
/// that is not under its job's; and for each step [`UNCACHED`] names in `file`, one line when it
/// is not there, not a build of the pinned cell alone, or bound under its floor.
pub fn problems(file: &str, doc: &Node) -> Vec<String> {
    problems_with(file, doc, &UNCACHED)
}

/// [`problems`] with the exceptions `uncached` in place of [`UNCACHED`].
pub fn problems_with(file: &str, doc: &Node, uncached: &[Uncached]) -> Vec<String> {
    let mut problems = Vec::new();
    for (name, job) in entry(doc, "jobs").map_or(&[][..], entries) {
        let name = name.as_str().unwrap_or_default();
        let bound = minutes(job);
        if bound.is_none() {
            problems.push(format!(
                "job {name}: no `timeout-minutes` of its own, a whole number of minutes from 1"
            ));
        }
        let steps = match entry(job, "steps").map(|s| &s.value) {
            Some(Value::Seq(steps)) => &steps[..],
            _ => &[],
        };
        for (at, step) in steps.iter().enumerate() {
            let who = format!("job {name}: step {} (`{}`)", at + 1, label(step));
            match (minutes(step), bound) {
                (None, _) => problems.push(format!(
                    "{who} has no `timeout-minutes`, a whole number of minutes from 1"
                )),
                (Some(step), Some(job)) if step >= job => problems.push(format!(
                    "{who}: `timeout-minutes: {step}` is not under the job's {job}"
                )),
                _ => {}
            }
        }
    }
    for exception in uncached.iter().filter(|u| u.file == file) {
        problems.extend(uncached_problem(doc, exception));
    }
    problems
}

/// The problem of the step `exception` names in `doc`, if it has one.
fn uncached_problem(doc: &Node, exception: &Uncached) -> Option<String> {
    let Uncached {
        job, step, floor, ..
    } = exception;
    let steps = match entry(doc, "jobs")
        .and_then(|jobs| entry(jobs, job))
        .and_then(|j| entry(j, "steps"))
        .map(|s| &s.value)
    {
        Some(Value::Seq(steps)) => &steps[..],
        _ => &[],
    };
    let Some((at, found)) = steps
        .iter()
        .enumerate()
        .find(|(_, s)| entry(s, "name").and_then(Node::as_str) == Some(*step))
    else {
        return Some(format!(
            "job {job}: no step named `{step}`, which is sized from its uncached run"
        ));
    };
    let who = format!("job {job}: step {} (`{step}`)", at + 1);
    if !builds_the_pinned_cell(found) {
        return Some(format!(
            "{who} is sized from its uncached run, but it is not a {BUCK2_FARM} build of the pinned {PINNED_CELL} cell alone"
        ));
    }
    match minutes(found) {
        Some(bound) if bound < *floor => Some(format!(
            "{who}: `timeout-minutes: {bound}` is under {floor}, its uncached run with a full farm's queue (docs/farm.md, \"Time limits\")"
        )),
        _ => None,
    }
}
