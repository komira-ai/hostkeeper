//! The rules of `blackbox.yml` ([`super::blackbox`]), the test on the farm of the black-box
//! suites a release waits for: its name is the one release.yml's `workflow_run` lists; it runs on
//! every push to main and for nothing else; its one job has no `if:` and holds exactly
//! `contents: read` and `id-token: write`; nothing in it lets a red build end green or cancels a
//! commit's run; farm-connect with exactly the variables it is given, the VM booking's among them;
//! the one test of `//:blackbox` through buck2-farm, after the worker check and with no `if:`; one
//! komira commit for the actions and the tool's sources; no other buck2 command; the daemon's stop
//! after the test; and the root BUCK's `//:blackbox`, the suites the test runs. Each rule is shown to
//! refuse its defect by putting it into the committed file and reading the problems the lint
//! reports.

use super::blackbox::{
    BUILD_ARGS, FILE, IF_PROBLEM, JOB, NAME, ON_PROBLEM, ORDER_PROBLEM, PERMISSIONS_PROBLEM,
    PINS_PROBLEM, TARGET, VM_INPUT, build_problem, connect_problem, key_problem, kill_problem,
    name_problem, outside_problem, target_problem, target_problems, tool_problem,
};
use super::lint::{ID_TOKEN_ALLOWED, lint};
use super::release::REQUIRED_WORKFLOWS;
use super::{with_in, workflows};

/// The committed blackbox.yml.
fn committed() -> String {
    workflows()
        .into_iter()
        .find(|(file, _)| file == FILE)
        .expect("blackbox.yml is in the repository")
        .1
}

/// The problems of the committed blackbox.yml with the one occurrence of `from` replaced by `to`.
fn problems_with(from: &str, to: &str) -> Vec<String> {
    lint(FILE, &with_in(&committed(), from, to))
}

/// The root BUCK of the repository.
fn root_buck() -> String {
    let path = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../BUCK");
    std::fs::read_to_string(path).expect("read the root BUCK")
}

/// The test step's first line.
const BUILD_STEP: &str = "      - name: buck2 test //:blackbox on the farm, local 0\n";
/// The job's first line.
const JOB_LINE: &str = "  blackbox:\n    runs-on: ubuntu-24.04\n";

#[test]
fn the_committed_blackbox_yml_passes_every_rule() {
    // Catches: a blackbox.yml that the rules below would refuse, or rules that refuse the file
    // they were written for.
    assert_eq!(lint(FILE, &committed()), Vec::<String>::new());
}

#[test]
fn its_name_is_the_one_release_yml_waits_for() {
    // Catches: the workflow renamed, so that release.yml's `workflow_run` no longer starts when
    // a run of it completes, or release.yml's list without it.
    assert!(REQUIRED_WORKFLOWS.contains(&NAME), "{REQUIRED_WORKFLOWS:?}");
    assert_eq!(
        problems_with("name: blackbox\n", "name: black-box\n"),
        [name_problem()]
    );
}

#[test]
fn it_runs_on_every_push_to_main_and_for_nothing_else() {
    // Catches: a `paths` filter (a commit it skips is never released), another branch, a
    // dispatch (not a push run, which the planner does not read), or a pull request.
    for (from, to) in [
        (
            "    branches: [main]\n",
            "    branches: [main]\n    paths: [crates/**]\n",
        ),
        ("    branches: [main]\n", "    branches: [main, next]\n"),
        ("  push:\n", "  workflow_dispatch:\n  push:\n"),
        (
            "    branches: [main]\n",
            "    branches: [main]\n    tags: ['v*']\n",
        ),
    ] {
        assert_eq!(problems_with(from, to), [ON_PROBLEM], "{to:?}");
    }
    let found = problems_with("  push:\n", "  pull_request:\n  push:\n");
    assert!(found.contains(&ON_PROBLEM.to_owned()), "{found:?}");
}

#[test]
fn the_job_has_no_if_and_exactly_its_two_rights() {
    // Catches: an `if:` on the job (a skipped run leaves its commit unreleased), the token held
    // with another write scope, or the job without `id-token: write` (farm-connect cannot join).
    assert!(ID_TOKEN_ALLOWED.contains(&(FILE, JOB)));
    assert_eq!(
        problems_with(
            JOB_LINE,
            &format!("{JOB_LINE}    if: ${{{{ github.repository == 'komira-ai/hostkeeper' }}}}\n")
        ),
        [IF_PROBLEM]
    );
    assert_eq!(
        problems_with("      id-token: write\n", "      id-token: read\n"),
        [PERMISSIONS_PROBLEM]
    );
    let found = problems_with(
        "      contents: read\n",
        "      contents: read\n      pull-requests: write\n",
    );
    assert!(
        found.contains(&PERMISSIONS_PROBLEM.to_owned())
            && found.contains(&format!(
                "job {JOB}: `pull-requests: write` is not allowed in {FILE}"
            )),
        "{found:?}"
    );
}

#[test]
fn a_red_build_cannot_end_in_a_green_run_nor_a_run_be_cancelled() {
    // Catches: `continue-on-error` on the job or the build step (the run green with the suites
    // red, so the release goes on), or a concurrency group that cancels one commit's run for
    // another's (that commit then has no successful run and is never released).
    assert_eq!(
        problems_with(
            JOB_LINE,
            &format!("{JOB_LINE}    continue-on-error: true\n")
        ),
        [key_problem("continue-on-error")]
    );
    assert_eq!(
        problems_with(
            BUILD_STEP,
            &format!("{BUILD_STEP}        continue-on-error: true\n")
        ),
        [key_problem("continue-on-error")]
    );
    assert_eq!(
        problems_with(
            "permissions: {}\n",
            "permissions: {}\n\nconcurrency:\n  group: blackbox\n  cancel-in-progress: true\n"
        ),
        [key_problem("concurrency")]
    );
}

#[test]
fn the_test_is_the_one_buck2_farm_step_of_blackbox_with_no_if() {
    // Catches: the step testing something else than the suites, only building them (a build of a
    // test target runs no test, so the VM test would never run), a second step, or an `if:` that
    // skips the test (the job then ends green without running a test).
    assert_eq!(BUILD_ARGS, "test //:blackbox");
    assert_eq!(
        problems_with("args: test //:blackbox\n", "args: test //:ci\n"),
        [build_problem()]
    );
    assert_eq!(
        problems_with("args: test //:blackbox\n", "args: build //:blackbox\n"),
        [build_problem()]
    );
    assert_eq!(
        problems_with(
            BUILD_STEP,
            &format!("{BUILD_STEP}        if: ${{{{ github.ref == 'refs/heads/main' }}}}\n")
        ),
        [build_problem()]
    );
    let second = format!(
        "{BUILD_STEP}        timeout-minutes: 150\n        uses: komira-ai/komira/.github/actions/buck2-farm@901015765e514feea45246b4c955a917180eff59\n        with:\n          buck2: ${{{{ runner.temp }}}}/bin/buck2\n          assert-remote: ${{{{ runner.temp }}}}/bin/assert_remote\n          args: build //:ci\n"
    );
    assert_eq!(
        problems_with(BUILD_STEP, &format!("{second}{BUILD_STEP}")),
        [build_problem()]
    );
}

#[test]
fn the_worker_check_comes_between_farm_connect_and_the_build() {
    // Catches: the build run before the job knows buck2 has the farm's workers, or with no
    // worker check at all.
    let workers = "      - name: buck2 has the farm's workers\n        timeout-minutes: 10\n        run: cargo xtask farm-workers --buck2 \"$RUNNER_TEMP/bin/buck2\"\n";
    let moved = with_in(&committed(), workers, "");
    let moved = with_in(
        &moved,
        "      # The daemon outlives",
        &format!("{workers}      # The daemon outlives"),
    );
    assert_eq!(lint(FILE, &moved), [ORDER_PROBLEM]);
}

#[test]
fn farm_connect_takes_exactly_the_organisations_variables() {
    // Catches: an input added, changed or dropped, such as a secret or a value a commit could
    // set, or the VM booking dropped (the suite's VM test is then incompatible and the run red)
    // or written in the file (a worker property set committed).
    assert_eq!(
        problems_with("tls: ${{ vars.FARM_TLS || 'false' }}\n", "tls: 'true'\n"),
        [connect_problem()]
    );
    let vm = "          vm-properties: ${{ vars.FARM_VM_PROPERTIES }}\n";
    assert_eq!(problems_with(vm, ""), [connect_problem()]);
    assert_eq!(
        problems_with(
            vm,
            "          vm-properties: lease=vm,image={image},cpus={cpus},memory={memory_gib}\n"
        ),
        [connect_problem()]
    );
    assert_eq!(
        VM_INPUT,
        ("vm-properties", "${{ vars.FARM_VM_PROPERTIES }}")
    );
}

#[test]
fn the_actions_and_the_tools_sources_name_one_komira_commit() {
    // Catches: buck2-farm moved to another commit than farm-connect and the tool's sources, so
    // the action runs a tool of another commit than its own.
    let pinned = "buck2-farm@901015765e514feea45246b4c955a917180eff59";
    assert_eq!(
        problems_with(
            pinned,
            "buck2-farm@0000000000000000000000000000000000000000"
        ),
        [PINS_PROBLEM]
    );
}

#[test]
fn the_tool_is_built_from_komiras_sources_before_the_build() {
    // Catches: the tool checked out somewhere else than buck-out/komira (where the job's own
    // xtask could be overwritten), or not built.
    let found = problems_with("path: buck-out/komira\n", "path: komira\n");
    assert!(found.contains(&tool_problem()), "{found:?}");
    assert_eq!(
        problems_with("build-exe -OReleaseSafe", "build-exe -OReleaseFast"),
        [tool_problem()]
    );
}

#[test]
fn no_buck2_runs_outside_buck2_farm_and_the_daemon_stops_after_the_build() {
    // Catches: a buck2 build outside the action (no watchdog, no `local: 0` check), or the
    // daemon's stop dropped or run only when the job went well.
    let run = "\"$RUNNER_TEMP/bin/buck2\" test //:blackbox";
    assert_eq!(
        problems_with(
            "      # The daemon outlives",
            &format!(
                "      - run: '{run}'\n        timeout-minutes: 150\n      # The daemon outlives"
            )
        ),
        [outside_problem(run)]
    );
    assert_eq!(
        problems_with(
            "        if: ${{ always() && steps.buck2-check.outcome == 'success' }}\n",
            "        if: ${{ success() }}\n"
        ),
        [kill_problem()]
    );
}

#[test]
fn the_blackbox_target_tests_the_contract_suites_and_the_mojo_hello_in_a_vm() {
    // Catches: //:blackbox pointed at fewer suites (the contract's alone, the VM test dropped, a
    // single test target, nothing), renamed, or defined twice, so the run a release waits for
    // tests less than the suites, and hello ships without its run under the real daemon; or the
    // suite's tests named as plain dependencies (`test_deps`), which `buck2 test` builds and never
    // runs.
    assert_eq!(target_problems(&root_buck()), Vec::<String>::new());
    assert!(TARGET.contains("cargo_tests(\"hostkeeper-contract\")"));
    assert!(TARGET.contains("\"//examples/hello/mojo:hello_vm\","));
    for (from, to) in [
        (
            "cargo_tests(\"hostkeeper-contract\")",
            "cargo_tests(\"hostkeeper-hook\")",
        ),
        ("        \"//examples/hello/mojo:hello_vm\",\n", ""),
        ("    tests = cargo_tests(", "    test_deps = cargo_tests("),
        ("name = \"blackbox\"", "name = \"black-box\""),
    ] {
        assert_eq!(
            target_problems(&with_in(&root_buck(), from, to)),
            [target_problem()],
            "{to}"
        );
    }
    assert_eq!(
        target_problems(&format!("{}{TARGET}", root_buck())),
        [target_problem()]
    );
}
