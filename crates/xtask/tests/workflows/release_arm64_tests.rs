//! The rules of the linux-arm64 stage of release.yml ([`super::release_arm64`]): the Linux test
//! suite on the native arm64 runner, for the newest release of a run, after the build. Each rule is
//! shown to refuse its defect by putting it into the committed file, which passes, and reading the
//! exact problems it reports.

use super::lint::lint;
use super::release::{RELEASE_IF, release_rules};
use super::release_arm64::{
    BUILD, CHECKOUT_REF, CI_JOB, FILE, GATED, JOB, RUN, RUNNER, ci_problems, problems,
};
use super::yaml;
use super::{with_in, workflows};

/// The committed workflow `file`.
fn committed(file: &str) -> String {
    workflows()
        .into_iter()
        .find(|(name, _)| name == file)
        .map(|(_, text)| text)
        .unwrap_or_else(|| panic!("{file} is in the repository"))
}

/// The committed release.yml.
fn release() -> String {
    committed(FILE)
}

/// The problems of the stage in `text`.
fn stage(text: &str) -> Vec<String> {
    problems(&yaml::load(text).expect("release.yml parses"))
}

/// The committed release.yml with `from` (once in it) replaced by `to`.
fn release_with(from: &str, to: &str) -> String {
    with_in(&release(), from, to)
}

/// The problems of the stage's job of release.yml `release` against ci.yml `ci`.
fn against_ci(release: &str, ci: &str) -> Vec<String> {
    ci_problems(
        &yaml::load(release).expect("release.yml parses"),
        &yaml::load(ci).expect("ci.yml parses"),
    )
}

/// The head of the job up to its permissions, once in the file.
fn head() -> String {
    format!(
        "  {JOB}:\n    needs: [plan, newest]\n    if: {RELEASE_IF}\n    runs-on: {RUNNER}\n    permissions:\n      contents: read\n"
    )
}

/// The `if:` of the jobs that run for a release of main, without its `${{ }}`.
const P: &str = "needs.plan.outputs.release == 'true' && github.ref == 'refs/heads/main'";

/// The one problem `what` of the job.
fn says(what: &str) -> String {
    format!("release.yml: job {JOB} {what}")
}

/// The step that runs the tests, once in the file.
const RUN_STEP: &str = "        run: cargo nextest run --workspace --locked --no-fail-fast --partition hash:${{ matrix.shard }}/2\n";

/// The name of the step that runs the tests, once in the file.
const RUN_NAME: &str = "      - name: Run this shard's half of the tests of the workspace\n";

/// The strategy of the job, once in the file.
const STRATEGY: &str =
    "    strategy:\n      fail-fast: false\n      matrix:\n        shard: [1, 2]\n";

/// The step that builds the tests, once in the file.
const BUILD_STEP: &str = "        run: cargo nextest run --workspace --locked --no-run\n";

#[test]
fn the_release_has_the_linux_arm64_stage_and_it_passes_every_rule() {
    // Catches: a rule of the stage that refuses the committed job, or the job gone from the file
    // (each rule below would then pass on nothing).
    let text = release();
    assert!(text.contains(&head()), "release.yml has no job {JOB}");
    assert!(text.contains(RUN_STEP) && text.contains(BUILD_STEP));
    assert_eq!(stage(&text), Vec::<String>::new());
    assert_eq!(lint(FILE, &text), Vec::<String>::new());
    assert_eq!(release_rules(FILE, &text), Vec::<String>::new());
    assert_eq!(
        against_ci(&text, &committed("ci.yml")),
        Vec::<String>::new()
    );
}

#[test]
fn the_job_on_another_runner_under_another_condition_or_at_another_commit_is_refused() {
    // Catches: a stage that tests on x86_64 (or on a runner whose image moves under it) and so
    // proves nothing about arm64, skips for a release it should test (another `if:`), waits for
    // other jobs, or tests another commit than the release's.
    let head = head();
    for (to, want) in [
        (
            head.replace(RUNNER, "ubuntu-24.04"),
            format!("must run on {RUNNER}"),
        ),
        (
            head.replace(RUNNER, "ubuntu-latest"),
            format!("must run on {RUNNER}"),
        ),
        (
            head.replace(RUNNER, "ubuntu-22.04-arm"),
            format!("must run on {RUNNER}"),
        ),
        (
            head.replace("[plan, newest]", "[plan, newest, publish]"),
            "must need exactly [\"newest\", \"plan\"]".to_owned(),
        ),
        (
            head.replace("[plan, newest]", "[plan]"),
            "must need exactly [\"newest\", \"plan\"]".to_owned(),
        ),
        (
            head.replace(RELEASE_IF, "${{ true }}"),
            format!("needs the exact `if: {RELEASE_IF}`"),
        ),
    ] {
        assert_eq!(stage(&release_with(&head, &to)), [says(&want)], "{to}");
    }
    let checkout = format!(
        "          ref: {CHECKOUT_REF}\n          persist-credentials: false\n      # The machine the tests run on"
    );
    let unpinned = release_with(
        &checkout,
        "          persist-credentials: false\n      # The machine the tests run on",
    );
    let want = says(&format!(
        "must check out the commit of the release once (`ref: {CHECKOUT_REF}`)"
    ));
    assert_eq!(stage(&unpinned), std::slice::from_ref(&want));
    let twice = release_with(
        "      - name: uname\n",
        "      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n      - name: uname\n",
    );
    assert_eq!(stage(&twice), [want]);
}

#[test]
fn the_job_with_a_write_scope_an_environment_a_secret_or_a_way_to_pass_red_is_refused() {
    // Catches: the job, which runs the repository's code, given the rights of a publishing job (a
    // write scope, an environment with its secrets and cloud role, a secret or the token); a
    // container or outputs it is not held to; another service; and `continue-on-error` on the job
    // or a step, which would let a failing arm64 test end green.
    let head = head();
    for (added, want) in [
        (
            "      id-token: write\n",
            "must hold `contents: read` alone",
        ),
        ("      actions: read\n", "must hold `contents: read` alone"),
        (
            "    environment: apt-publish\n",
            "must not have `environment`",
        ),
        (
            "    container: rust@sha256:f9a7b9ebf6f56201f949db745e47bc423c0f0f8294bafe991cc10bf74b029657\n",
            "must not have `container`",
        ),
        (
            "    outputs:\n      passed: 'true'\n",
            "must not have `outputs`",
        ),
        (
            "    continue-on-error: true\n",
            "must not have `continue-on-error`",
        ),
    ] {
        let found = stage(&release_with(&head, &format!("{head}{added}")));
        assert_eq!(found, [says(want)], "{added}");
    }
    let wrote = release_with(&head, &head.replace("contents: read", "contents: write"));
    assert_eq!(stage(&wrote), [says("must hold `contents: read` alone")]);
    for token in ["${{ secrets.APT_GPG_PRIVATE_KEY }}", "${{ github.token }}"] {
        let found = stage(&release_with(
            "      NEXTEST_VERSION: 0.9.146\n",
            &format!("      NEXTEST_VERSION: 0.9.146\n      KEY: {token}\n"),
        ));
        assert_eq!(
            found,
            [says(&format!("names a secret or the token (`{token}`)"))],
            "{token}"
        );
    }
    let passes_red = release_with(
        RUN_STEP,
        &format!("{RUN_STEP}        continue-on-error: true\n"),
    );
    assert_eq!(
        stage(&passes_red),
        [says("must not let a step fail with `continue-on-error`")]
    );
    let services = "    services:\n      postgres:\n";
    let renamed = release_with(services, "    services:\n      db:\n");
    assert_eq!(
        stage(&renamed),
        [says("must have the one service postgres, not [\"db\"]")]
    );
    let image = "        image: postgres:16@sha256:f9a7b9ebf6f56201f949db745e47bc423c0f0f8294bafe991cc10bf74b029657\n";
    let second = release_with(
        image,
        &format!(
            "{image}      redis:\n        image: redis@sha256:f9a7b9ebf6f56201f949db745e47bc423c0f0f8294bafe991cc10bf74b029657\n"
        ),
    );
    assert_eq!(
        stage(&second),
        [says(
            "must have the one service postgres, not [\"postgres\", \"redis\"]"
        )]
    );
}

#[test]
fn the_job_runs_in_exactly_two_shards_with_no_fail_fast() {
    // Catches: a half of the tests that no shard runs (one shard, or a third shard the partition
    // does not make), a shard's failure that cancels the other (fail-fast), another matrix value
    // that runs the suite twice, and the matrix gone.
    let want = says(
        "must run in the shards [\"1\", \"2\"] of `strategy.matrix.shard`, with `fail-fast: false` and nothing else",
    );
    for to in [
        STRATEGY.replace("[1, 2]", "[1]"),
        STRATEGY.replace("[1, 2]", "[1, 2, 3]"),
        STRATEGY.replace("[1, 2]", "[2, 1]"),
        STRATEGY.replace("fail-fast: false", "fail-fast: true"),
        STRATEGY.replace("      fail-fast: false\n", ""),
        STRATEGY.replace(
            "        shard: [1, 2]\n",
            "        shard: [1, 2]\n        arch: [arm64]\n",
        ),
        STRATEGY.replace(
            "      matrix:\n        shard: [1, 2]\n",
            "      matrix:\n        shard: 1\n",
        ),
        format!("{STRATEGY}      max-parallel: 1\n"),
        String::new(),
    ] {
        assert_eq!(
            stage(&release_with(STRATEGY, &to)),
            std::slice::from_ref(&want),
            "{to}"
        );
    }
}

#[test]
fn the_job_must_build_and_run_every_test_of_the_workspace_and_no_other_test_step() {
    // Catches: an arm64 run of fewer tests than x86_64 runs: a crate, a test or a filter left out
    // (`-p`, `--exclude`, `-E`), a run that stops at the first failure, the build or the run step
    // missing, doubled or swapped, and a second test step beside them.
    let want = |tests: &[&str]| {
        says(&format!(
            "must build the tests with `{BUILD}`, then run them with `{RUN}`, and run no other test step, not {tests:?}"
        ))
    };
    for to in [
        "cargo nextest run -p hostkeeper --locked --no-fail-fast --partition hash:${{ matrix.shard }}/2",
        "cargo nextest run --workspace --exclude hostkeeper-coordinator --locked --no-fail-fast --partition hash:${{ matrix.shard }}/2",
        "cargo nextest run --workspace --locked --no-fail-fast --partition hash:${{ matrix.shard }}/2 -E 'not test(postgres)'",
        "cargo nextest run --workspace --locked --partition hash:${{ matrix.shard }}/2",
        "cargo nextest run --workspace --locked --no-fail-fast",
        "cargo nextest run --workspace --locked --no-fail-fast --partition hash:${{ matrix.shard }}/3",
        "cargo nextest run --workspace --locked --no-fail-fast --partition hash:1/2",
        "cargo test --workspace --locked --no-fail-fast",
    ] {
        let text = release_with(RUN_STEP, &format!("        run: {to}\n"));
        assert_eq!(stage(&text), [want(&[BUILD, to])], "{to}");
    }
    let no_run = release_with(RUN_STEP, "        run: echo skipped\n");
    assert_eq!(stage(&no_run), [want(&[BUILD])]);
    let no_build = release_with(BUILD_STEP, "        run: echo skipped\n");
    assert_eq!(stage(&no_build), [want(&[RUN])]);
    let swapped = release_with(BUILD_STEP, RUN_STEP);
    let swapped = with_in(
        &swapped,
        &format!("{RUN_NAME}{RUN_STEP}"),
        &format!("{RUN_NAME}{BUILD_STEP}"),
    );
    assert_eq!(stage(&swapped), [want(&[RUN, BUILD])]);
    let extra = release_with(
        RUN_STEP,
        &format!("{RUN_STEP}      - run: cargo test -p xtask --locked\n"),
    );
    assert_eq!(
        stage(&extra),
        [want(&[BUILD, RUN, "cargo test -p xtask --locked"])]
    );
}

#[test]
fn every_testing_chain_waits_for_the_linux_arm64_stage_and_runs_only_when_it_passed() {
    // Catches: a package published before the arm64 tests passed: the first job of a testing
    // chain (apt, rpm, or hello's failing build) that no longer waits for the arm64 job, or that
    // runs whatever the arm64 job concluded (`!cancelled()` or `always()` in its `if:`).
    for gated in GATED {
        let waiting = format!("  {gated}:\n    needs: [plan, newest, {JOB}]\n");
        let removed = release_with(
            &waiting,
            &format!("  {gated}:\n    needs: [plan, newest]\n"),
        );
        assert_eq!(
            stage(&removed),
            [format!(
                "release.yml: job {gated} must wait for {JOB}: no package is published before the arm64 tests pass"
            )],
            "{gated}"
        );
        let found = release_rules(FILE, &removed);
        assert!(
            found
                .iter()
                .any(|p| p.starts_with(&format!("release.yml: job {gated} needs ["))),
            "{gated}: {found:?}"
        );
        let text = release();
        let at = text.find(&waiting).expect("the gated job") + waiting.len();
        let condition = &text[at..at + text[at..].find('\n').expect("its if")];
        assert_eq!(condition, format!("    if: ${{{{ {P} }}}}"), "{gated}");
        for status in ["!cancelled()", "always()"] {
            let ran_anyway = with_in(
                &text,
                &format!("{waiting}{condition}\n"),
                &format!("{waiting}    if: ${{{{ {status} && {P} }}}}\n"),
            );
            let found = release_rules(FILE, &ran_anyway);
            assert!(
                found
                    .iter()
                    .any(|p| p
                        .starts_with(&format!("release.yml: job {gated} needs the exact `if:"))),
                "{gated} {status}: {found:?}"
            );
        }
    }
}

#[test]
fn no_job_but_the_first_of_each_testing_chain_waits_for_the_linux_arm64_stage() {
    // Catches: arm64 holding more than the package channels: the release's files (publish), the
    // Mac's stage, or the promotion check waiting for the arm64 tests.
    let check = "    needs: [plan, newest, publish, image, testing-apt-write, testing-apt-write-2, testing-apt-write-3, testing-rpm-write, testing-rpm-write-2, testing-rpm-write-3, testing-pkg-upload, check-apt, check-rpm, check-pkg]\n";
    let waiting = check.replace("check-pkg]", &format!("check-pkg, {JOB}]"));
    let only = format!("only {GATED:?} wait for the linux-arm64 stage");
    assert_eq!(
        stage(&release_with(check, &waiting)),
        [format!(
            "release.yml: job promote-check waits for {JOB}; {only}"
        )]
    );
    let publish = "  publish:\n    needs: [plan, verify]\n";
    let held = release_with(
        publish,
        &format!("  publish:\n    needs: [plan, verify, {JOB}]\n"),
    );
    assert_eq!(
        stage(&held),
        [format!("release.yml: job publish waits for {JOB}; {only}")]
    );
    let mac = "  macos-test:\n    needs: [plan, newest, mojo-macos]\n";
    let held = release_with(
        mac,
        &format!("  macos-test:\n    needs: [plan, newest, mojo-macos, {JOB}]\n"),
    );
    assert_eq!(
        stage(&held),
        [format!(
            "release.yml: job macos-test waits for {JOB}; {only}"
        )]
    );
}

#[test]
fn the_job_gone_is_refused_by_the_list_of_jobs() {
    // Catches: the stage removed from the file, or renamed out of the rules that hold it, with
    // the release still green.
    let text = release();
    let at = text.find(&format!("  {JOB}:\n")).expect("the job");
    let end = at
        + text[at..]
            .find("  # INSTALL CHECKS")
            .expect("the next section");
    let removed = with_in(&text, &text[at..end], "");
    assert_eq!(stage(&removed), Vec::<String>::new());
    let found = release_rules(FILE, &removed);
    assert!(
        found
            .iter()
            .any(|p| p.starts_with("release.yml: jobs are [")),
        "{found:?}"
    );
    let renamed = release_with(&format!("  {JOB}:\n"), "  linux-arm64-tests:\n");
    let found = release_rules(FILE, &renamed);
    assert!(
        found
            .iter()
            .any(|p| p.starts_with("release.yml: jobs are [")),
        "{found:?}"
    );
    assert!(
        found
            .iter()
            .any(|p| p.starts_with("release.yml: job linux-arm64-tests builds")),
        "{found:?}"
    );
}

#[test]
fn the_job_runs_ci_ymls_nextest_and_postgres() {
    // Catches: the two platforms' suites drifting apart: another cargo-nextest version on arm64
    // than on x86_64, another Postgres image, or either left out, so that the arm64 run is not the
    // run of the same tests against the same server.
    let ci = committed("ci.yml");
    let release = release();
    let version = "      NEXTEST_VERSION: 0.9.146\n";
    let image = "        image: postgres:16@sha256:f9a7b9ebf6f56201f949db745e47bc423c0f0f8294bafe991cc10bf74b029657\n";
    let other_version = with_in(&release, version, "      NEXTEST_VERSION: 0.9.145\n");
    assert_eq!(
        against_ci(&other_version, &ci),
        [format!(
            "release.yml: job {JOB} must run the NEXTEST_VERSION of ci.yml's job {CI_JOB}, not Some(\"0.9.145\")"
        )]
    );
    let no_version = with_in(&release, version, "");
    assert_eq!(
        against_ci(&no_version, &ci),
        [format!(
            "release.yml: job {JOB} must run the NEXTEST_VERSION of ci.yml's job {CI_JOB}, not None"
        )]
    );
    let other_image = with_in(
        &release,
        image,
        "        image: postgres:17@sha256:f9a7b9ebf6f56201f949db745e47bc423c0f0f8294bafe991cc10bf74b029657\n",
    );
    assert_eq!(
        against_ci(&other_image, &ci),
        [format!(
            "release.yml: job {JOB} must run the postgres image of ci.yml's job {CI_JOB}, not Some(\"postgres:17@sha256:f9a7b9ebf6f56201f949db745e47bc423c0f0f8294bafe991cc10bf74b029657\")"
        )]
    );
    let ci_moved = with_in(
        &ci,
        "      NEXTEST_VERSION: 0.9.146\n",
        "      NEXTEST_VERSION: 0.9.147\n",
    );
    assert_eq!(
        against_ci(&release, &ci_moved),
        [format!(
            "release.yml: job {JOB} must run the NEXTEST_VERSION of ci.yml's job {CI_JOB}, not Some(\"0.9.146\")"
        )]
    );
    let ci_renamed = with_in(&ci, "  test-shard:\n", "  shard:\n");
    assert_eq!(against_ci(&release, &ci_renamed).len(), 2);
}
