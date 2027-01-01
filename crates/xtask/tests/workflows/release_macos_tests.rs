//! The rules of the macOS stage of release.yml ([`super::release_macos`]): the Mac's tests run for
//! the newest release of a run, after the build, and hold back the Mac's installer alone. Each rule
//! is shown to refuse its defect by putting it into the committed file, which passes, and reading
//! the exact problems it reports.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use super::lint::{entries, entry, lint};
use super::privileged_tests::{job_shape_problems, macos_device_targets};
use super::release::{RELEASE_IF, release_rules};
use super::release_macos::{
    BUILT_IF, CHECKOUT_REF, CHMOD_DEVICE, CHMOD_PROGRAMS, DEVICE_JOB, DEVICE_RUN, FILE, JOBS,
    MOJO_ARTIFACT, MOJO_JOB, MOJO_PROGRAMS, NOT_BUILT_IF, NOT_BUILT_SAYS, RUNNER, TEST_JOB,
    crate_problems, problems, run_empty, sign_adhoc, verify_signed,
};
use super::yaml;
use super::{with_in, workflows};

/// The committed release.yml.
fn release() -> String {
    workflows()
        .into_iter()
        .find(|(name, _)| name == FILE)
        .map(|(_, text)| text)
        .unwrap_or_else(|| panic!("{FILE} is in the repository"))
}

/// The problems of the stage in `text`.
fn stage(text: &str) -> Vec<String> {
    problems(&yaml::load(text).expect("release.yml parses"))
}

/// The committed file with `from` (once in it) replaced by `to`.
fn release_with(from: &str, to: &str) -> String {
    with_in(&release(), from, to)
}

/// The head of the job `name` up to its runner, once in the file.
fn head(name: &str) -> String {
    format!(
        "  {name}:\n    needs: [plan, newest, mojo-macos]\n    if: {RELEASE_IF}\n    runs-on: {RUNNER}\n"
    )
}

/// The directories of the workspace crates the manifest `manifest` of the crate in `dir` depends on,
/// through `[dependencies]` and `[build-dependencies]`, on any target (`[target.<cfg>.…]`): a
/// `path` of its own, from `dir`, or `workspace = true` with a `path` in the root's
/// `[workspace.dependencies]` (`workspace`), from `root`. A renamed dependency (`package = ...`)
/// is found by its path all the same.
fn path_dependencies(
    manifest: &toml::Table,
    dir: &Path,
    workspace: &toml::Table,
    root: &Path,
) -> Vec<PathBuf> {
    let kinds = ["dependencies", "build-dependencies"];
    let mut tables: Vec<&toml::Table> = kinds
        .iter()
        .filter_map(|k| manifest.get(*k).and_then(toml::Value::as_table))
        .collect();
    if let Some(targets) = manifest.get("target").and_then(toml::Value::as_table) {
        for target in targets.values() {
            tables.extend(
                kinds
                    .iter()
                    .filter_map(|k| target.get(*k).and_then(toml::Value::as_table)),
            );
        }
    }
    let mut found = Vec::new();
    for (name, dependency) in tables.into_iter().flatten() {
        if let Some(path) = dependency.get("path").and_then(toml::Value::as_str) {
            found.push(dir.join(path));
        } else if dependency.get("workspace").and_then(toml::Value::as_bool) == Some(true) {
            let declared = workspace.get(name);
            if let Some(path) = declared
                .and_then(|d| d.get("path"))
                .and_then(toml::Value::as_str)
            {
                found.push(root.join(path));
            }
        }
    }
    found
}

/// The manifest of the crate (or workspace root) in `dir`.
fn manifest(dir: &Path) -> toml::Table {
    let text = std::fs::read_to_string(dir.join("Cargo.toml")).expect("read a manifest");
    text.parse().expect("a manifest parses")
}

/// The package name of the crate in `dir`.
fn package_name(dir: &Path) -> String {
    manifest(dir)["package"]["name"]
        .as_str()
        .expect("a package name")
        .to_owned()
}

/// The crates the `hostkeeper` and `hello` binaries are built from: the two crates and every
/// workspace crate they depend on, through normal and build dependencies, on any target.
fn mac_crates() -> BTreeSet<String> {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let workspace = manifest(&root)["workspace"]["dependencies"]
        .as_table()
        .expect("the root's [workspace.dependencies]")
        .clone();
    let mut pending = vec![root.join("crates/hostkeeper"), root.join("examples/hello")];
    let mut seen = BTreeSet::new();
    while let Some(dir) = pending.pop() {
        if seen.insert(package_name(&dir)) {
            pending.extend(path_dependencies(&manifest(&dir), &dir, &workspace, &root));
        }
    }
    seen
}

#[test]
fn the_macs_crates_are_found_through_every_shape_of_path_dependency() {
    // Catches: a crate of the Mac's binaries missed by the list's own check, so macos-test stops
    // testing it with the check still green, when it is a build dependency, a dependency of one
    // target only, a renamed one, or one declared through the root's workspace dependencies; and
    // a dev-dependency, or an external crate, counted as one of the Mac's crates.
    let manifest: toml::Table = r#"
[dependencies]
a = { path = "../a" }
external = "1"
[build-dependencies]
b = { path = "../b" }
[target.'cfg(target_os = "macos")'.dependencies]
c = { path = "../c" }
[target.'cfg(unix)'.build-dependencies]
d = { path = "../d" }
renamed = { package = "e", path = "../e" }
[dependencies.f]
workspace = true
[dependencies.g]
workspace = true
[dev-dependencies]
h = { path = "../h" }
"#
    .parse()
    .expect("parses");
    let workspace: toml::Table = r#"
f = { path = "crates/f" }
g = "2"
"#
    .parse()
    .expect("parses");
    let found: BTreeSet<PathBuf> = path_dependencies(
        &manifest,
        Path::new("crates/x"),
        &workspace,
        Path::new("root"),
    )
    .into_iter()
    .collect();
    let want: BTreeSet<PathBuf> = [
        "crates/x/../a",
        "crates/x/../b",
        "crates/x/../c",
        "crates/x/../d",
        "crates/x/../e",
        "root/crates/f",
    ]
    .into_iter()
    .map(PathBuf::from)
    .collect();
    assert_eq!(found, want);
}

#[test]
fn the_release_has_the_macos_stage_and_it_passes_every_rule() {
    // Catches: the Mac's tests missing from the release pipeline (they ran on every pull request
    // before, and a release shipped with no Mac test at all), a stage job renamed away, the stage
    // failing its own rules or any rule of the lint, and macos-test leaving out a crate the Mac's
    // binaries are built from (a crate added to `hostkeeper` or `hello` later).
    let text = release();
    let doc = yaml::load(&text).expect("release.yml parses");
    let jobs: Vec<&str> = entry(&doc, "jobs")
        .map_or(&[][..], entries)
        .iter()
        .filter_map(|(n, _)| n.as_str())
        .collect();
    for job in JOBS {
        assert!(jobs.contains(&job), "release.yml has no job {job}");
    }
    assert_eq!(stage(&text), Vec::<String>::new());
    assert_eq!(lint(FILE, &text), Vec::<String>::new());
    assert_eq!(release_rules(FILE, &text), Vec::<String>::new());
    let crates = mac_crates();
    assert!(crates.contains("hostkeeper-launchd") && crates.contains("hostkeeper-daemon"));
    assert!(
        !crates.contains("hostkeeper-coordinator"),
        "the coordinator is not the Mac's"
    );
    assert!(
        !crates.contains("hostkeeper-ci"),
        "the binary has no `ci` verb: CI runs hk"
    );
    assert_eq!(crate_problems(&text, &crates), Vec::<String>::new());
}

#[test]
fn macos_device_runs_the_macs_privileged_targets_with_one_sudo() {
    // Catches: the device job running other test targets than the files that start with the macOS
    // attribute (a new Mac device test left out, or a Linux one named), a second `sudo`, the
    // build run as root, and the build after the run.
    let targets = macos_device_targets();
    assert_eq!(
        targets,
        BTreeSet::from([
            "device_mac".to_owned(),
            "device_mac_e2e".to_owned(),
            "device_mac_selfupdate".to_owned(),
            "install_macos_pkg".to_owned()
        ])
    );
    // The Mojo device program's own `sudo` (exactly [`DEVICE_RUN`], held by `problems`) is the
    // job's second; the shape of what remains is the Rust device tests' single `sudo`.
    let step = format!(
        "      - name: Run the Mojo launchd device program as root, under launchd\n        if: {BUILT_IF}\n        run: {DEVICE_RUN}\n"
    );
    let doc = yaml::load(&release_with(&step, "")).expect("release.yml parses");
    let device = entry(&doc, "jobs")
        .and_then(|jobs| entry(jobs, DEVICE_JOB))
        .expect("the device job");
    assert_eq!(
        job_shape_problems(device, &targets, None),
        Vec::<String>::new()
    );
    // A second `sudo` beside the Mojo device program's is found by the same shape check.
    let second = release_with(
        &step,
        &format!("{step}      - name: More root\n        run: sudo true\n"),
    );
    let doubled = yaml::load(&second.replace(&step, "")).expect("release.yml parses");
    let two_sudo = entry(&doubled, "jobs")
        .and_then(|jobs| entry(jobs, DEVICE_JOB))
        .expect("the device job");
    assert_eq!(
        job_shape_problems(two_sudo, &targets, None),
        [
            "sudo is named 2 times, not once".to_owned(),
            "2 run as root steps, not one".to_owned()
        ]
    );
    let fewer = BTreeSet::from(["device_mac".to_owned()]);
    let found = job_shape_problems(device, &fewer, None);
    assert_eq!(found.len(), 2, "{found:?}");
    assert!(
        found[0].starts_with("the build step names the test targets"),
        "{found:?}"
    );
}

#[test]
fn a_stage_job_on_another_runner_or_under_another_condition_is_refused() {
    // Catches: a stage that skips for a release it should test (another `if:`), waits for the
    // wrong jobs, runs on a runner that is not the listed macOS image or on Linux, or checks out
    // another commit than the release's.
    let test = head(TEST_JOB);
    let device = head(DEVICE_JOB);
    for (from, to, want) in [
        (
            test.clone(),
            test.replace("macos-15", "macos-14"),
            format!("release.yml: job {TEST_JOB} must run on {RUNNER}"),
        ),
        (
            test.clone(),
            test.replace("macos-15", "macos-latest"),
            format!("release.yml: job {TEST_JOB} must run on {RUNNER}"),
        ),
        (
            device.clone(),
            device.replace("macos-15", "ubuntu-24.04"),
            format!("release.yml: job {DEVICE_JOB} must run on {RUNNER}"),
        ),
        (
            device.clone(),
            device.replace(
                "[plan, newest, mojo-macos]",
                "[plan, newest, mojo-macos, testing-pkg-upload]",
            ),
            format!(
                "release.yml: job {DEVICE_JOB} must need exactly [\"mojo-macos\", \"newest\", \"plan\"]"
            ),
        ),
        (
            test.clone(),
            test.replace(RELEASE_IF, "${{ true }}"),
            format!("release.yml: job {TEST_JOB} needs the exact `if: {RELEASE_IF}`"),
        ),
    ] {
        let found = stage(&release_with(&from, &to));
        assert_eq!(found, [want], "{to}");
    }
    let step = format!(
        "          ref: {CHECKOUT_REF}\n          persist-credentials: false\n      # The system the tests run on"
    );
    let other = release_with(
        &step,
        "          persist-credentials: false\n      # The system the tests run on",
    );
    assert_eq!(
        stage(&other),
        [format!(
            "release.yml: job {TEST_JOB} must check out the commit of the release once (`ref: {CHECKOUT_REF}`)"
        )]
    );
}

#[test]
fn a_stage_job_with_a_write_scope_an_environment_or_a_secret_is_refused() {
    // Catches: the Mac's jobs, which run the repository's code on a macOS runner, given the rights
    // of a publishing job: a write scope, an environment (its secrets and cloud role), a secret or
    // the token.
    let test = head(TEST_JOB);
    let permissions = format!("{test}    permissions:\n      contents: read\n");
    for (added, want) in [
        (
            "    permissions:\n      contents: read\n      id-token: write\n",
            "must hold `contents: read` alone",
        ),
        (
            "    permissions:\n      contents: write\n",
            "must hold `contents: read` alone",
        ),
        (
            "    permissions:\n      contents: read\n      actions: read\n",
            "must hold `contents: read` alone",
        ),
        (
            "    permissions:\n      contents: read\n    environment: apt-publish\n",
            "must not have `environment`",
        ),
    ] {
        let found = stage(&release_with(&permissions, &format!("{test}{added}")));
        assert_eq!(
            found,
            [format!("release.yml: job {TEST_JOB} {want}")],
            "{added}"
        );
    }
    for token in ["${{ secrets.APT_GPG_PRIVATE_KEY }}", "${{ github.token }}"] {
        let found = stage(&release_with(
            &permissions,
            &format!("{permissions}    env:\n      KEY: {token}\n"),
        ));
        assert_eq!(
            found,
            [format!(
                "release.yml: job {TEST_JOB} names a secret or the token (`{token}`)"
            )],
            "{token}"
        );
    }
}

#[test]
fn root_in_release_yml_is_the_device_job_alone() {
    // Catches: the root exception of the device job reaching its neighbour: a `sudo` in the test
    // job, or in any other job of the release, is refused as root outside privileged.yml.
    let run = "        run: cargo test --locked --no-fail-fast -p hello";
    let text = release_with(run, &run.replace("run: cargo", "run: sudo cargo"));
    let found = lint(FILE, &text);
    assert_eq!(found.len(), 1, "{found:?}");
    assert!(
        found[0].starts_with(&format!(
            "job {TEST_JOB}: privileged outside privileged.yml and net-install.yml (`sudo cargo test"
        )),
        "{found:?}"
    );
    let other = release_with(
        "      - name: Compile xtask\n        run: cargo xtask --help\n      - name: Decide whether the release in testing is promoted\n",
        "      - name: Compile xtask\n        run: sudo cargo xtask --help\n      - name: Decide whether the release in testing is promoted\n",
    );
    let found = lint(FILE, &other);
    assert!(
        found
            .iter()
            .any(|p| p.starts_with("job promote-check: privileged outside privileged.yml")),
        "{found:?}"
    );
}

#[test]
fn only_promote_pkg_waits_for_the_macos_stage() {
    // Catches: the Mac holding the release hostage: a job other than promote-pkg that waits for a
    // stage job (so a Mac that is red or a macOS runner that never comes would hold the apt and
    // rpm promotions, the coordinator or the desired version), and promote-pkg that stops waiting
    // for the stage or runs when it did not succeed.
    let check = "    needs: [plan, newest, publish, image, testing-apt-write, testing-apt-write-2, testing-apt-write-3, testing-rpm-write, testing-rpm-write-2, testing-rpm-write-3, testing-pkg-upload, check-apt, check-rpm, check-pkg]\n";
    let waiting = check.replace("check-pkg]", "check-pkg, macos-test]");
    assert_eq!(
        stage(&release_with(check, &waiting)),
        [
            "release.yml: job promote-check waits for macos-test; only promote-pkg may wait for the macOS stage"
        ]
    );
    let promote =
        "    needs: [plan, newest, promote-check, testing-pkg-upload, macos-test, macos-device]\n";
    let found = release_rules(
        FILE,
        &release_with(
            promote,
            "    needs: [plan, newest, promote-check, testing-pkg-upload]\n",
        ),
    );
    assert!(
        found
            .iter()
            .any(|p| p.starts_with("release.yml: job promote-pkg needs")),
        "{found:?}"
    );
    let only_one =
        "needs.macos-test.result == 'success' && needs.macos-device.result == 'success' }}";
    let found = release_rules(
        FILE,
        &release_with(only_one, "needs.macos-test.result == 'success' }}"),
    );
    assert!(
        found
            .iter()
            .any(|p| p.starts_with("release.yml: job promote-pkg needs the exact `if:")),
        "{found:?}"
    );
    let ignored = release_with(only_one, "true }}");
    let found = release_rules(FILE, &ignored);
    assert!(
        found
            .iter()
            .any(|p| p.starts_with("release.yml: job promote-pkg needs the exact `if:")),
        "{found:?}"
    );
}

#[test]
fn macos_test_must_test_exactly_the_macs_crates() {
    // Catches: a crate of the Mac left out of the build or the run, a crate added that does not
    // build for macOS (the coordinator), `--workspace` or `--exclude` in place of the list, a run
    // that stops at the first failure, and a build or run step missing or doubled.
    let crates = mac_crates();
    let release = release();
    let want = |start: &str| {
        format!(
            "job macos-test: `{start}` must name exactly the crates {crates:?} with -p, and nothing else"
        )
    };
    let build = "cargo test --locked --no-run";
    let run = "cargo test --locked --no-fail-fast";
    let cases: [(&str, &str, Vec<String>); 4] = [
        ("--no-run -p hello ", "--no-run ", vec![want(build)]),
        (
            "--no-fail-fast -p hello ",
            "--no-fail-fast -p hostkeeper-coordinator -p hello ",
            vec![want(run)],
        ),
        (
            "--no-fail-fast -p hello ",
            "--no-fail-fast --workspace -p hello ",
            vec![want(run)],
        ),
        (
            "--no-fail-fast -p hello ",
            "--no-fail-fast --exclude hostkeeper-coordinator -p hello ",
            vec![want(run)],
        ),
    ];
    for (from, to, wants) in cases {
        assert_eq!(
            crate_problems(&with_in(&release, from, to), &crates),
            wants,
            "{to}"
        );
    }
    // The run without `--no-fail-fast` is no run step; a second build step is one too many.
    assert_eq!(
        crate_problems(
            &with_in(
                &release,
                "--locked --no-fail-fast -p hello ",
                "--locked -p hello "
            ),
            &crates
        ),
        [format!("job macos-test: 0 steps `{run} ...`, not one")]
    );
    let step = "      - name: Run the tests of the Mac's crates\n";
    let doubled = with_in(
        &release,
        step,
        &format!("      - run: {build} -p hello\n{step}"),
    );
    assert_eq!(
        crate_problems(&doubled, &crates),
        [
            format!("job macos-test: 2 steps `{build} ...`, not one"),
            "job macos-test: 3 `cargo test` steps, not two".to_owned(),
        ]
    );
    // Without the job, or with a file that does not parse.
    let renamed = release.replace("\n  macos-test:\n", "\n  macos-gone:\n");
    assert_eq!(crate_problems(&renamed, &crates).len(), 3);
    assert_eq!(crate_problems("on: [unclosed\n", &crates).len(), 1);
}

/// The step of the job whose name line is `name`, as release.yml writes it up to its `run:` line:
/// the name, the `if:` and the run.
fn mojo_step(name: &str, condition: &str, run: &str) -> String {
    format!("      - name: {name}\n        if: {condition}\n        run: {run}\n")
}

/// A Mojo step's command for a program name.
type Command = fn(&str) -> String;

#[test]
fn the_mac_jobs_run_the_mojo_programs_only_as_the_stage_says_and_say_so_when_there_are_none() {
    // Proves: the committed release.yml passes; macos-test, for each program of the release's
    // table, signs its dylibs and itself ad hoc without the hardened runtime, verifies the
    // signatures and runs it with its `run_flag` under an empty environment, each as a one-line step
    // under the Mojo condition and calling no `cargo xtask` verb, macos-device runs the launchd
    // device program with exactly one more `sudo`, and each says why when the farm built none.
    // Catches: a Mojo step that runs where there is no artifact (a farm outage failing the Mac's
    // installer), a signing with the hardened runtime or for another directory, a step that
    // signs but never verifies or runs, a program that is checked but never made executable, a
    // root run of another program, and a Mac job that skips the Mojo programs without saying so.
    assert_eq!(stage(&release()), Vec::<String>::new());
    let steps: [(&str, Command); 3] = [
        (
            "Sign the Mojo {} ad hoc, without the hardened runtime",
            sign_adhoc,
        ),
        ("Verify the signature of the Mojo {}", verify_signed),
        ("Run the Mojo {} under an empty environment", run_empty),
    ];
    for name in MOJO_PROGRAMS {
        for (title, command) in steps {
            let run = command(name);
            let check = mojo_step(&title.replace("{}", name), BUILT_IF, &run);
            let line = format!("        run: {run}\n");
            let want = [format!(
                "release.yml: job {TEST_JOB} must run `{run}` once, under `if: {BUILT_IF}`"
            )];
            let unconditioned = release_with(&check, &format!("      - run: {run}\n"));
            assert_eq!(stage(&unconditioned), want, "{run} unconditioned");
            let farm_blind = release_with(&check, &check.replace(BUILT_IF, NOT_BUILT_IF));
            assert_eq!(stage(&farm_blind), want, "{run} under the negation");
            let gone = release_with(&check, "");
            assert_eq!(stage(&gone), want, "{run} gone");
            let changed = format!("{run} --options runtime");
            let found = stage(&release_with(&line, &format!("        run: {changed}\n")));
            assert_eq!(
                found,
                [
                    want[0].clone(),
                    format!(
                        "release.yml: job {TEST_JOB} runs `{changed}`, which is none of its Mojo steps"
                    ),
                ],
                "{run} with another flag"
            );
        }
    }
    let chmod = mojo_step(
        "Make the Mojo programs executable (an artifact does not keep a file's mode)",
        BUILT_IF,
        CHMOD_PROGRAMS,
    );
    assert_eq!(
        stage(&release_with(&chmod, "")),
        [format!(
            "release.yml: job {TEST_JOB} must run `{CHMOD_PROGRAMS}` once, under `if: {BUILT_IF}`"
        )]
    );
    let device = mojo_step(
        "Run the Mojo launchd device program as root, under launchd",
        BUILT_IF,
        DEVICE_RUN,
    );
    let chmod_device = mojo_step(
        "Make the Mojo device program executable (an artifact does not keep a file's mode)",
        BUILT_IF,
        CHMOD_DEVICE,
    );
    assert_eq!(
        stage(&release_with(&chmod_device, "")),
        [format!(
            "release.yml: job {DEVICE_JOB} must run `{CHMOD_DEVICE}` once, under `if: {BUILT_IF}`"
        )]
    );
    let want_run = format!(
        "release.yml: job {DEVICE_JOB} must run `{DEVICE_RUN}` once, under `if: {BUILT_IF}`"
    );
    assert_eq!(
        stage(&release_with(&device, "")),
        std::slice::from_ref(&want_run)
    );
    assert_eq!(
        stage(&release_with(
            &device,
            &device.replace(BUILT_IF, "${{ true }}")
        )),
        [want_run]
    );
    let other = release_with(
        &device,
        &device.replace(DEVICE_RUN, "sudo mojo/hostkeeper/hostkeeper"),
    );
    assert_eq!(
        stage(&other),
        [
            format!(
                "release.yml: job {DEVICE_JOB} must run `{DEVICE_RUN}` once, under `if: {BUILT_IF}`"
            ),
            format!(
                "release.yml: job {DEVICE_JOB} runs `sudo mojo/hostkeeper/hostkeeper`, which is none of its Mojo steps"
            ),
        ]
    );
    for job in [TEST_JOB, DEVICE_JOB] {
        let says = mojo_step(
            "Say why no Mojo program is run",
            NOT_BUILT_IF,
            NOT_BUILT_SAYS,
        );
        let want = [format!(
            "release.yml: job {job} must say why no Mojo program is run, once, with `run: {NOT_BUILT_SAYS}` under `if: {NOT_BUILT_IF}`"
        )];
        // The step appears once in each of the two Mac jobs: take the job's own.
        let text = release();
        let at = text.find(&format!("\n  {job}:\n")).expect("the job");
        let step_at = at + text[at..].find(&says).expect("its says step");
        let mut changed = text.clone();
        changed.replace_range(step_at..step_at + says.len(), "");
        assert_eq!(stage(&changed), want, "{job}");
    }
    let download = format!(
        "      - name: Download the Mojo programs the farm built\n        if: {BUILT_IF}\n        uses: actions/download-artifact@3e5f45b2cfb9172054b4087a40e8e0b5a5461e7c # v8.0.1\n        with:\n          name: {MOJO_ARTIFACT}\n          path: mojo\n"
    );
    let text = release();
    let at = text.find("\n  macos-test:\n").expect("the job");
    let download_at = at + text[at..].find(&download).expect("its download");
    let mut tokened = text.clone();
    tokened.insert_str(
        download_at + download.len(),
        "          run-id: 1\n          github-token: x\n",
    );
    assert_eq!(
        stage(&tokened),
        [format!(
            "release.yml: job {TEST_JOB} must download {MOJO_ARTIFACT} into mojo once, with no run id and no token, under `if: {BUILT_IF}`"
        )]
    );
}

#[test]
fn the_mojo_job_that_feeds_the_mac_jobs_is_held_to_its_rights_steps_and_green_outage() {
    // Proves: the Linux job that carries the farm's Mojo programs to the Mac jobs reads the
    // repository and the run list alone, finds the commit's artifacts run, downloads from it with
    // a step that may fail, says why when it did, and uploads for this run; its output says
    // whether it had them.
    // Catches: a download that fails the job on a farm outage (holding the Mac's installer), a
    // job that gives the token a write scope, a missing upload, and an output that is not the
    // download's outcome.
    let who = format!("release.yml: job {MOJO_JOB}");
    let cases: [(&str, &str, String); 6] = [
        (
            "      actions: read\n    outputs:\n      built:",
            "      actions: read\n      id-token: write\n    outputs:\n      built:",
            format!("{who} must hold `contents: read` and `actions: read` alone"),
        ),
        (
            "        id: download\n        continue-on-error: true\n",
            "        id: download\n",
            format!(
                "{who} must have one download of the artifact from the located run, `id: download` with `continue-on-error: true`"
            ),
        ),
        (
            "      built: ${{ steps.download.outcome == 'success' }}\n",
            "      built: ${{ steps.locate.outcome == 'success' }}\n",
            format!(
                "{who} must have the one output `built: ${{{{ steps.download.outcome == 'success' }}}}`"
            ),
        ),
        (
            "        if: ${{ steps.download.outcome != 'success' }}\n",
            "        if: ${{ always() }}\n",
            format!(
                "{who} must have one step that says why there is none, under `if: ${{{{ steps.download.outcome != 'success' }}}}`"
            ),
        ),
        (
            "          path: mojo\n          retention-days: 7\n",
            "          path: mojo\n          retention-days: 90\n",
            format!(
                "{who} must have one upload of the artifact under `if: ${{{{ steps.download.outcome == 'success' }}}}`"
            ),
        ),
        (
            "      - name: Find the successful artifacts run of the commit\n        id: locate\n",
            "      - name: Find the successful artifacts run of the commit\n        id: found\n",
            format!("{who} must have one step `id: locate` that runs `cargo xtask release locate`"),
        ),
    ];
    for (from, to, want) in cases {
        assert_eq!(stage(&release_with(from, to)), [want], "{from:?} -> {to:?}");
    }
}
