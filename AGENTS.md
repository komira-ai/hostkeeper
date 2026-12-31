# AGENTS.md

The rules every change to this repository is written and reviewed against, by people and coding agents alike. `CLAUDE.md` imports this
file (its one line is `@AGENTS.md`), so every agent reads the same text.

The file has three parts: the shared core, the same text word for word in every repository of the project; the Rust rules, since this
repository's code is Rust; and this repository's own rules. Rules are cited by id.

The shared core is the text between the two marker lines below. `cargo test -p xtask --test agents_md` (in `crates/xtask/tests/agents_md.rs`)
fails when it differs from the checked-in copy `docs/agents/shared_core.md`, when that copy differs from its hash in
`docs/agents/shared_core.sha256`, or when `CLAUDE.md` no longer imports this file; a change to the core changes all three in one pull
request.

<!-- shared-core:begin -->
## 1. Shared core

Severity: BLOCK must be fixed before merge. SHOULD is fixed unless the author gives a reason.

### Tests and coverage

- T1 BLOCK. Every touched package or crate is at least 99% line and 99% branch as measured by the PR check. Aim 100%; never demand above 99. Check: the coverage job table. Fix: add behaviour tests for the uncovered lines and branches.
- T2 SHOULD. Coverage means line and branch percent. Reject claims based on test-file or test-function counts.
- T3 BLOCK. No coverage floor or baseline is lowered or set below 99, and no shared coverage census or shared ratchet file is added. Floors live in each package. Check: diff of floor/baseline files.
- T4 BLOCK. Do not hide code from measurement: no `#[cfg(not(coverage))]`, `#[coverage(off)]`, moving a crate into `exclude`, `test = false` binaries. A `main.rs` only forwards to its library. Check: grep the diff.
- T5 BLOCK. A bug fix ships a test that failed before the fix and is wired in (`#[test]` in the crate; named in `test_srcs` for Mojo). Check: find the test, read it against the pre-fix code, check the PR text says what it asserts.
- T7 BLOCK. Never edit a test green over a capability gap: no weakened or deleted assertions, no tests removed from `test_srcs`, no `tests_known_failing`.
- T8 BLOCK. Tests assert behaviour. The PR body lists tests by name with the behaviour each proves. A "Catches ..." line is allowed; stating the defect caught is SHOULD.
- T9 BLOCK. No mutant bookkeeping in code or PR text: no mutant tables, planted-defect run ids, "seen red" notes, or test names/comments mentioning mutants. Check: grep diff and PR body for `mutant`, `seen red`, `planted defect`.
- T10 BLOCK. Tests never assert timing: no elapsed-time bounds, latency ceilings, or sleeps racing real timeouts. Inject a clock or use explicit progress events. Check: grep for `Instant::now`, `elapsed`, `sleep(`, `perf_counter`, timeout races used as pass/fail.
- T11 BLOCK. Tests are written in the component's own language. No new shell or Python tests (`*_selftest.sh`, `tests/*.sh`, `py_test`), and no growth of existing shell selftests, except for the Python SDK surface. New cases go to a Rust tool with Rust tests.
- T12 BLOCK. Tests are hermetic and deterministic: no network or DNS (use fakes), no hard-coded ports or fixed paths, no shared state between tests, no silent skip (a skip states its reason), no retry-until-green. Use the repo's scratch helpers; tests never touch the host's real service directories.
- T13 SHOULD. Tests cover failure and boundary cases, not only the happy path. A no-leak or redaction test asserts the full message by exact equality.
- T15 BLOCK. A new gate, lint, or check has a negative case that fails on a defect. A warm cached green does not prove a closure change. Describe it as a behaviour test (T9 applies).
- T19 SHOULD. A behaviour change updates goldens and any docs describing it in the same PR; a generator or codegen change moves its goldens in the same PR (BLOCK for codegen).

### Design and change shape

- B8 BLOCK. Formats change additively only: new optional field, record type, oneof case, table, or column-with-default. Reject renumbering, wire renames, removing or re-meaning a shipped field, new required fields, refusing unknown data, or raising a version floor. The PR names the test that runs the previous release on new data and vice versa.
- B20 SHOULD. Do not answer a config mistake with runtime machinery (gates, counters, extra metrics, dry-runs). Fix the config at the source and check it once at deploy. No speculative abstractions or ports without a concrete use case.
- B22 SHOULD. A change touching more than one package, or taking more than a day to reverse, links a design doc. Moving or deleting a package needs the supersession check.
- P7 SHOULD. One subject per PR. Refactors are split from behaviour changes; interfaces land before the code that uses them.
- P10 SHOULD. Docs, headers, and comments describe only what the code does. Flag any doc the diff contradicts or leaves stale (BLOCK when a header contradicts its code).

### CI and workflows

- B9 BLOCK. A PR runs only build and unit tests with coverage. Reject release dry-runs, a `pull_request` trigger on a release workflow, new PR-gate jobs, slow tests in the PR set, and darwin/macOS jobs or targets in per-PR checks. Advisories never block; licences/bans/sources do.
- B10 BLOCK. Workflows: hosted runners only (no self-hosted or paid), actions pinned by commit SHA, no `pull_request_target`, external tools pinned by URL and SHA-256. Workflows are actionlint clean.
- B12 SHOULD. Releases are automatic from main: no manual tag step, and no extra gate that holds a release for a separate verdict.

### PR text and commits

- P1 SHOULD. The title says concretely what changes. No vague words: trustworthy, harden, robust, improve.
- P2 SHOULD. The body leads with the user-facing change (before and after, and what does not change); then a layer-by-layer walk in reading order with the why; then compatibility and failure modes; then tests by name with the behaviour each asserts. Plain language. Suggest a split if part can land alone.
- P3 BLOCK. Commit messages cite issues as `Refs <owner>/<repo>#<n>`, never `Fixes`, `Closes`, `Resolves`. A bare `#12` is SHOULD; name the repo.
- P4 SHOULD. Authors commit under their own identity. A commit written with a model ends with a `Co-authored-by:` trailer naming that model. Repos enforcing DCO: every commit, merge commits included, has a `Signed-off-by:` trailer matching the author email (BLOCK there).
- P5 SHOULD. History is not rewritten: no `fixup!`/`squash!` commits, no force-push, no amend or rebase of pushed commits. A correction is a new commit saying what it corrects.
- P6 BLOCK. The PR contains only paths for its purpose. No `.claude/agent-memory/**`, scratch, logs, `.out` files, or unrelated churn. Check: file list.
- P8 SHOULD. Stacked PRs: the body states the stack and merge order; the base is main at merge time; stacked trains land with merge commits, not squash.
- P9 BLOCK. CI ran on the PR head SHA, not a stale merge ref. Compare the CI run SHA with the head SHA.
- P11 SHOULD. Every number in PR text (tests, callers, PRs, cache percentages) names the query that produced it and separates measured from inferred.

### Secrets and configuration

- S1 BLOCK. No secret, token, key, endpoint address, or worker property set committed. No remote-execution endpoint or `instance_name` committed. Check: grep for URLs with ports, bearer tokens, private keys, `AWS_`/`GOOGLE_` key material, `remote_execution` keys.
- S2 BLOCK. Configuration is passed as flags, not environment variables. Allowed env: platform-set mode markers, secret material, provider-standard credentials (`AWS_*`, `GOOGLE_*`). Check: grep for `getenv`, `std::env::var`, `env::var_os`, `os.environ`; judge each against the three exceptions.
- S3 BLOCK. A diff must not make a cluster write, upload, deploy, or cloud spend executable by default, or run against a staging or production account. Steps only the owner runs are held scripts: dry-run default, never forcing, `bash -n` clean, in the documented location.
- S4 SHOULD. Committed scripts and docs use the workspace scratch directory, not `/tmp`. No `rm -rf` in scripts; use the scratch-removal tool.
<!-- shared-core:end -->

## 2. Rust

hostkeeper is a Cargo workspace of Rust crates; these are the rules of its code. The tool of T11 is a Rust test or a `cargo xtask` verb here.

- R1 BLOCK. `cargo fmt --all --check` and `cargo clippy --workspace --all-targets --locked -- -D warnings` are green. No new `#[allow(...)]`/`#![allow(...)]` without a stated reason.
- R2 BLOCK. No `unsafe`. Enforced by `unsafe_code = "forbid"` in the root `Cargo.toml`, which no crate can lower.
- R3 BLOCK. No new `.unwrap()` or `.expect(` in production paths. Libraries use `thiserror` enums with context; `anyhow` only in binaries; no `Box<dyn Error>` in library signatures.
- R5 BLOCK. External dependencies are declared once, in the root `Cargo.toml`, and used from a member as `name.workspace = true`.
- R6 BLOCK. Dependencies come from crates.io (or pinned sibling-repo revisions) with a permissive licence; `cargo deny` licences, bans, and sources pass. Advisories (RUSTSEC) never block a PR.
- R7 BLOCK. Manifests parse after the merge: no duplicate keys or merge artifacts in changed `Cargo.toml`.
- R8 BLOCK. Crate drift: if main changed anything under a crate this PR touches (`crates/<crate>/`, including src, tests, Cargo files) since CI ran, require main merged and a fresh CI run. Check: `git diff head...main -- crates/<crate>`.
- R9 SHOULD. Minimal public API: small trait bounds, ownership visible in signatures, newtypes, no trait with a single implementation, no speculative abstraction.
- R12 SHOULD. Files stay under 1000 lines; a file already over 1000 lines does not grow.
- T17 SHOULD. Rust coverage: do not rely on tests the PR profile skips; arms of one function covered only by different test binaries or generic instantiations count as missed.

## 3. This repository

- B17 SHOULD. Host updates use one generic updater with per-service update-hook subcommands declared in a root-owned file; no per-roll scripts or per-service logic in the updater.
- B9 BLOCK (this repository). Per-PR checks run on Linux x86_64 alone (`ubuntu-*`, not `*-arm`): no macOS job, no linux-arm64 job and no job on any other platform in a workflow that runs on `pull_request`, with no exception. Those platforms are tested in the beta stage of the release pipeline (`release.yml`), after the build and before that platform's artifact is promoted: the Mac's tests are the jobs `macos-test` (on `macos-15`, as the runner's user, the tests of exactly the crates the `hostkeeper` and `hello` binaries are built from) and `macos-device` (as root under launchd), for the newest release of a run; `promote-pkg` (the macOS installer's pointer) needs both and runs only when both succeeded, and no other job waits for them, so the Linux artifacts, the apt and rpm channels, the coordinator and the desired version are never held by the Mac's stage. linux-arm64's tests are the job `linux-arm64-test` (on `ubuntu-24.04-arm`, the workspace's tests as `ci.yml`'s test shards run them on x86_64), for the newest release of a run, before any deb or rpm of it is published: a release is one version for every architecture in one signed index of each suite, so the first job of each `testing` chain of the package channels (`testing-apt-read`, `testing-rpm-read`, `testing-fail-apt-read`) needs it and runs only when it succeeded, and no other job waits for it; a red arm64 test holds the apt and rpm packages of both architectures, and with them the desired version and the promotions to stable (`promote-check` waits for the writes into `testing`), and is fixed forward like any red test. `pr-device.yml` runs on every pull request, with no paths filter on its trigger, and on every merge group of `main`'s merge queue, and its two checks are required of every pull request and every merge group, each the check of exactly one job that runs on every pull request and every merge group on `ubuntu-24.04`: `privileged` (`privileged.yml`'s job of that name, as root against systemd) and `openrc-device` (`privileged.yml`'s job of that name, as root against OpenRC in an Alpine Linux container). A newer push to a pull request cancels its older run; no merge group's run cancels another. `farm.yml`'s one job `build` (`buck2 build //:ci //:docs //:mojo` on the build farm, through buildrules, its docs rules and komira's Mojo rules, asserting `local: 0`) also runs on every pull request from a branch of this repository, on `ubuntu-24.04`; it is advisory and never required: `ci.yml` stays the gate, because it holds the coverage gate and the tests the farm cannot run (docs/farm.md), and because a farm outage must never block the fix to the farm. `blackbox.yml`'s one job `blackbox` (`buck2 test //:blackbox` on the build farm, through komira's buck2-farm action, asserting `local: 0`: the black-box contract suites and, where the farm books VMs (the organisation's variable `FARM_VM_PROPERTIES`, which the job gives buck2 itself as `-c buildrules_re.vm_properties`; while it is unset the root `BUCK` leaves the VM tests out of `//:blackbox`), the Mojo hello under the real daemon in a VM of the farm; while the repository variable `RELEASE_FARM_DOWN` is `true`, for a farm outage only, `buck2 test //:blackbox_contract`, the contract suites alone, on its runner with local execution, and the run's summary says the VM test did not run) runs on every push to `main` and for nothing else (no pull request, no `paths` filter, no `if:`, no `continue-on-error`, no `concurrency`), on `ubuntu-24.04`, and a release waits for it: no commit is released without a successful push run of it, as of `ci.yml` and `artifacts.yml`, and nothing releases past a red one.
- B10 BLOCK (this repository). Every workflow also has a top-level `permissions: {}`, and a write scope is held only by the jobs, and under the `if:`, that the workflow lint lists for it. Every job runs on a GitHub-hosted runner the workflow lint lists. A workflow that runs on `pull_request` has no job with a write scope (so no `id-token: write`), but `farm.yml`'s job `build`, which holds `id-token: write` and `contents: read` and nothing else, under the exact `if:` the workflow lint gives (a push to main, or a pull request from a branch of this repository that is not Dependabot's), for one use: komira's farm-connect action, pinned by commit, joins the farm's private network with that OIDC token (the tailnet identity is the organisation's variables `TS_CLIENT_ID` and `TS_AUDIENCE`; the farm's address, instance, workers and TLS switch are `FARM_ADDRESS`, `FARM_INSTANCE`, `FARM_LINUX_X86_64_PROPERTIES` and `FARM_TLS`), and the lint holds the action's inputs to exactly those; `blackbox.yml`'s job `blackbox`, which runs for no pull request, holds `id-token: write` and `contents: read` and nothing else, with no `if:`, for the same one use with the same inputs; a workflow that runs on `pull_request` names no secret and not the token, and has no privileged job (`sudo`, a privileged container), no macOS job or target and no job on a runner that is not Linux x86_64, whatever the job's `if:` says, but the jobs of `pr-device.yml` that B9 (this repository) names: `privileged` and `openrc-device`, which are copies, step for step, of `privileged.yml`'s jobs of those names and run as root. A job runs as root (`sudo`, a privileged container) only in `privileged.yml`, whose triggers are exactly a push to `main` and `workflow_dispatch`, whose jobs run only on the runners the workflow lint lists for it, and which holds no write scope; in `net-install.yml`, the two network-install jobs and no other, whose triggers are exactly a push to `main` filtered by the paths the workflow lint lists, one `schedule` and `workflow_dispatch` (no pull request), whose concurrency cancels a branch's older run, whose jobs run only on the runners the workflow lint lists for them, which holds no write scope, and which no release waits for; in those two copies, and in the job `macos-device` of `release.yml` (the Mac's beta stage, under the `if:` of the release jobs, `contents: read` alone).

Where the rules above are checked in this repository: format, licences, bans and sources, and clippy (R1, R6) by CI's `lint` job,
which also enforces R2 (`unsafe_code` in `[workspace.lints]`) and the environment reads of S2 (`disallowed-methods` in `clippy.toml`;
each allowed read carries an `#[expect(..., reason = "...")]`); the formatting options are in `rustfmt.toml`;
coverage (T1, T3) by `coverage-gate` in CI's check `test` (the job `coverage`, over the merged coverage of the two test shards, whose
shape the workflow lint holds in `ci.rs`), which judges every crate of the workspace at 99.00% of its lines and of its branches, with
no way to exclude one; workflow runners, triggers, permissions, action pins, pull-request jobs and jobs as root (B9,
B10) by the workflow lint, `cargo test -p xtask --test workflows`, and by actionlint in CI's `lint` job; this file and `CLAUDE.md` by
`cargo test -p xtask --test agents_md`. The tests of `crates/hostkeeper-privileged` behind its feature `privileged` run as root in
`privileged.yml`, after a merge to `main`, and in `pr-device.yml` on a pull request (the Linux ones; the macOS ones in `release.yml`'s beta stage; its network-install tests in `net-install.yml` instead), and count toward no coverage gate.
`pr-device.yml`'s trigger, concurrency, top-level keys, jobs and their runners, and its copies of
`privileged.yml`'s jobs are checked by the workflow lint (`pr_device.rs`); its and `ci.yml`'s triggers, concurrency, job conditions and reads of the event, which keep every check `main` requires running for a merge group as for a pull request, and the required checks of the ruleset in `CONTRIBUTING.md`, by the workflow lint too (`merge_queue.rs`); and the runner of every job of a pull-request workflow, Linux x86_64 alone (`lint.rs`, tested in `pr_device_tests.rs`); the macOS stage of `release.yml` (its jobs, runner, condition, rights, crates and the one job that waits for it) by `release_macos.rs`; the linux-arm64 stage of `release.yml` (its job, runner, condition, rights, tests, its cargo-nextest and Postgres held to `ci.yml`'s, and the jobs that wait for it) by `release_arm64.rs`; `net-install.yml`'s triggers, paths, concurrency, jobs
and their runners by the workflow lint too (`net_install.rs`); `farm.yml`'s triggers, its one job, its rights and `if:`, farm-connect's pin and
inputs, its builds through komira's buck2-farm action pinned to farm-connect's commit (which ends and runs again a run hung on a dead connection to the farm, and refuses a summary that does not say `local: 0`), and no other buck2 command but the two checks and `buck2 kill`, by the workflow lint too (`farm.rs`); `blackbox.yml`'s name, trigger, one job, its rights, no `if:`, `continue-on-error` or `concurrency`, farm-connect's pin and inputs, its one test of `//:blackbox` through buck2-farm, given `FARM_VM_PROPERTIES` as `-c buildrules_re.vm_properties` and the test runner's `--timeout 1800`, the farm-down switch (`RELEASE_FARM_DOWN` in the `if:` of exactly five steps, and the local test of `//:blackbox_contract`), no other buck2 command but the worker check, that local test and `buck2 kill`, and the root `BUCK`'s `BLACKBOX_VM_TESTS` and targets `blackbox` and `blackbox_contract`, by the workflow lint too (`blackbox.rs`); the `timeout-minutes` of every step of `blackbox.yml`, `farm.yml` and `mac-farm.yml`, under its job's, by the workflow lint too (`step_bounds.rs`); the first line of `openrc_device.rs` that ties it to the job `openrc-device`, and that job's nfpm pin against `artifacts.yml`'s, by the workflow lint too (`openrc.rs`).
