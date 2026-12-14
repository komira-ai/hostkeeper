//! The rules of `blackbox.yml` ([`FILE`]): `buck2 test //:blackbox` on the build farm for every
//! push to main, the run a release waits for (REQUIRED_WORKFLOWS of
//! crates/xtask/src/release/contract.rs, and release.yml's `workflow_run`, [`super::release`]).
//!
//! It reaches the farm as `farm.yml` does ([`super::farm`]): its one job [`JOB`] holds
//! `id-token: write` for komira's farm-connect alone ([`super::lint`] allows that scope to this
//! job, which runs for no pull request), the file pins farm-connect and buck2-farm by commit with
//! no version comment (as `farm.yml` may), and [`super::step_bounds`] gives every step a
//! `timeout-minutes` under the job's. [`problems`] holds the rest, so that the run a release
//! waits for is the test of the suites and cannot pass without it:
//! - its `name:` is [`NAME`], the name release.yml's `workflow_run` lists;
//! - its `on` is exactly `push` to `branches: [main]`: a pull request does not run it (ci.yml is
//!   the pull-request gate), a `paths` filter would leave a commit without a run (never released),
//!   and a dispatched run is not a push run, which is all the planner reads;
//! - its jobs are exactly [`JOB`], on [`super::farm::RUNNER`], with no `if:` (a skipped job is
//!   not a success, and leaves its commit unreleased for ever) and `permissions` exactly
//!   `contents: read` and `id-token: write`;
//! - nothing in the file says `continue-on-error` or `concurrency`: the first would let a red
//!   build end in a green run, the second would cancel one commit's run for another's;
//! - farm-connect is used by exactly one step, whose `with:` is exactly
//!   [`super::farm::CONNECT_INPUTS`] and [`VM_INPUT`], the farm's words for booking a VM, which the
//!   VM test of `//:blackbox` books by;
//! - exactly one step uses buck2-farm, with `args:` [`BUILD_ARGS`] and the pinned buck2 and the
//!   built tool ([`super::farm::farm_inputs`]), and no `if:`; no `run:` names buck2 but
//!   [`super::farm::WORKERS_RUN`] and [`super::farm::KILL_RUN`];
//! - after farm-connect, in this order: the worker check, the test;
//! - the tool is built by exactly one step, [`super::farm::COMPILE_RUN`], from exactly one
//!   checkout of komira's sources ([`super::farm::tool_checkout`]), both before the build;
//!   farm-connect, buck2-farm and that checkout name one komira commit;
//! - one step after the build runs [`super::farm::KILL_RUN`] under exactly
//!   [`super::farm::KILL_IF`].

use std::collections::BTreeMap;

use super::farm::{
    BUCK2_FARM, COMPILE_RUN, CONNECT_INPUTS, FARM_CONNECT, KILL_IF, KILL_RUN, RUNNER, WORKERS_RUN,
    borrowed, checks_out_komira, farm_inputs, is_tool_checkout, names_buck2, only_main, pin,
    positions, run_of, scalar_map, steps, uses_of, with_of,
};
use super::lint::{entries, entry, triggers};
use super::yaml::{Node, Value};

/// The workflow.
pub const FILE: &str = "blackbox.yml";
/// Its `name:`, which release.yml's `workflow_run` lists.
pub const NAME: &str = "blackbox";
/// Its one job.
pub const JOB: &str = "blackbox";
/// The `args:` of its one buck2-farm step: the test of the suites (`buck2 build` of a test target
/// runs no test).
pub const BUILD_ARGS: &str = "test //:blackbox";
/// The farm-connect input of this job beside [`super::farm::CONNECT_INPUTS`]: the organisation's
/// variable that farm-connect writes as `[komira_re] vm_properties`, by which the VM test of
/// `//:blackbox` (`//examples/hello/mojo:hello_vm`) books its VM.
pub const VM_INPUT: (&str, &str) = ("vm-properties", "${{ vars.FARM_VM_PROPERTIES }}");

/// What a [`FILE`] whose `on` is anything else is refused with.
pub const ON_PROBLEM: &str = "blackbox.yml: on must be push to branches [main] alone";
/// What a job whose steps after farm-connect are not in their order is refused with.
pub const ORDER_PROBLEM: &str = "job blackbox: the steps after farm-connect must be, in this order, the worker check and the buck2-farm test of //:blackbox";
/// What a job whose komira pins differ is refused with.
pub const PINS_PROBLEM: &str = "job blackbox: farm-connect, buck2-farm and the checkout of assert_remote's sources must name one komira commit";

/// What a job with an `if:` is refused with.
pub const IF_PROBLEM: &str =
    "job blackbox: no `if:`: a skipped run is not a success, and its commit is never released";
/// What a job whose permissions are not exactly its two is refused with.
pub const PERMISSIONS_PROBLEM: &str =
    "job blackbox: permissions must be exactly contents: read and id-token: write";

/// The target `//:blackbox` in the root BUCK, exactly: the suites, every test of
/// `hostkeeper-contract` and the VM test of the Mojo hello. A change to what it tests changes this
/// and its test.
pub const TARGET: &str = "test_suite(
    name = \"blackbox\",
    tests = cargo_tests(\"hostkeeper-contract\") + [
        \"//examples/hello/mojo:hello_vm\",
    ],
    visibility = [\"PUBLIC\"],
)
";

/// What a root BUCK without [`TARGET`] once is refused with.
pub fn target_problem() -> String {
    format!("BUCK: the target blackbox must be exactly, and once:\n{TARGET}")
}

/// What is wrong with the root BUCK `text`: one line when it does not hold [`TARGET`] once.
pub fn target_problems(text: &str) -> Vec<String> {
    if text.matches(TARGET).count() == 1 {
        Vec::new()
    } else {
        vec![target_problem()]
    }
}

/// The `with:` of the farm-connect step, exactly: [`CONNECT_INPUTS`] and [`VM_INPUT`].
pub fn connect_inputs() -> BTreeMap<&'static str, &'static str> {
    let mut inputs = BTreeMap::from(CONNECT_INPUTS);
    inputs.insert(VM_INPUT.0, VM_INPUT.1);
    inputs
}

/// What a farm-connect step with other inputs is refused with.
pub fn connect_problem() -> String {
    format!(
        "job {JOB}: the farm-connect step's `with:` must be exactly {:?}",
        connect_inputs()
    )
}

/// What a file whose `name:` is not [`NAME`] is refused with.
pub fn name_problem() -> String {
    format!("{FILE}: name must be {NAME}, the name release.yml's workflow_run lists")
}

/// What a job whose buck2-farm steps are not the one build is refused with.
pub fn build_problem() -> String {
    format!(
        "job {JOB}: exactly one step must use {BUCK2_FARM}, with `with:` exactly {:?} and no `if:`",
        farm_inputs(BUILD_ARGS)
    )
}

/// What a job whose tool is not built from komira's sources before the build is refused with.
pub fn tool_problem() -> String {
    format!(
        "job {JOB}: exactly one step must check out assert_remote's sources from komira-ai/komira, and exactly one after it run `{COMPILE_RUN}`, both before the {BUCK2_FARM} step"
    )
}

/// What a job without the daemon's stop after the build is refused with.
pub fn kill_problem() -> String {
    format!(
        "job {JOB}: exactly one step, after the test of //:blackbox, must run `{KILL_RUN}` under exactly `if: {KILL_IF}`"
    )
}

/// What a `run:` that names buck2 and is neither of the two allowed is refused with.
pub fn outside_problem(run: &str) -> String {
    format!("job {JOB}: `{run}` runs buck2 outside {BUCK2_FARM}")
}

/// What a file that names `key` anywhere is refused with.
pub fn key_problem(key: &str) -> String {
    format!(
        "{FILE}: `{key}` is not allowed: the run a release waits for ends red when the build does, and each commit has its own"
    )
}

/// Whether `on` is exactly `push` with `branches: [main]`.
fn push_to_main_only(on: Option<&Node>) -> bool {
    let Some(on) = on.filter(|on| matches!(on.value, Value::Map(_))) else {
        return false;
    };
    triggers(on) == ["push"]
        && entry(on, "push").is_some_and(|push| match entries(push) {
            [(key, branches)] => key.as_str() == Some("branches") && only_main(branches),
            _ => false,
        })
}

/// Whether a key of `node`, at any depth, is `key`.
fn names_key(node: &Node, key: &str) -> bool {
    match &node.value {
        Value::Map(items) => items
            .iter()
            .any(|(k, v)| k.as_str() == Some(key) || names_key(v, key)),
        Value::Seq(items) => items.iter().any(|item| names_key(item, key)),
        Value::Scalar { .. } => false,
    }
}

/// What is wrong with the shape of [`FILE`], the document `doc`.
pub fn problems(doc: &Node) -> Vec<String> {
    let mut problems = Vec::new();
    if entry(doc, "name").and_then(Node::as_str) != Some(NAME) {
        problems.push(name_problem());
    }
    if !push_to_main_only(entry(doc, "on")) {
        problems.push(ON_PROBLEM.to_owned());
    }
    for key in ["continue-on-error", "concurrency"] {
        if names_key(doc, key) {
            problems.push(key_problem(key));
        }
    }
    let jobs = entry(doc, "jobs").map_or(&[][..], entries);
    if !jobs.iter().any(|(name, _)| name.as_str() == Some(JOB)) {
        problems.push(format!("{FILE}: no job {JOB}"));
    }
    for (name, job) in jobs {
        let name = name.as_str().unwrap_or_default();
        if name != JOB {
            problems.push(format!("job {name} is not a job of {FILE}"));
            continue;
        }
        problems.extend(job_problems(job));
    }
    problems
}

/// What is wrong with the job [`JOB`].
fn job_problems(job: &Node) -> Vec<String> {
    let mut problems = Vec::new();
    if entry(job, "runs-on").and_then(Node::as_str) != Some(RUNNER) {
        problems.push(format!("job {JOB}: runs-on must be {RUNNER}"));
    }
    if entry(job, "if").is_some() {
        problems.push(IF_PROBLEM.to_owned());
    }
    let permissions = entry(job, "permissions").and_then(scalar_map);
    let wanted = BTreeMap::from([("contents", "read"), ("id-token", "write")]);
    if permissions.as_ref() != Some(&wanted) {
        problems.push(PERMISSIONS_PROBLEM.to_owned());
    }
    let steps = steps(job);
    let connects = positions(steps, |s| {
        uses_of(s).is_some_and(|u| pin(u, FARM_CONNECT).is_some())
    });
    let inputs = connect_inputs();
    match &connects[..] {
        [only] if with_of(&steps[*only]).as_ref() == Some(&inputs) => {}
        [_] => problems.push(connect_problem()),
        _ => problems.push(format!(
            "job {JOB}: exactly one step must use {FARM_CONNECT}"
        )),
    }
    let farms = positions(steps, |s| {
        uses_of(s).is_some_and(|u| pin(u, BUCK2_FARM).is_some())
    });
    let wanted = farm_inputs(BUILD_ARGS);
    let build = match &farms[..] {
        [only]
            if with_of(&steps[*only]) == Some(borrowed(&wanted))
                && entry(&steps[*only], "if").is_none() =>
        {
            Some(*only)
        }
        _ => {
            problems.push(build_problem());
            None
        }
    };
    if let Some(build) = build {
        let order = [
            connects.first().copied(),
            steps.iter().position(|s| run_of(s) == Some(WORKERS_RUN)),
            Some(build),
        ];
        let in_order =
            order.iter().all(Option::is_some) && order.windows(2).all(|pair| pair[0] < pair[1]);
        if !in_order {
            problems.push(ORDER_PROBLEM.to_owned());
        }
    }
    let checkouts = positions(steps, checks_out_komira);
    let compiles = positions(steps, |s| run_of(s) == Some(COMPILE_RUN));
    let tool_built = match (&checkouts[..], &compiles[..]) {
        ([checkout], [compile]) => {
            is_tool_checkout(FILE, &steps[*checkout])
                && checkout < compile
                && farms.first().is_none_or(|first| compile < first)
        }
        _ => false,
    };
    if !tool_built {
        problems.push(tool_problem());
    }
    let mut commits: Vec<&str> = connects
        .iter()
        .chain(&farms)
        .filter_map(|&i| {
            uses_of(&steps[i])
                .and_then(|u| u.split_once('@'))
                .map(|(_, c)| c)
        })
        .chain(
            checkouts
                .iter()
                .filter_map(|&i| with_of(&steps[i]).and_then(|w| w.get("ref").copied())),
        )
        .collect();
    commits.sort_unstable();
    commits.dedup();
    if commits.len() > 1 {
        problems.push(PINS_PROBLEM.to_owned());
    }
    for run in steps.iter().filter_map(run_of) {
        if names_buck2(run) && ![WORKERS_RUN, KILL_RUN].contains(&run) {
            problems.push(outside_problem(run));
        }
    }
    let kills = positions(steps, |s| run_of(s) == Some(KILL_RUN));
    let stopped = match &kills[..] {
        [kill] => {
            entry(&steps[*kill], "if").and_then(Node::as_str) == Some(KILL_IF)
                && build.is_none_or(|build| build < *kill)
        }
        _ => false,
    };
    if !stopped {
        problems.push(kill_problem());
    }
    problems
}
