# Contributing to hostkeeper

Thank you for helping. The rules every change is written and reviewed against are in
[AGENTS.md](AGENTS.md), cited by id (T1, B8, ...). This file says how to meet them here: signing
commits, building and testing, and what CI checks on a pull request.

## Developer Certificate of Origin (DCO)

Every commit must carry a `Signed-off-by` line. By adding it you certify the
[Developer Certificate of Origin](https://developercertificate.org): that you wrote the change,
or otherwise have the right to submit it under the project's licence ([Apache-2.0](https://github.com/komira-ai/hostkeeper/blob/main/LICENSE)).

Git adds the line for you with `-s`:

```sh no_run
git commit -s -m "coverage-gate: name the crate a stray source belongs to"
```

which produces:

```text
coverage-gate: name the crate a stray source belongs to

Signed-off-by: Your Name <you@example.com>
```

The name and email must match the commit author (rule P4 of [AGENTS.md](AGENTS.md)). Until an
automated DCO check is set up, reviewers check the trailer by hand.

## Building and testing

hostkeeper is a Cargo workspace; the crates live under `crates/`. Every build and test uses
`cargo`, with the toolchain pinned in `rust-toolchain.toml`:

```sh no_run
cargo fmt --all --check
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo test --workspace --locked
```

Cargo is the build of record: CI's gate, the coverage and every release use it. The same
workspace also builds with Buck2 through [buildrules](https://github.com/komira-ai/buildrules),
on a remote-execution build farm, in the advisory farm lane ([docs/farm.md](docs/farm.md)). Tests
are hermetic: they need no network, no fixed port and no root, and they write only under Cargo's
target directory.

## What CI checks on a pull request

`.github/workflows/ci.yml` runs these jobs on GitHub-hosted runners; its gate is the checks `lint`
and `test`:

- `lint`: the format, `cargo deny check bans licenses sources` (the licence allow-list and the
  sources are in `deny.toml`), clippy with warnings as errors (the banned methods are in
  `clippy.toml`), the build of `hostkeeper-hook` alone without its `conformance` feature
  (`cargo check -p hostkeeper-hook --lib`), actionlint, and the workflow lint
  (`cargo test -p xtask --test workflows`).
- `test-shard` (two jobs, `test-shard (1)` and `test-shard (2)`): every test under
  `cargo llvm-cov` with branch coverage, split in two by `cargo nextest --partition hash:<shard>/2`
  so that each test runs in exactly one shard.
- `test` (the job `coverage`): fails unless both shards passed, then merges what they measured
  and runs `coverage-gate`, which fails when any crate of the workspace is under 99.00% of its
  lines or of its branches. Every crate is judged; there is no way to exclude one (rules T1 to
  T4).

Security advisories are not checked on a pull request: a new advisory against a crate already in
`Cargo.lock` would fail every open pull request for something none of them did. Instead
`.github/workflows/advisories.yml` runs `cargo xtask advisories` daily, on every push to `main`
and by hand. It runs `cargo deny check advisories` and keeps what it finds (advisories and yanked
crates) in one issue, "Security advisories in hostkeeper's dependencies": it opens the issue,
rewrites its table when the findings change, and comments and closes it when none remain. The
workflow lint holds that workflow to those triggers, to `issues: write` on its one job of `main`
only, and to the cargo-deny pin of `ci.yml`.

To see the coverage table locally, with the nightly named in `ci.yml` and `cargo-llvm-cov`
installed:

```sh no_run
cargo +nightly-2026-10-01 llvm-cov --workspace --locked --branch --lcov --output-path target/lcov.info
cargo run -p coverage-gate --locked -- --lcov target/lcov.info --root .
```

Nothing for macOS or linux-arm64 runs on a pull request, and nothing privileged but in `pr-device.yml`
(below): its two privileged jobs on every pull request, on Linux x86_64. The workflow lint refuses
a job on any other platform in any workflow that runs on `pull_request`, refuses a job as root
(`sudo`, a privileged container) in any workflow but `privileged.yml`, `net-install.yml`, the two
copies of `privileged.yml`'s jobs in `pr-device.yml` and the job `macos-device` of `release.yml`,
refuses a write scope, a secret or the token in every workflow that runs on `pull_request` (but
the `id-token: write` of `farm.yml`'s job `build`, below), and it
also refuses an action that is not pinned
by commit SHA, a runner that is not GitHub-hosted, a workflow without a top-level
`permissions: {}`, `pull_request_target` and `secrets: inherit`. It also holds
`set-desired.yml`, the CI client services call ([docs/deploy/ci-client.md](docs/deploy/ci-client.md)),
to the order of its steps: the release is verified before any step can request an OIDC token or
run the hostkeeper program. Besides `artifacts.yml`'s `attest`, which signs, and `farm.yml`'s
`build`, which joins the build farm's network (below), that job is the only one that may hold
`id-token: write`.

`.github/workflows/farm.yml` is the farm lane: `buck2 build //:ci //:docs //:mojo` of the workspace and
the Mojo packages of `src/` on the build farm, with `local: 0` asserted, on every push to `main`
and every pull request from a branch of this repository. It is advisory, never required: `ci.yml` stays the gate. Its job holds
`id-token: write` so that komira's farm-connect action can join the farm's private network with
the job's OIDC token, under the exact `if:` the workflow lint gives it (a fork's pull request and
Dependabot's are skipped; a fork's gets no OIDC token), and the lint holds that action's inputs to the organisation's variables
of their names. Its builds run through komira's buck2-farm action: a build whose connection to
the farm has heard nothing for 5 minutes is ended and run again once the farm answers, as is one
cut by a lost connection, at most three runs, each told in one line of the log and of the job
summary. What it builds, what it leaves to `ci.yml` and why, what a run again looks like, and how
to run it yourself: [docs/farm.md](docs/farm.md).

## The merge queue

`main` takes pull requests through GitHub's merge queue. A pull request whose checks passed is
added to the queue. The queue makes a branch `gh-readonly-queue/main/pr-<n>-<sha>` holding `main`,
the pull requests ahead of it in the queue and this pull request's squash commit, runs the checks
`main` requires on it (the event `merge_group`), and moves `main` to that commit when they pass.
So a pull request is checked once more, on top of exactly what will be ahead of it, and is not
brought up to date and checked again every time `main` moves.

`main` requires four checks: `lint` and `test` from `ci.yml`, and `privileged` and `openrc-device`
from `pr-device.yml`. Both workflows run for a merge group (`merge_group` of `checks_requested` on
`main`) and report each check under the same name as for a pull request. The workflow lint
(`crates/xtask/tests/workflows/merge_queue.rs`) holds them to that:

- the triggers: every pull request, every merge group of `main`, and (`ci.yml`) a push to `main`;
- no job `if:` but `always()`: GitHub counts a skipped job as a passed check, so the queue would
  merge what nothing tested;
- nothing reads which event started the run (`github.event*`, `github.ref*`, `github.head_ref`,
  `github.base_ref`, or their `GITHUB_*` variables) but the `if:` of the cache saves, which starts
  `github.event_name == 'push' &&`: a pull request and a merge group both skip those steps, so a
  merge group runs every step a pull request runs;
- the concurrency: a pull request's newer run cancels its older one (the group is the pull
  request's ref), and any other run, a merge group's included, has a group of its own (its run id),
  so no merge group cancels another (a merge group has no pull request number to key on);
- each required check is the check of exactly one job, and no other workflow runs for a merge
  group.

The pull-request rules of the lint hold for a merge group too: no write scope, no secret or token,
nothing as root but `pr-device.yml`'s two jobs, and no runner that is not Linux x86_64. A merge
group's run of `ci` starts no release: `release.yml` runs after a `ci` run of a push to `main`.

The queue is a rule of the ruleset of `main`. The workflow lint holds the checks this ruleset
requires to the workflows' and its queue parameters to these:

```json
{
  "name": "main",
  "target": "branch",
  "enforcement": "active",
  "conditions": { "ref_name": { "include": ["refs/heads/main"], "exclude": [] } },
  "rules": [
    { "type": "deletion" },
    { "type": "non_fast_forward" },
    {
      "type": "pull_request",
      "parameters": {
        "allowed_merge_methods": ["squash"],
        "dismiss_stale_reviews_on_push": false,
        "require_code_owner_review": false,
        "require_last_push_approval": false,
        "required_approving_review_count": 0,
        "required_review_thread_resolution": false
      }
    },
    {
      "type": "required_status_checks",
      "parameters": {
        "do_not_enforce_on_create": false,
        "strict_required_status_checks_policy": false,
        "required_status_checks": [
          { "context": "lint", "integration_id": 15368 },
          { "context": "test", "integration_id": 15368 },
          { "context": "privileged", "integration_id": 15368 },
          { "context": "openrc-device", "integration_id": 15368 }
        ]
      }
    },
    {
      "type": "merge_queue",
      "parameters": {
        "merge_method": "SQUASH",
        "grouping_strategy": "ALLGREEN",
        "max_entries_to_build": 5,
        "min_entries_to_merge": 1,
        "max_entries_to_merge": 5,
        "min_entries_to_merge_wait_minutes": 5,
        "check_response_timeout_minutes": 360
      }
    }
  ]
}
```

and the repository's squash-message settings are:

```json
{ "squash_merge_commit_title": "PR_TITLE", "squash_merge_commit_message": "BLANK" }
```

Why each:

- **Squash.** `main` gets one commit per pull request, as before. A stack of pull requests lands
  as one squash commit per pull request, in the order of the queue.
- **The commit message is the pull request's title alone.** The queue writes its commits with the
  repository's default squash message; nobody passes one when queueing. The title gives
  `<title> (#<n>)`. The body is left blank: the repository is public, and the default
  (`COMMIT_MESSAGES`) would copy every branch commit's message into `main`'s history, where none
  of them was written to be.
- **Each pull request is checked on its own (`ALLGREEN`).** Every queued pull request's own commit
  must pass the checks before it merges, so a red commit never reaches `main`, not even inside a
  group whose last commit is green.
- **Up to five build at once, one to five merge together, after at most five minutes.** A run of
  the checks takes about half an hour. Five queued pull requests building at once give up to five
  merges per run instead of one. `min_entries_to_merge: 1` means a pull request never waits for
  others to make a group, so the five minutes of `min_entries_to_merge_wait_minutes` never apply.
  When the first ones of the queue pass together they reach `main` in one push, and `release.yml`
  runs once for them.
- **The branch need not be up to date (`strict_required_status_checks_policy: false`).** The
  queue checks each pull request on top of what is ahead of it; requiring the branch up to date
  would bring back the check after every move of `main` that the queue replaces.
- **A check that has not reported in 360 minutes fails** (`check_response_timeout_minutes`, the
  most GitHub allows). The jobs end before that: `privileged` and `openrc-device` at their
  `timeout-minutes` (60 and 45), and the jobs of `ci.yml` at GitHub's own bound of 360 minutes per
  job.

**A pull request whose group fails leaves the queue.** GitHub removes it, and rebuilds the groups
behind it without it; those are checked again and are not counted against. The pull request stays
open with its failed check, and comes back only when it is added to the queue again, after a fix.

**The Mac's checks keep their place.** No merge group runs a macOS job, as no pull request does:
the Mac's tests stay in `release.yml`'s beta stage after the merge
([The Mac's beta stage](#the-macs-beta-stage)), and hold only the macOS installer's promotion.

**Turning the queue on, and backing it out.** The ruleset and the settings above take effect
only once a repository admin applies them, from the two JSON blocks as they are on `main`: the
first as the body of `POST /repos/komira-ai/hostkeeper/rulesets`, the second as the body of
`PATCH /repos/komira-ai/hostkeeper`. Until that is done, `main` requires no check and a pull
request merges directly. The `merge_group` triggers of the two workflows do nothing then, because
no queue sends that event. To back out:

- to stop queueing but keep the four required checks, `PUT /repos/komira-ai/hostkeeper/rulesets/<id>`
  with the same ruleset less its `merge_queue` rule. A pull request still in the queue leaves it
  and stays open; it, like every other, is then merged directly once its checks have passed;
- to remove every rule from `main`, `DELETE /repos/komira-ai/hostkeeper/rulesets/<id>`.

Neither touches the squash-message settings: direct squash merges keep the pull request's title
and a blank body until `PATCH /repos/komira-ai/hostkeeper` sets them back.

Either way the workflows stay as they are: a pull request runs the same checks with or without a
queue. To change the queue's parameters, change the JSON above and the lint's
`merge_queue::queue()` (in `crates/xtask/tests/workflows/merge_queue.rs`) in one pull request,
then apply the ruleset again (`PUT`) after the merge.

## The privileged workflow: real systemd, after a merge

Everything a pull request runs proves hostkeeper against fakes of the host.
`.github/workflows/privileged.yml` is the one place where the adapters behind those fakes meet the
real thing: it runs the tests of `crates/hostkeeper-privileged` as root against the systemd of a
GitHub-hosted `ubuntu-24.04` runner. It runs after a merge to `main` and by hand
(`workflow_dispatch`), never on a pull request. No release waits for it: a release waits for the
unit tests (`ci.yml`), the build (`artifacts.yml`) and the black-box suites on the build farm
(`blackbox.yml`) alone. A red run on `main` is a defect: it
opens the issue `RELEASE-RED: hostkeeper privileged: ...` (`release-red.yml`), and you fix it
forward in a new pull request; the next green run closes the issue.

Network install end to end (below) runs as root too, in `.github/workflows/net-install.yml`, on its
own triggers, and no release waits for it: an emulated install takes hours. It runs on a push to
`main` that changes the network-install code (the paths the workflow lint lists:
`crates/hostkeeper-pxe*`, `packaging/netboot`, `packaging/linux`, the network-install tests and
their rig, the generators of `netboot.json` and of the report, and the workflow itself), nightly
on `main` whatever changed, and by hand (`workflow_dispatch`), on `main` or on a pull request's
branch (`gh workflow run net-install.yml --ref <branch>`); never on a pull request. A newer run of
the same branch cancels the older, so on `main` only the newest commit's run is kept. A red run on
`main` is a defect, as above.

## The platforms a pull request is checked on

A pull request is checked on Linux x86_64 alone (`ubuntu-*` runners, not `*-arm`): we have many of
those machines. Every other platform, macOS and linux-arm64 included, is tested in the beta stage
of the release pipeline, after a merge to `main` and before that platform's artifact is promoted
(below). A burst of pushes to pull requests once used up the hosted macOS runners for a day and
starved a release's `macos-arm64` build, so no release shipped. The workflow lint refuses a
pull-request workflow with a job on a macOS runner, on `ubuntu-*-arm` or on any other runner that
is not Linux x86_64.

`.github/workflows/pr-device.yml` runs on every pull request, beside `ci.yml`. Its two checks are
required of every pull request, and of every merge group ([The merge queue](#the-merge-queue)):

- `privileged`: the privileged tests as root against systemd.
- `openrc-device`: the daemon under OpenRC in an Alpine Linux container, as root. The job builds
  the Alpine image (`crates/hostkeeper-privileged/openrc`), the programs the container runs for
  `x86_64-unknown-linux-musl`, and the test `openrc_device.rs`, and downloads the nfpm that
  `artifacts.yml` pins (the workflow lint holds the version and the SHA-256 equal to its).

Both are copies of `privileged.yml`'s jobs of those names, key for key (the workflow lint compares
them), so a pull request runs what will run after its merge. These jobs hold no write scope and
name no secret or token, and save no Cargo cache (only a checked pinned tool archive, on a miss). A newer push to the same pull request cancels the older
run.

### The Mac's beta stage

`release.yml` runs the Mac's tests for the newest release of a run, after its build, publish and
image and before the macOS installer is promoted to stable (the jobs `macos-test` and
`macos-device`, both on `macos-15`, holding `contents: read` alone):

- `macos-test`: the tests of the crates the `hostkeeper` and `hello` binaries are built from (the
  code a Mac runs: the daemon, the launchd adapters, the step launcher, placement, the package
  check, the observer, the enrollment claims and what they use), as the runner's user. The rest of
  the workspace (the coordinator, the network-install servers and the release tooling) runs on
  Linux only and does not build for macOS; the workflow lint holds the list to those binaries'
  path dependencies, so a crate added to either joins it.
- `macos-device`: the device tests as root under launchd (`privileged.yml` no longer has this job).

A failure holds back the macOS installer alone: `promote-pkg` needs both jobs and runs only when
both succeeded, and no other job waits for them, so the Linux packages, the coordinator and the
fleet's desired version are never held by a Mac that is red or a macOS runner that never comes.
Re-run the failed jobs of the release run once the cause is fixed; the installer is promoted then.

### The linux-arm64 beta stage

`release.yml` runs the Linux tests on native arm64 for the newest release of a run, after its
build and verify and before any deb or rpm of it is published: the job `linux-arm64-test`, on
`ubuntu-24.04-arm`, holding `contents: read` alone, runs the tests of every crate of the workspace
through cargo-nextest against a throwaway Postgres, as `ci.yml`'s test shards do on x86_64 (without
coverage, which `ci.yml` measures). A release is one version for every architecture in one signed
index of each suite, so the first job of each `testing` chain of the package channels
(`testing-apt-read`, `testing-rpm-read`, `testing-fail-apt-read`) needs it and runs only when it
succeeded: a red arm64 test publishes no deb or rpm of either architecture, and so holds the
desired version and, through `promote-check`, every promotion to stable (the macOS installer's
too), as a failed write into `testing` does; the release's files and image are published, and the
Mac's stage and its installers' upload into `testing` go on. It is a job of the deploy, so the next release run tries the release again; fix a failing test
forward like any red test. After the publish, `check-apt` and `check-rpm` install the arm64
packages on `ubuntu-24.04-arm` too. No pull request runs either.

The tests, in `crates/hostkeeper-privileged/tests/`, drive the production code:

- `transient_unit.rs`, the step launcher (`SystemdLauncher`) and the dead-man:
  `a_step_runs_in_a_real_transient_unit_and_is_ended_at_its_bound`,
  `the_transient_unit_carries_runtime_max_sec_and_nothing_else`,
  `an_unbounded_prepare_gets_runtime_max_sec_infinity`, `the_dead_man_stops_a_unit_by_name`,
  `a_unit_name_is_reusable_after_it_failed` and
  `a_long_output_is_kept_to_its_last_bytes_with_the_last_line`;
- `observer.rs`, the observer's `systemctl show` and `/proc` adapters:
  `the_observer_reads_active_state_and_the_main_pid_digest_of_a_real_unit`;
- `unit_control.rs`, the Linux unit control's `systemctl`:
  `the_linux_unit_control_reloads_starts_and_stops_a_real_unit`.

In the job `first-boot`, the programs themselves: the tests start the coordinator and the daemon
as child processes on loopback and drive them only through their flags, files and `hostkeeper
ctl` (`tests/support/pair.rs`):

- `first_boot.rs`: `a_daemon_enrolls_beats_and_keeps_its_identity_across_both_restarts`
  (enrollment, approval, the host certificate, heartbeats over mutual TLS, a restart of the
  coordinator and of the daemon), and `a_short_lived_certificate_is_renewed_and_the_heartbeat_goes_on`,
  ignored until the coordinator has a flag for the host certificates' validity
  (komira-ai/hostkeeper#100);
- `install_uninstall.rs`, a package served by a release channel of the test over HTTPS:
  `an_assigned_package_installs_once_across_restarts_and_the_boot_pass_keeps_it`,
  `a_new_desired_version_is_installed_over_the_installed_one` and
  `an_uninstall_takes_the_package_its_file_and_its_unit_off_the_host`.

The daemon fixes paths on the host that these tests cannot move. Both tests claim its pki
directory `/etc/updater`, its self-update units and `/var/lib/hostkeeper`; `install_uninstall.rs`
also claims the verifier's directory `/usr/lib/hostkeeper` and the fixture service's unit. A test
refuses to start if the host already has a path it claims, and removes them when it ends.
`install_uninstall.rs` appends the release channel's CA to the host's CA bundle and writes the
bundle back as it was when it ends. The verifier is the one stand-in:
`/usr/bin/true` in place of `gh`, since an attestation of a package the test builds cannot be made
without the network.

In the jobs `net-install` and `net-install-arm64` of `net-install.yml`, network install of a new machine end to end
(docs/design/network-install.md section 11): a QEMU guest with UEFI firmware, an empty disk and
its NIC first in the boot order, on a Linux bridge with no route out, each box of the LAN (the
router, whose DHCP the test fakes, and the real `pxe`) in a network namespace of its
own, with the real coordinator's LAN listener (`tests/netinstall/`). The job installs QEMU and the
firmware from Ubuntu's archive (its only other use of `sudo`, which the workflow lint allows in
these two jobs for the packages it lists), downloads the ISO by its pinned URL, and, for x86-64,
builds this commit's deb; `pxe update-hook prepare` checks and seals the boot set from a release the
test serves and signs. Every wait is on a line of the guest's serial console, of
`pxe`'s log or of the router's DHCP, or on an answer of the coordinator to the test's own call; the job's
`timeout-minutes` is the only bound. What each run kept, passed or not, is the job's artifact:

- `net_install.rs` (under KVM):
  `an_x86_64_machine_installs_by_network_enrolls_gets_its_service_is_reinstalled_and_retired`
  (proxy mode; enrollment by the console's key hash; the fixture service; router mode for the
  enrolled host; a reinstall with `--reinstall` and `--replace`; a retired host after a coordinator
  restart, in both modes);
- `net_install_arm64.rs` (under TCG, as the hosted arm64 runner has no KVM): `arm64_boots_to_seed_fetch`.

The one stand-in is on the installed guest: before its approval the test gives it the release
channel's CA and the trusted root of the test's signer, by its operator account over SSH, so that
its own `gh` checks the fixture package's attestation. `tests/net_install_rig.rs` runs the parts
of the rig that need no root (the router's DHCP answers, the console's lines) in the pull-request
set.

The files of the job `privileged` start with `#![cfg(feature = "privileged")]`, those of
`first-boot` with `#![cfg(all(target_os = "linux", feature = "privileged"))]`, `openrc_device.rs` (the job
`openrc-device`) with `#![cfg(all(target_os = "linux", target_env = "gnu", feature = "privileged"))]`,
`net_install.rs` with
`#![cfg(all(target_os = "linux", target_arch = "x86_64", feature = "privileged"))]` and
`net_install_arm64.rs` with `#![cfg(all(target_os = "linux", feature = "privileged",
not(target_arch = "aarch64")))]`. The feature is off by default,
so `cargo test --workspace` and CI's test shards compile none of them, and they count toward no
coverage gate; the crate's library (the workload fixture `hostkeeper-fixture-hook`, the host
check, the rig) is tested without root in the pull-request set like any crate. A privileged test
refuses to start unless it runs as root on a host whose service manager is systemd.

To run one yourself, use a throwaway VM with systemd, never a workstation: the tests start, stop
and link units of the host's systemd. The workflow's two steps are the way: build as your own
user, then run as root through the cargo runner (no `sudo -E`, no build as root):

```sh no_run
cargo test -p hostkeeper-privileged --features privileged --locked --no-run --test transient_unit
cargo test -p hostkeeper-privileged --features privileged --locked --config "target.'cfg(unix)'.runner = 'sudo'" --test transient_unit -- --test-threads=1 the_dead_man_stops_a_unit_by_name
```

Each test names its units `hostkeeper-ci-<test>-<pid>-<n>` and stops, unlinks and resets them when
it ends, failed or not; `journalctl --unit 'hostkeeper-ci-*'` shows what they logged. The
first-boot tests also add a CA to the host's CA bundle and write under `/etc`, `/usr/lib` and
`/var/lib`, and the network-install tests make network namespaces, a bridge, veth pairs and a tap
on the host and run QEMU: run them only on a throwaway VM, never on a host that runs hostkeeper.

### The tierstore-shaped end-to-end tests

`tierstore_shaped.rs` runs the whole update path with nothing faked: the real coordinator (in the
test process) and the real `hostkeeper daemon` (under a `Type=notify` unit, started with
`systemctl`) update a package shaped like tierstore, two instantiated run units whose hook drains
in `prepare` and starts the new release beside the old in `cutover`. The package is fetched from
a release channel the test serves over HTTPS on loopback, its attestation is checked by the pinned
`gh` (the job's step `Install gh` puts it at `target/privileged-tools/gh`) against a trust root
the test makes, and it is unpacked, sealed and switched by the daemon; the test sets the
desired version and reads the coordinator's answer through the generated tonic clients
(`hostkeeper-testkit`'s `operator` helper). The tests:

- `a_tierstore_shaped_package_updates_end_to_end`: from `1.0.0` to `1.1.0`, the old release
  serving while `prepare` drains, then the new one serving and the host converged;
- `a_failed_verify_rolls_back_and_the_old_release_serves`: `1.2.0`, whose `verify` fails, is
  rolled back by its hook, the old release serves again and the coordinator marks `1.2.0` bad;
- `force_back_to_previous_needs_no_fetch`: a force to the previous version with the release
  channel stopped fetches nothing, and exactly two versions stay on disk;
- `a_force_repairs_a_hooked_package_halted_after_its_cutover_past_a_bad_mark`: `1.3.0`, whose
  `verify` halts after its `cutover`, leaves the host on it with the service halted; a force to
  `1.1.0`, which an operator marked bad, lifts that mark, marks `1.3.0` bad, clears the halt on
  the coordinator and on the host, and runs no step of any hook while the host goes back to
  `1.1.0`;
- `a_force_passes_a_held_host_only_with_include_held`: on the same halted host, held by an
  operator, a force without `include_held` orders nothing (the host stays on `1.3.0`, its halt
  lifted by the new generation), and with `include_held` it repairs the host and the hold stands;
- `the_daemon_is_ready_under_a_notify_unit_only_after_its_boot_pass`: `systemctl start` of the
  daemon returns after its boot pass relinked a placed path;
- `fixture_attestation_is_checked_by_the_production_verifier`: the fixture's attestation passes
  the production fetch and proof with the pinned `gh`, and another digest or signer does not.

These tests use the host's fixed paths the daemon uses (`/usr/lib/hostkeeper`, `/etc/updater`,
`/var/lib/hostkeeper`, the CA bundle and the unit directory): what is already there, left by
another test, is moved aside and put back, and everything the test wrote is removed or restored
when it ends, failed or not; a failed test
first copies its hook records, step record and journal to `target/privileged-artifacts/`, which the
workflow uploads. `tierstore_rig.rs` checks the fixture package against the production unpacker
and the release channel's log without root, in the pull-request set.

The fixture package is source: `crates/hostkeeper-privileged/fixtures/tierstore-shaped/` (its
manifest and unit template) and the program `tests/bin/tierstore_like.rs`, built into a
`.tar.zst` at test time by `PackageBuilder` (`tests/e2e/package.rs`). To add a fixture version,
add a `FixtureVersion` to `Scenario::start` (`tests/e2e/scenario.rs`): its version, two ports
(chosen at run time) and whether its `verify` fails; the scenario builds, signs and publishes it
with the others. Nothing binary is committed.

`hello_linux.rs` runs hello's `.deb` (`examples/hello`) through the same rig, with the program
under test of the role `hello` (`tests/shared/programs.rs`; by default the test build
`hello-e2e`, which serves the version of the file `usr/lib/hello/version` of the test's `.deb`)
at `/usr/lib/hello/hello`, its two units `hello@a.service` and `hello@b.service` and its hook
command. The test refuses to run on a host that already has hello's program, units or package.
The tests:

- `hello_installs_and_slot_a_serves_the_installed_version`: the install of `1.0.0`, which slot
  `a` serves;
- `hello_updates_to_the_second_version_on_the_other_slot`: the update to `1.1.0`, which slot `b`
  serves while `a` is stopped;
- `hello_update_to_the_failing_build_is_rolled_back`: `1.2.0-fail-ready`, whose server answers
  `/readyz` with 503, is rolled back (reason `not_ready`) and `1.1.0` serves again.

### The cross-release rig

`self_update_across_releases.rs` runs hostkeeper's update of itself from a **published release** to
this build, on Linux in the job `privileged` and on a Mac in the job `macos-device` of `release.yml` (one target in
both: its first line names both platforms). The release is the one
`crates/hostkeeper-privileged/previous-release.toml` pins: its tag and version, and for each
release platform the URL of its binary tarball (`hostkeeper-<version>-<platform>.tar.gz`) and that
tarball's SHA-256. The jobs' steps `Download the previous release` and `Check the previous
release (pinned checksum)` fetch the URL with `curl` and check it with `cargo xtask install-tool`
into `target/previous-release/hostkeeper.tar.gz`; the workflow lint holds each job's
`PREVIOUS_RELEASE_URL` and `PREVIOUS_RELEASE_SHA256` to the pin. The test checks the file against
the pin again and fails by name when it is missing or differs; it fetches nothing itself.

The released daemon runs as the host's own daemon (`hostkeeper.service` where the deb installs
it, or the launchd job `dev.hostkeeper.hostkeeper` where the pkg puts it), on the end-to-end rig:
the real coordinator ordering hostkeeper, the pinned `gh` against the test's trust root, which the
released daemon reads from the host's fixed path as this build does. On Linux the coordinator
orders hostkeeper as a release from stage 9 on does (docs/design/packages-native.md, section
10.5): by targets alone, each list one `apt` entry of hostkeeper's `.deb` from a signed apt
repository the test serves on loopback (`tests/across/deb.rs`), and the host starts from the
released version's `.deb` installed and adopted; on a Mac, whose daemon announces `macos-pkg`
only with a signers file the rig does not write (and the pinned release on no Mac), it orders the
`hostkeeper-archive` entry from a loopback release channel, as before. This
build is the program `hostkeeper-named-daemon` (the shipped daemon, its hand-over acted on first,
its version the name of the file it runs from, so it runs as versions newer than the release) and
`hostkeeper-failing-daemon` (whose `daemon` exits 1). The pin is v0.1.218, A19's own release (one
that installs `apt` entries and updates itself through its `.deb`).
The tests, each from the released daemon converged on its own version's package:

- `the_released_daemon_updates_to_this_build_and_this_build_settles_it_succeeded`: the released
  daemon updates to this build by the hand-over, and this build's own start finishes the switch and
  settles the update `Succeeded`, reported to the coordinator;
- `this_build_made_to_fail_its_start_is_fallen_back_from_to_the_released_binary`: the released
  binary execs the failing build three times, then settles the update `Failed`,
  `self_update_fallback`, reported to the coordinator, with `current` unchanged and `next` removed;
- `this_build_updates_to_itself_under_a_newer_version_name`: by the hand-over;
- `the_released_binary_put_back_on_the_packages_this_build_staged_reports_them_and_updates_again`
  and
  `the_released_binary_started_on_versions_of_another_installer_runs_on_and_leaves_them_untouched`:
  the released binary on the packages this build and other installers left.

To move the pin, in the pull request that needs it: set `tag` and `version`, and each platform's
`url` and `sha256` from the release's `SHA256SUMS`, in `previous-release.toml`, and the same URL
and SHA-256 in the `env` of the job `privileged` of both `privileged.yml` and `pr-device.yml`, and of
`macos-device` of `release.yml`. `cargo test -p hostkeeper-privileged --lib across` checks the pin's shape and
`cargo test -p xtask --test workflows` checks the workflows against it.

## Tests

Tests assert behaviour, cover failure and boundary cases, and are hermetic. A bug fix ships with
a test that failed before the fix. A new lint or check comes with a case it refuses. The rules
are T1 to T19 in [AGENTS.md](AGENTS.md).

Nothing the updater decides reads the wall clock: decisions read `hostkeeper_steps::Clock`
(monotonic seconds and the boot id). `cargo test -p xtask --test wallclock` refuses a wall-clock
read (`SystemTime::now()` and its equivalents, a realtime clock id) in any non-test source under
`crates/*/src/`, and a rename of a wall-clock name (`use .. as ..`, `type .. = ..;`), except in a
path listed, with its reason, in `crates/xtask/tests/wallclock/allowed.txt`: certificate, OIDC or
enrollment-nonce validity, and the time stamp of the coordinator's audit file, which no decision
reads.

A command an operator doc gives is an `hk` command ([docs/operator-cli.md](docs/operator-cli.md)), written out
in full in a fenced block: `hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> <service> <method> [flags]`. `cargo test -p xtask --test enrollment_doc`
reads each such line of every Markdown file but the design documents (`docs/design/`) as `hk`
reads it, against its command table and global flags, and the method and flags an inline
`` `hk ...` `` span names; it refuses a fenced `hostkeeper ctl` line.

## Small pull requests

Keep pull requests small and about one thing, so a reviewer can read the whole diff in one
sitting (rules P7 and R12 of [AGENTS.md](AGENTS.md)).

## Formats change additively

Every format hostkeeper writes and another release of it reads changes additively only (rule B8
of [AGENTS.md](AGENTS.md)). A host may go back to the release before, so each release must start
on data the other wrote.
