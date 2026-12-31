//! The rules of `blackbox.yml` ([`super::blackbox`]), the test on the farm of the black-box
//! suites a release waits for: its name is the one release.yml's `workflow_run` lists; it runs on
//! every push to main and for nothing else; its one job has no `if:` and holds exactly
//! `contents: read` and `id-token: write`; nothing in it lets a red build end green or cancels a
//! commit's run; farm-connect with exactly the variables it is given, none for a VM; the one test
//! of `//:blackbox` through buck2-farm, given the farm's words for booking a VM, after the worker
//! check and with no `if:`; one
//! komira commit for the actions and the tool's sources; no other buck2 command; the daemon's stop
//! after the test; and the root BUCK's `//:blackbox`, the suites the test runs, with its VM test
//! only where the farm books VMs. Each rule is shown to
//! refuse its defect by putting it into the committed file and reading the problems the lint
//! reports.

use super::blackbox::{
    BUILD_ARGS, DOWN_IF, FARM_PATH_IF, FILE, IF_PROBLEM, JOB, LOCAL_RUN, NAME, ON_PROBLEM,
    ORDER_PROBLEM, PERMISSIONS_PROBLEM, PINS_PROBLEM, RUNNER_TIMEOUT, TARGET, VM_PROPERTIES_ARG,
    build_problem, connect_problem, down_problem, key_problem, kill_problem, name_problem,
    outside_problem, target_problem, target_problems, tool_problem,
};
use super::expr::{Context, holds};
use super::lint::{ID_TOKEN_ALLOWED, entries, entry, lint};
use super::release::REQUIRED_WORKFLOWS;
use super::release::{job, steps, text_of};
use super::yaml;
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
/// The `if:` line of each step of the farm path.
const FARM_LINE: &str = "        if: ${{ vars.RELEASE_FARM_DOWN != 'true' }}\n";
/// The `if:` line of each step of farm-down mode.
const DOWN_LINE: &str = "        if: ${{ vars.RELEASE_FARM_DOWN == 'true' }}\n";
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
    // test target runs no test, so the VM test would never run), the farm's words for a VM dropped
    // (the suite then never holds its VM test) or written in the file (a worker property set
    // committed), the runner's time limit dropped or cut (a VM test killed by buck2's default
    // limit of 600 s before its scenarios end), a second step, or an `if:` that skips the test
    // (the job then ends green without running a test).
    assert_eq!(
        VM_PROPERTIES_ARG,
        "-c buildrules_re.vm_properties=${{ vars.FARM_VM_PROPERTIES }}"
    );
    assert_eq!(RUNNER_TIMEOUT, "-- --timeout 1800");
    assert_eq!(
        BUILD_ARGS,
        format!("test //:blackbox {VM_PROPERTIES_ARG} {RUNNER_TIMEOUT}")
    );
    let args = format!("args: {BUILD_ARGS}\n");
    for to in [
        format!("args: test //:ci {VM_PROPERTIES_ARG} {RUNNER_TIMEOUT}\n"),
        format!("args: build //:blackbox {VM_PROPERTIES_ARG} {RUNNER_TIMEOUT}\n"),
        format!("args: test //:blackbox {RUNNER_TIMEOUT}\n"),
        format!("args: test //:blackbox {VM_PROPERTIES_ARG}\n"),
        format!("args: test //:blackbox {VM_PROPERTIES_ARG} -- --timeout 600\n"),
        format!(
            "args: test //:blackbox -c buildrules_re.vm_properties=lease=vm,image={{image}} {RUNNER_TIMEOUT}\n"
        ),
    ] {
        assert_eq!(problems_with(&args, &to), [build_problem()], "{to}");
    }
    assert_eq!(
        problems_with(
            &format!("{BUILD_STEP}{FARM_LINE}"),
            &format!("{BUILD_STEP}        if: ${{{{ github.ref == 'refs/heads/main' }}}}\n")
        ),
        [build_problem(), down_problem()]
    );
    assert_eq!(
        problems_with(&format!("{BUILD_STEP}{FARM_LINE}"), BUILD_STEP),
        [build_problem(), down_problem()]
    );
    let second = format!(
        "{BUILD_STEP}{FARM_LINE}        timeout-minutes: 150\n        uses: komira-ai/komira/.github/actions/buck2-farm@901015765e514feea45246b4c955a917180eff59\n        with:\n          buck2: ${{{{ runner.temp }}}}/bin/buck2\n          assert-remote: ${{{{ runner.temp }}}}/bin/assert_remote\n          args: build //:ci\n"
    );
    assert_eq!(
        problems_with(BUILD_STEP, &format!("{second}{BUILD_STEP}")),
        [build_problem(), down_problem()]
    );
}

#[test]
fn the_worker_check_comes_between_farm_connect_and_the_build() {
    // Catches: the build run before the job knows buck2 has the farm's workers, or with no
    // worker check at all.
    let workers = "      - name: buck2 has the farm's workers\n        if: ${{ vars.RELEASE_FARM_DOWN != 'true' }}\n        timeout-minutes: 10\n        run: cargo xtask farm-workers --buck2 \"$RUNNER_TEMP/bin/buck2\"\n";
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
    // set, or an input for a VM, which farm-connect does not take (the test is given the farm's
    // words for a VM itself).
    assert_eq!(
        problems_with("tls: ${{ vars.FARM_TLS || 'false' }}\n", "tls: 'true'\n"),
        [connect_problem()]
    );
    let tls = "          tls: ${{ vars.FARM_TLS || 'false' }}\n";
    assert_eq!(
        problems_with(
            tls,
            &format!("{tls}          vm-properties: ${{{{ vars.FARM_VM_PROPERTIES }}}}\n")
        ),
        [connect_problem()]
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
    // tests less than the suites, and hello ships without its run under the real daemon; the VM
    // tests named whatever the farm books (incompatible on a farm that books no VM, so every push
    // run would be red and nothing released) or never; the suite's tests named as plain
    // dependencies (`test_deps`), which `buck2 test` builds and never runs; or
    // //:blackbox_contract, farm-down mode's suite, holding the VM tests (which cannot run off the
    // farm, so every run in the mode would fail), other suites, or no tests to run.
    assert_eq!(target_problems(&root_buck()), Vec::<String>::new());
    let booked = "(BLACKBOX_VM_TESTS if vm_booking_configured() else [])";
    assert!(TARGET.contains("    \"//examples/hello/mojo:hello_vm\",\n"));
    assert!(TARGET.contains(&format!("cargo_tests(\"hostkeeper-contract\") + {booked}")));
    assert!(TARGET.contains("    tests = cargo_tests(\"hostkeeper-contract\"),\n"));
    for (from, to) in [
        (
            "cargo_tests(\"hostkeeper-contract\") + (",
            "cargo_tests(\"hostkeeper-hook\") + (",
        ),
        ("    \"//examples/hello/mojo:hello_vm\",\n", ""),
        (booked, "BLACKBOX_VM_TESTS"),
        (
            booked,
            "([] if vm_booking_configured() else BLACKBOX_VM_TESTS)",
        ),
        (
            "    tests = cargo_tests(\"hostkeeper-contract\") + (",
            "    test_deps = cargo_tests(\"hostkeeper-contract\") + (",
        ),
        ("name = \"blackbox\"", "name = \"black-box\""),
        (
            "    tests = cargo_tests(\"hostkeeper-contract\"),\n",
            "    tests = cargo_tests(\"hostkeeper-contract\") + BLACKBOX_VM_TESTS,\n",
        ),
        (
            "    tests = cargo_tests(\"hostkeeper-contract\"),\n",
            "    test_deps = cargo_tests(\"hostkeeper-contract\"),\n",
        ),
        (
            "    tests = cargo_tests(\"hostkeeper-contract\"),\n",
            "    tests = cargo_tests(\"hostkeeper-hook\"),\n",
        ),
        ("name = \"blackbox_contract\"", "name = \"contract\""),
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

/// Whether the `if:` of a step holds when the repository variable is `value` (`None`: unset).
fn holds_with(condition: &str, value: Option<&str>) -> bool {
    let names = value
        .map(|v| ("vars.RELEASE_FARM_DOWN".to_owned(), v.to_owned()))
        .into_iter()
        .collect();
    let context = Context {
        names,
        cancelled: false,
        failed: false,
    };
    holds(condition, &context).expect("the condition evaluates")
}

#[test]
fn the_default_is_the_farm_path_and_only_exactly_true_is_farm_down_mode() {
    // Catches: a switch that turns on for an unset or empty variable,
    // or for `1`, `yes` or a value with a space (so a typo or a missing variable would send the release's
    // suites to a hosted runner), and a mode whose two halves can both run or both be skipped.
    for value in [
        None,
        Some(""),
        Some("false"),
        Some("1"),
        Some("yes"),
        Some("true "),
    ] {
        assert!(holds_with(FARM_PATH_IF, value), "{value:?}");
        assert!(!holds_with(DOWN_IF, value), "{value:?}");
    }
    // GitHub compares strings without regard to case, so `True` is `true`.
    for value in ["true", "True", "TRUE"] {
        assert!(!holds_with(FARM_PATH_IF, Some(value)), "{value}");
        assert!(holds_with(DOWN_IF, Some(value)), "{value}");
    }
}

#[test]
fn farm_down_mode_changes_exactly_the_five_steps_it_names() {
    // Catches: the mode reaching a step it should not (the checkout, the cache, the Zig steps,
    // the daemon's stop), the farm path losing a step with the variable unset (it must run every
    // step it ran before), or the mode skipping the build with nothing to take its place.
    let doc = yaml::load(&committed()).expect("blackbox.yml parses");
    let steps = steps(job(&doc, JOB));
    let name_of = |s: &yaml::Node| text_of(Some(s), "name").unwrap_or("(unnamed)").to_owned();
    let mut farm_only = Vec::new();
    let mut down_only = Vec::new();
    for step in steps {
        let Some(condition) = text_of(Some(step), "if").filter(|c| c.contains("RELEASE_FARM_DOWN"))
        else {
            continue;
        };
        match (
            holds_with(condition, None),
            holds_with(condition, Some("true")),
        ) {
            (true, false) => farm_only.push(name_of(step)),
            (false, true) => down_only.push(name_of(step)),
            other => panic!("{}: runs {other:?} in the two modes", name_of(step)),
        }
    }
    assert_eq!(
        farm_only,
        [
            "Connect to the farm",
            "buck2 has the farm's workers",
            "buck2 test //:blackbox on the farm, local 0"
        ]
    );
    assert_eq!(
        down_only,
        [
            "Say that the suites run on this runner, not on the farm",
            "buck2 test //:blackbox_contract on this runner, farm-down mode"
        ]
    );
    // The job itself, its permissions and its triggers do not depend on the variable.
    let job = job(&doc, JOB).expect("the job");
    assert!(entry(job, "if").is_none());
    assert!(
        entries(&doc)
            .iter()
            .filter(|(k, _)| k.as_str() != Some("jobs"))
            .all(|(_, v)| v.as_str().is_none_or(|t| !t.contains("RELEASE_FARM_DOWN")))
    );
}

#[test]
fn the_mode_tests_the_contract_suites_locally_and_says_the_vm_test_did_not_run() {
    // Catches: the local test changed to another target (the whole //:blackbox, whose VM test
    // cannot be booked off the farm, so every run in the mode would fail; or a target that is not
    // the contract suites), to a build (which runs no test), to a mode that is not local, or to a
    // remote one (the run would pass without running the suites on this runner); and a summary
    // that does not say the suites ran on a hosted runner and not the farm, or that hides that the
    // VM test did not run.
    assert_eq!(
        LOCAL_RUN,
        "\"$RUNNER_TEMP/bin/buck2\" test -c buildrules_re.mode=local //:blackbox_contract"
    );
    let local = "        run: '\"$RUNNER_TEMP/bin/buck2\" test -c buildrules_re.mode=local //:blackbox_contract'\n";
    for to in [
        "        run: '\"$RUNNER_TEMP/bin/buck2\" test -c buildrules_re.mode=local //:blackbox'\n",
        "        run: '\"$RUNNER_TEMP/bin/buck2\" test -c buildrules_re.mode=local //:ci'\n",
        "        run: '\"$RUNNER_TEMP/bin/buck2\" build -c buildrules_re.mode=local //:blackbox_contract'\n",
        "        run: '\"$RUNNER_TEMP/bin/buck2\" test //:blackbox_contract'\n",
        "        run: '\"$RUNNER_TEMP/bin/buck2\" test -c buildrules_re.mode=remote //:blackbox_contract'\n",
    ] {
        let found = problems_with(local, to);
        assert!(found.contains(&down_problem()), "{to}: {found:?}");
    }
    let says = "farm-down mode: the contract suites of the black-box tests (buck2 test //:blackbox_contract) ran on a GitHub-hosted runner with local execution, not on the farm, and the VM test of the Mojo hello did not run.";
    for to in [
        "the black-box suites ran.",
        "farm-down mode: the contract suites of the black-box tests (buck2 test //:blackbox_contract) ran on a GitHub-hosted runner with local execution, not on the farm.",
    ] {
        assert_eq!(problems_with(says, to), [down_problem()], "{to}");
    }
}

#[test]
fn the_variable_is_named_nowhere_else() {
    // Catches: the switch widened beyond its five steps: another step under it, the variable in
    // a step's `env:` or `with:`, on the job, or the two halves' conditions changed.
    let step = "      - run: rustup toolchain install\n        timeout-minutes: 10\n";
    for to in [
        format!("      - run: rustup toolchain install\n        if: {DOWN_IF}\n        timeout-minutes: 10\n"),
        format!("      - run: rustup toolchain install\n        if: {FARM_PATH_IF}\n        timeout-minutes: 10\n"),
        "      - run: rustup toolchain install\n        env:\n          X: ${{ vars.RELEASE_FARM_DOWN }}\n        timeout-minutes: 10\n".to_owned(),
    ] {
        assert_eq!(problems_with(step, &to), [down_problem()], "{to}");
    }
    assert_eq!(
        problems_with(
            JOB_LINE,
            &format!("{JOB_LINE}    env:\n      X: ${{{{ vars.RELEASE_FARM_DOWN }}}}\n")
        ),
        Vec::<String>::new()
            .into_iter()
            .chain([down_problem()])
            .collect::<Vec<_>>()
    );
    for to in [
        "        if: ${{ vars.RELEASE_FARM_DOWN != 'true' || true }}\n",
        "        if: ${{ vars.RELEASE_FARM_DOWN == 'true' }}\n",
    ] {
        let found = problems_with(
            &format!("{BUILD_STEP}{FARM_LINE}"),
            &format!("{BUILD_STEP}{to}"),
        );
        assert!(found.contains(&build_problem()), "{to}: {found:?}");
    }
    // The summary and the local build the other way round, or the local build without its `if:`.
    let found = problems_with(
        &format!("{DOWN_LINE}        timeout-minutes: 150\n"),
        "        timeout-minutes: 150\n",
    );
    assert!(found.contains(&down_problem()), "{found:?}");
}
