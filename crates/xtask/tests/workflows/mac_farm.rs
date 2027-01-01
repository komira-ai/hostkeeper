//! The macOS programs of `artifacts.yml` compiled on a Mac of the build farm (docs/design/mac-farm.md).
//! Where the farm is configured, [`CALLER_JOB`] of artifacts.yml calls [`FILE`], whose one job
//! [`JOB`] builds the four programs on a farm Mac and uploads them as the artifact `sign-code`
//! signs; everywhere else [`HOSTED_JOB`] (`compile-macos`, on a GitHub-hosted Mac) does, under the
//! negation of the same condition ([`super::code_signing`] holds its upload, and the needs of
//! `sign-code` and `build-macos`).
//!
//! [`JOB`] holds `id-token: write`, for the tailnet join to the farm, and runs repository code.
//! It is in a file of its own so that its token is [`FILE`]'s: the signer of what a token signs
//! is the workflow it was minted in, so this job can sign nothing that names artifacts.yml, the
//! one signer hosts accept, and `attest` stays the one job whose token can.
//!
//! [`artifacts_problems`] refuses artifacts.yml when:
//! - [`HOSTED_JOB`]'s `if:` is not exactly [`HOSTED_IF`], or [`CALLER_JOB`]'s is not exactly
//!   [`FARM_IF`]: the two conditions are each other's negation (a test evaluates them), so exactly
//!   one of the two jobs runs, and the farm, the one place a token is granted, is used only in
//!   this repository;
//! - [`CALLER_JOB`] has a key outside [`CALLER_KEYS`] (a `secrets`, `strategy` or `runs-on`),
//!   needs other than exactly `version`, grants other rights than exactly [`PERMISSIONS`], calls
//!   another workflow than [`CALL`], or passes another `with:` than [`CALL_WITH`];
//! - a job other than [`CALLER_JOB`] calls [`CALL`]: a local call anywhere else is refused by
//!   [`super::lint`]'s pin rule, which lets this one through ([`local_call_allowed`]);
//! - a job whose needs, at any depth, include [`HOSTED_JOB`] or [`CALLER_JOB`] ([`after_compile`])
//!   has an `if:` that does not start with [`AFTER_COMPILE`]: one of the two is skipped in every
//!   run, and GitHub reads an `if:` that names no status function as `success() && ...`, which a
//!   skipped job it needs at any depth makes false, so that job and every job after it would be
//!   skipped on every run (the signed pkgs, the attestations and their bundles never made).
//!
//! [`file_problems`] refuses [`FILE`] when:
//! - it has a top-level key outside [`TOP_LEVEL`] (an `env:` or `defaults:` beside `jobs` would
//!   change how the job that holds the token runs);
//! - its `on` is not exactly `workflow_call` with the one input [`INPUT`] (a required string
//!   with a description): no push, dispatch or schedule runs it by itself;
//! - its jobs are not exactly [`JOB`]; [`JOB`]'s `if:` is not exactly [`FARM_IF`] (which
//!   [`super::lint::WRITE_ALLOWED`] gives its `id-token: write` under, as it gives the caller's),
//!   it runs on another runner than [`RUNNER`], has another timeout than [`TIMEOUT_MINUTES`], a
//!   job key outside [`JOB_KEYS`] (an `environment`, `container`, `services`, `outputs` or
//!   `strategy`), another `env:` than [`ENV`], or token rights other than exactly
//!   [`PERMISSIONS`];
//! - [`MOJO_JOB`] (the Mojo programs for the Mac, built by buck2 on the farm) is held to the same
//!   shape: under [`FARM_IF`], on [`RUNNER`], with [`MOJO_TIMEOUT_MINUTES`], exactly [`MOJO_ENV`]
//!   (the pinned buck2 and Zig), exactly [`PERMISSIONS`], keys outside [`MOJO_STEP_KEYS`] refused,
//!   and its steps exactly [`MOJO_STEPS`]: the pinned installs of buck2 and Zig, komira's
//!   farm-connect with the Mac worker set and komira's buck2-farm (each pinned to
//!   [`KOMIRA_COMMIT`], which also pins the assert_remote checkout), the builds for
//!   `--target-platforms //platforms:darwin_arm64` and the upload of `mojo-unsigned-macos-arm64`;
//! - a step of [`JOB`] has a key outside [`STEP_KEYS`], or its steps are not exactly [`STEPS`],
//!   in order, each as [`shape`] writes it: the checkout with no credential kept, the toolchain,
//!   the release's version, xtask built before the tailnet join (so no build script runs on the
//!   farm's network), the pinned tailscale join as `tag:ci` with the run's OIDC token and the
//!   organisation's tailnet identity (Tailscale's own version and digest pinned, no cache), the one
//!   `cargo xtask mac-farm` that builds the four programs with the commit's `RELEASE_COMMIT` and
//!   brings each back with `--output`, its farm settings from the organisation's variables
//!   `FARM_*` through `env:`, and the upload of the four programs as `sign-code`'s artifact. So no
//!   other action or command runs while the job holds the token, and no secret is named.

use std::collections::BTreeMap;

use super::lint::{entries, entry, triggers};
use super::release::{job, names, text_of};
use super::yaml::{Node, Value};

/// The reusable workflow of the farm build.
pub const FILE: &str = "mac-farm.yml";

/// Its one job.
pub const JOB: &str = "compile";

/// Its second job: the Mojo programs for the Mac, built by buck2 on the farm.
pub const MOJO_JOB: &str = "mojo";

/// The job of artifacts.yml that calls [`FILE`].
pub const CALLER_JOB: &str = "compile-macos-farm";

/// The job of artifacts.yml that compiles the programs on a GitHub-hosted Mac.
pub const HOSTED_JOB: &str = super::code_signing::COMPILE_JOB;

/// The `uses:` of [`CALLER_JOB`]: [`FILE`] of the same commit.
pub const CALL: &str = "./.github/workflows/mac-farm.yml";

/// The one input of [`FILE`]: the release version the workspace takes.
pub const INPUT: &str = "version";

/// The `with:` of [`CALLER_JOB`], exactly.
pub const CALL_WITH: [(&str, &str); 1] = [("version", "${{ needs.version.outputs.version }}")];

/// The `if:` of [`CALLER_JOB`] and of [`JOB`]: the farm is configured and the file runs in this
/// repository.
pub const FARM_IF: &str = "${{ vars.FARM_ADDRESS != '' && github.repository == 'komira-ai/hostkeeper' && vars.RELEASE_FARM_DOWN != 'true' }}";

/// The `if:` of [`HOSTED_JOB`]: the negation of [`FARM_IF`].
pub const HOSTED_IF: &str = "${{ vars.FARM_ADDRESS == '' || github.repository != 'komira-ai/hostkeeper' || vars.RELEASE_FARM_DOWN == 'true' }}";

/// How the `if:` of every job after the two compile jobs ([`after_compile`]) starts: the job
/// never runs after a failure or a cancel, but a skipped job it needs does not stop it. Followed
/// by ` }}` or by ` && ` and the rest of the condition.
pub const AFTER_COMPILE: &str = "${{ !cancelled() && !failure()";

/// The keys [`CALLER_JOB`] may have.
pub const CALLER_KEYS: [&str; 6] = ["if", "name", "needs", "permissions", "uses", "with"];

/// The runner of [`JOB`]: the Mac is the farm's, the job a hosted Linux runner's.
pub const RUNNER: &str = "ubuntu-24.04";

/// The timeout of [`JOB`].
pub const TIMEOUT_MINUTES: &str = "60";

/// The timeout of [`MOJO_JOB`].
pub const MOJO_TIMEOUT_MINUTES: &str = "180";

/// The `env:` of [`MOJO_JOB`], exactly: farm.yml's pins of buck2 and Zig.
pub const MOJO_ENV: [(&str, &str); 4] = [
    (
        "BUCK2_SHA256",
        "51d209f834c3509bc83024bf4ede62cd907135e7b289b29ed69d763dcde67b04",
    ),
    ("BUCK2_VERSION", "2026-11-15"),
    (
        "ZIG_SHA256",
        "02aa270f183da276e5b5920b1dac44a63f1a49e55050ebde3aecc9eb82f93239",
    ),
    ("ZIG_VERSION", "0.15.2"),
];

/// The commit of komira's two actions and of the sources of its assert_remote tool in
/// [`MOJO_JOB`]: the first with farm-connect's `darwin-loopback-properties` (farm.yml's older pin
/// has not that input, and farm.yml needs no Mac).
pub const KOMIRA_COMMIT: &str = "c1ee3c51ce8e0ecb1563248725fe7d8d339be39b";

/// The keys [`JOB`] may have.
pub const JOB_KEYS: [&str; 7] = [
    "env",
    "if",
    "permissions",
    "runs-on",
    "steps",
    "timeout-minutes",
    "name",
];

/// The `env:` of [`JOB`], exactly.
pub const ENV: [(&str, &str); 1] = [("RELEASE_VERSION", "${{ inputs.version }}")];

/// The token rights of [`JOB`] and of [`CALLER_JOB`], exactly: the checkout, and the OIDC token
/// of the tailnet join.
pub const PERMISSIONS: [(&str, &str); 2] = [("contents", "read"), ("id-token", "write")];

/// The keys a step of [`JOB`] may have.
pub const STEP_KEYS: [&str; 6] = ["env", "name", "run", "timeout-minutes", "uses", "with"];

/// The keys a step of [`MOJO_JOB`] may have: those of [`STEP_KEYS`], an `id` and an `if`.
pub const MOJO_STEP_KEYS: [&str; 8] = [
    "env",
    "id",
    "if",
    "name",
    "run",
    "timeout-minutes",
    "uses",
    "with",
];

/// The steps of [`MOJO_JOB`], in order, as [`shape`] writes them.
pub const MOJO_STEPS: [&str; 25] = [
    "uses actions/checkout with persist-credentials=false timeout-minutes 10",
    "run rustup toolchain install timeout-minutes 10",
    "run cargo xtask --help timeout-minutes 15",
    "uses actions/cache/restore with key=pinned-buck2-${{ env.BUCK2_VERSION }}-${{ env.BUCK2_SHA256 }} with path=${{ runner.temp }}/buck2.zst id buck2-cache timeout-minutes 10",
    "run curl --proto =https --proto-redir =https --tlsv1.2 --fail --retry 60 --retry-delay 10 --retry-max-time 600 --retry-all-errors --silent --show-error --location --output \"$RUNNER_TEMP/buck2.zst\" \"https://github.com/facebook/buck2/releases/download/$BUCK2_VERSION/buck2-x86_64-unknown-linux-gnu.zst\" if ${{ steps.buck2-cache.outputs.cache-hit != 'true' }} id buck2-download timeout-minutes 15",
    "run echo \"::error::buck2.zst is not in the actions cache and its download from GitHub failed, so this job cannot go on until GitHub serves it again\" if ${{ !cancelled() && steps.buck2-download.outcome == 'failure' }} timeout-minutes 5",
    "run cargo xtask install-tool --download \"$RUNNER_TEMP/buck2.zst\" --sha256 \"$BUCK2_SHA256\" --out \"$RUNNER_TEMP/bin/buck2\" --extract zst id buck2-check timeout-minutes 15",
    "uses actions/cache/save with key=${{ steps.buck2-cache.outputs.cache-primary-key }} with path=${{ runner.temp }}/buck2.zst if ${{ !cancelled() && steps.buck2-check.outcome == 'success' && steps.buck2-cache.outputs.cache-hit != 'true' }} timeout-minutes 10",
    "uses actions/cache/restore with key=pinned-zig-${{ env.ZIG_VERSION }}-${{ env.ZIG_SHA256 }} with path=${{ runner.temp }}/zig.tar.xz id zig-cache timeout-minutes 10",
    "run curl --proto =https --proto-redir =https --tlsv1.2 --fail --retry 60 --retry-delay 10 --retry-max-time 600 --retry-all-errors --silent --show-error --location --output \"$RUNNER_TEMP/zig.tar.xz\" \"https://ziglang.org/download/$ZIG_VERSION/zig-x86_64-linux-$ZIG_VERSION.tar.xz\" if ${{ steps.zig-cache.outputs.cache-hit != 'true' }} id zig-download timeout-minutes 15",
    "run echo \"::error::zig.tar.xz is not in the actions cache and its download from ziglang.org failed, so this job cannot go on until ziglang.org serves it again\" if ${{ !cancelled() && steps.zig-download.outcome == 'failure' }} timeout-minutes 5",
    "run cargo xtask install-tool --download \"$RUNNER_TEMP/zig.tar.xz\" --sha256 \"$ZIG_SHA256\" --out \"$RUNNER_TEMP/zig-checked/zig.tar.xz\" id zig-check timeout-minutes 10",
    "uses actions/cache/save with key=${{ steps.zig-cache.outputs.cache-primary-key }} with path=${{ runner.temp }}/zig.tar.xz if ${{ !cancelled() && steps.zig-check.outcome == 'success' && steps.zig-cache.outputs.cache-hit != 'true' }} timeout-minutes 10",
    "run tar --extract --xz --file \"$RUNNER_TEMP/zig-checked/zig.tar.xz\" --directory \"$RUNNER_TEMP/zig-checked\" timeout-minutes 10",
    "uses actions/checkout with filter=blob:none with path=buck-out/komira with persist-credentials=false with ref=c1ee3c51ce8e0ecb1563248725fe7d8d339be39b with repository=komira-ai/komira with sparse-checkout=/tools/build/ci/assert_remote/*.zig with sparse-checkout-cone-mode=false timeout-minutes 10",
    "run \"$RUNNER_TEMP/zig-checked/zig-x86_64-linux-$ZIG_VERSION/zig\" build-exe -OReleaseSafe -target x86_64-linux-musl -fstrip --cache-dir \"$RUNNER_TEMP/zig-local-cache\" --global-cache-dir \"$RUNNER_TEMP/zig-global-cache\" -femit-bin=\"$RUNNER_TEMP/bin/assert_remote\" buck-out/komira/tools/build/ci/assert_remote/assert_remote.zig timeout-minutes 15",
    "uses komira-ai/komira/.github/actions/farm-connect with darwin-loopback-properties=${{ vars.FARM_MACOS_LOOPBACK_PROPERTIES }} with darwin-macos-hosts=${{ vars.FARM_DARWIN_MACOS_HOSTS }} with darwin-properties=${{ vars.FARM_DARWIN_ARM64_PROPERTIES }} with farm-address=${{ vars.FARM_ADDRESS }} with farm-instance=${{ vars.FARM_INSTANCE }} with farm-properties=${{ vars.FARM_LINUX_X86_64_PROPERTIES }} with tls=${{ vars.FARM_TLS || 'false' }} with ts-audience=${{ vars.TS_AUDIENCE }} with ts-client-id=${{ vars.TS_CLIENT_ID }} timeout-minutes 30",
    "uses komira-ai/komira/.github/actions/buck2-farm with args=build --target-platforms //platforms:darwin_arm64 //:mojo_macos with assert-remote=${{ runner.temp }}/bin/assert_remote with buck2=${{ runner.temp }}/bin/buck2 timeout-minutes 120",
    "uses komira-ai/komira/.github/actions/buck2-farm with args=build --target-platforms //platforms:darwin_arm64 //src/hostkeeper_daemon:hostkeeper[runnable] --out ${{ runner.temp }}/mojo-unsigned/hostkeeper with assert-remote=${{ runner.temp }}/bin/assert_remote with buck2=${{ runner.temp }}/bin/buck2 timeout-minutes 30",
    "uses komira-ai/komira/.github/actions/buck2-farm with args=build --target-platforms //platforms:darwin_arm64 //src/hostkeeper_hk:hk[runnable] --out ${{ runner.temp }}/mojo-unsigned/hk with assert-remote=${{ runner.temp }}/bin/assert_remote with buck2=${{ runner.temp }}/bin/buck2 timeout-minutes 30",
    "uses komira-ai/komira/.github/actions/buck2-farm with args=build --target-platforms //platforms:darwin_arm64 //examples/hello/mojo:hello[runnable] --out ${{ runner.temp }}/mojo-unsigned/hello with assert-remote=${{ runner.temp }}/bin/assert_remote with buck2=${{ runner.temp }}/bin/buck2 timeout-minutes 30",
    "uses komira-ai/komira/.github/actions/buck2-farm with args=build --target-platforms //platforms:darwin_arm64 //src/hostkeeper_bootstrap:hostkeeper-bootstrap[runnable] --out ${{ runner.temp }}/mojo-unsigned/hostkeeper-bootstrap with assert-remote=${{ runner.temp }}/bin/assert_remote with buck2=${{ runner.temp }}/bin/buck2 timeout-minutes 30",
    "uses komira-ai/komira/.github/actions/buck2-farm with args=build --target-platforms //platforms:darwin_arm64 //src/hostkeeper_launchd:launchd_device[runnable] --out ${{ runner.temp }}/mojo-unsigned/launchd_device with assert-remote=${{ runner.temp }}/bin/assert_remote with buck2=${{ runner.temp }}/bin/buck2 timeout-minutes 30",
    "run \"$RUNNER_TEMP/bin/buck2\" kill if ${{ always() && steps.buck2-check.outcome == 'success' }} timeout-minutes 5",
    "uses actions/upload-artifact with if-no-files-found=error with name=mojo-unsigned-macos-arm64 with path=${{ runner.temp }}/mojo-unsigned with retention-days=90 timeout-minutes 10",
];

/// The steps of [`JOB`], in order, as [`shape`] writes them.
pub const STEPS: [&str; 7] = [
    "uses actions/checkout with persist-credentials=false timeout-minutes 10",
    "run rustup toolchain install timeout-minutes 10",
    "run cargo xtask release set-version --version \"$RELEASE_VERSION\" timeout-minutes 15",
    "run cargo xtask --help timeout-minutes 10",
    "uses tailscale/github-action with audience=${{ vars.TS_AUDIENCE }} with oauth-client-id=${{ vars.TS_CLIENT_ID }} with sha256sum=c6f99a5d774c7783b56902188d69e9756fc3dddfb08ac6be4cb2585f3fecdc32 with tags=tag:ci with use-cache=false with version=1.94.2 timeout-minutes 10",
    concat!(
        "run cargo xtask mac-farm --address \"$FARM_ADDRESS\" --instance \"$FARM_INSTANCE\" --tls \"$FARM_TLS\" --properties \"$FARM_PROPERTIES\" --scratch \"$RUNNER_TEMP/mac-farm\" --summary \"$GITHUB_STEP_SUMMARY\" --env \"RELEASE_COMMIT=$RELEASE_COMMIT\" --output target/release/hostkeeper --output target/release/hk --output target/release/hello --output target/release/hostkeeper-bootstrap -- build --locked --release -p hostkeeper --bin hostkeeper -p hostkeeper-hk --bin hk -p hello --bin hello -p hostkeeper-bootstrap --bin hostkeeper-bootstrap",
        " env FARM_ADDRESS=${{ vars.FARM_ADDRESS }} env FARM_INSTANCE=${{ vars.FARM_INSTANCE }} env FARM_PROPERTIES=${{ vars.FARM_DARWIN_ARM64_PROPERTIES }} env FARM_TLS=${{ vars.FARM_TLS || 'false' }} env RELEASE_COMMIT=${{ github.sha }} timeout-minutes 50",
    ),
    "uses actions/upload-artifact with if-no-files-found=error with name=macho-unsigned-macos-arm64 with path=target/release/hostkeeper\ntarget/release/hk\ntarget/release/hello\ntarget/release/hostkeeper-bootstrap\n with retention-days=90 timeout-minutes 10",
];

/// The top-level keys of [`FILE`], exactly: a workflow-level `env:` or `defaults:` would change
/// how every step of the job that holds the token runs.
pub const TOP_LEVEL: [&str; 4] = ["jobs", "name", "on", "permissions"];

/// What a [`FILE`] whose `on` is anything else is refused with.
pub const ON_PROBLEM: &str = "mac-farm.yml: on must be workflow_call with exactly the input `version`: `type: string`, `required: true` and a description";

/// Whether the `uses:` value `value` in `file` is the one local call the pin rule lets through:
/// [`CALL`] in artifacts.yml ([`artifacts_problems`] holds it to [`CALLER_JOB`]).
pub fn local_call_allowed(file: &str, value: &str) -> bool {
    file == "artifacts.yml" && value == CALL
}

/// Whether the job `name` of `file` is [`CALLER_JOB`] calling [`CALL`]: it has no runner of its
/// own, the called job's is held by [`file_problems`].
pub fn calls_farm(file: &str, name: &str, job: &Node) -> bool {
    file == "artifacts.yml" && name == CALLER_JOB && text_of(Some(job), "uses") == Some(CALL)
}

/// The scalar entries of the mapping `key` of `node`, sorted by key.
fn sorted(node: &Node, key: &str) -> BTreeMap<String, String> {
    entry(node, key)
        .map_or(&[][..], entries)
        .iter()
        .filter_map(|(k, v)| Some((k.as_str()?.to_owned(), v.as_str()?.to_owned())))
        .collect()
}

/// Whether the mapping `key` of `node` is exactly `want`.
fn exactly(node: &Node, key: &str, want: &[(&str, &str)]) -> bool {
    sorted(node, key)
        == want
            .iter()
            .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
            .collect()
}

/// The keys of the mapping `node` outside `allowed`.
fn other_keys<'a>(node: &'a Node, allowed: &[&str]) -> Vec<&'a str> {
    entries(node)
        .iter()
        .filter_map(|(k, _)| k.as_str())
        .filter(|k| !allowed.contains(k))
        .collect()
}

/// The step as [`STEPS`] writes it: its `run:` or its action (without the pin, which
/// [`super::lint`] holds), then its `with:` and its `env:`, each sorted by key, then its `if:`
/// and its `id`, then its timeout. Its name is free.
pub fn shape(step: &Node) -> String {
    let mut shape = match text_of(Some(step), "run") {
        Some(run) => format!("run {}", run.trim_end()),
        None => {
            let action = text_of(Some(step), "uses").unwrap_or_default();
            format!(
                "uses {}",
                action.split_once('@').map_or(action, |(path, _)| path)
            )
        }
    };
    for key in ["with", "env"] {
        for (k, v) in sorted(step, key) {
            shape.push_str(&format!(" {key} {k}={v}"));
        }
    }
    if let Some(condition) = text_of(Some(step), "if") {
        shape.push_str(&format!(" if {condition}"));
    }
    if let Some(id) = text_of(Some(step), "id") {
        shape.push_str(&format!(" id {id}"));
    }
    if let Some(minutes) = text_of(Some(step), "timeout-minutes") {
        shape.push_str(&format!(" timeout-minutes {minutes}"));
    }
    shape
}

/// The jobs of `doc` whose needs, at any depth, include [`HOSTED_JOB`] or [`CALLER_JOB`], in
/// the order of the file.
pub fn after_compile(doc: &Node) -> Vec<String> {
    let jobs = entry(doc, "jobs").map_or(&[][..], entries);
    let needs: BTreeMap<&str, Vec<String>> = jobs
        .iter()
        .filter_map(|(name, j)| Some((name.as_str()?, names(entry(j, "needs")))))
        .collect();
    let compiled = |start: &str| {
        let mut seen = vec![start.to_owned()];
        let mut todo = vec![start.to_owned()];
        while let Some(name) = todo.pop() {
            for need in needs.get(name.as_str()).map_or(&[][..], Vec::as_slice) {
                if need == HOSTED_JOB || need == CALLER_JOB {
                    return true;
                }
                if !seen.contains(need) {
                    seen.push(need.clone());
                    todo.push(need.clone());
                }
            }
        }
        false
    };
    jobs.iter()
        .filter_map(|(name, _)| name.as_str())
        .filter(|name| compiled(name))
        .map(str::to_owned)
        .collect()
}

/// Whether `condition`, the `if:` of a job after the compile jobs, starts with
/// [`AFTER_COMPILE`] as a whole term.
fn starts_after_compile(condition: Option<&str>) -> bool {
    condition
        .and_then(|c| c.strip_prefix(AFTER_COMPILE))
        .is_some_and(|rest| rest == " }}" || rest.starts_with(" && "))
}

/// One line per rule of this module that `doc`, artifacts.yml, breaks.
pub fn artifacts_problems(doc: &Node) -> Vec<String> {
    let mut problems = Vec::new();
    for name in after_compile(doc) {
        if !starts_after_compile(text_of(job(doc, &name), "if")) {
            problems.push(format!(
                "artifacts.yml: job {name} needs {HOSTED_JOB} or {CALLER_JOB}, one of which every \
                 run skips, so its `if:` must start with `{AFTER_COMPILE}`"
            ));
        }
    }
    if text_of(job(doc, HOSTED_JOB), "if") != Some(HOSTED_IF) {
        problems.push(format!(
            "artifacts.yml: job {HOSTED_JOB} needs the exact `if: {HOSTED_IF}`"
        ));
    }
    for (name, j) in entry(doc, "jobs").map_or(&[][..], entries) {
        let name = name.as_str().unwrap_or_default();
        if name != CALLER_JOB && text_of(Some(j), "uses") == Some(CALL) {
            problems.push(format!(
                "artifacts.yml: job {name} calls {FILE}; only {CALLER_JOB} may"
            ));
        }
    }
    let Some(j) = job(doc, CALLER_JOB) else {
        problems.push(format!("artifacts.yml: has no job {CALLER_JOB}"));
        return problems;
    };
    let who = format!("artifacts.yml: job {CALLER_JOB}");
    if text_of(Some(j), "if") != Some(FARM_IF) {
        problems.push(format!("{who} needs the exact `if: {FARM_IF}`"));
    }
    for key in other_keys(j, &CALLER_KEYS) {
        problems.push(format!("{who} has the key {key}"));
    }
    if names(entry(j, "needs")) != ["version"] {
        problems.push(format!("{who} must need exactly [\"version\"]"));
    }
    if !exactly(j, "permissions", &PERMISSIONS) {
        problems.push(format!(
            "{who} must grant exactly `contents: read` and `id-token: write`"
        ));
    }
    if text_of(Some(j), "uses") != Some(CALL) {
        problems.push(format!("{who} must call {CALL}"));
    }
    if !exactly(j, "with", &CALL_WITH) {
        problems.push(format!("{who} must pass exactly {CALL_WITH:?}"));
    }
    problems
}

/// Whether `on` is exactly `workflow_call` with the one input [`INPUT`].
fn called_only(on: Option<&Node>) -> bool {
    let Some(on) = on.filter(|on| matches!(on.value, Value::Map(_))) else {
        return false;
    };
    let Some(call) = entry(on, "workflow_call") else {
        return false;
    };
    let inputs = entry(call, "inputs");
    let input = inputs.and_then(|i| entry(i, INPUT));
    triggers(on) == ["workflow_call"]
        && other_keys(call, &["inputs"]).is_empty()
        && inputs.is_some_and(|i| other_keys(i, &[INPUT]).is_empty())
        && input.is_some_and(|i| {
            other_keys(i, &["description", "required", "type"]).is_empty()
                && text_of(Some(i), "type") == Some("string")
                && text_of(Some(i), "required") == Some("true")
                && text_of(Some(i), "description").is_some_and(|d| !d.trim().is_empty())
        })
}

/// One line per rule of this module that `doc`, [`FILE`], breaks.
pub fn file_problems(doc: &Node) -> Vec<String> {
    let mut problems = Vec::new();
    if !called_only(entry(doc, "on")) {
        problems.push(ON_PROBLEM.to_owned());
    }
    for key in other_keys(doc, &TOP_LEVEL) {
        problems.push(format!("{FILE}: has the top-level key {key}"));
    }
    let jobs = entry(doc, "jobs").map_or(&[][..], entries);
    for (name, _) in jobs {
        let name = name.as_str().unwrap_or_default();
        if name != JOB && name != MOJO_JOB {
            problems.push(format!("job {name} is not a job of {FILE}"));
        }
    }
    for name in [JOB, MOJO_JOB] {
        let Some(j) = job(doc, name) else {
            problems.push(format!("{FILE}: has no job {name}"));
            continue;
        };
        problems.extend(job_problems(name, j));
    }
    problems.extend(pin_problems(doc));
    problems
}

/// What is wrong with the job `name` of [`FILE`], `j`: [`JOB`] or [`MOJO_JOB`].
fn job_problems(name: &str, j: &Node) -> Vec<String> {
    let mojo = name == MOJO_JOB;
    let (timeout, env, keys, steps, label) = if mojo {
        (
            MOJO_TIMEOUT_MINUTES,
            &MOJO_ENV[..],
            &MOJO_STEP_KEYS[..],
            &MOJO_STEPS[..],
            "MOJO_STEPS",
        )
    } else {
        (
            TIMEOUT_MINUTES,
            &ENV[..],
            &STEP_KEYS[..],
            &STEPS[..],
            "STEPS",
        )
    };
    let mut problems = Vec::new();
    let who = format!("{FILE}: job {name}");
    if text_of(Some(j), "if") != Some(FARM_IF) {
        problems.push(format!("{who} needs the exact `if: {FARM_IF}`"));
    }
    if text_of(Some(j), "runs-on") != Some(RUNNER) {
        problems.push(format!("{who} must run on {RUNNER}"));
    }
    if text_of(Some(j), "timeout-minutes") != Some(timeout) {
        problems.push(format!("{who} must have `timeout-minutes: {timeout}`"));
    }
    for key in other_keys(j, &JOB_KEYS) {
        problems.push(format!("{who} has the key {key}"));
    }
    if !exactly(j, "env", env) {
        problems.push(format!("{who} must have exactly the env {env:?}"));
    }
    if !exactly(j, "permissions", &PERMISSIONS) {
        problems.push(format!(
            "{who} must hold exactly `contents: read` and `id-token: write`"
        ));
    }
    problems.extend(step_problems(&who, j, keys, steps, label));
    problems
}

/// What is wrong with the pins of [`MOJO_JOB`]: every `uses:` of komira's farm-connect and
/// buck2-farm, and the `ref:` of the checkout of komira's assert_remote sources, name
/// [`KOMIRA_COMMIT`].
fn pin_problems(doc: &Node) -> Vec<String> {
    let Some(j) = job(doc, MOJO_JOB) else {
        return Vec::new();
    };
    let steps = match entry(j, "steps").map(|s| &s.value) {
        Some(Value::Seq(items)) => &items[..],
        _ => &[],
    };
    let mut problems = Vec::new();
    for step in steps {
        let uses = text_of(Some(step), "uses").unwrap_or_default();
        let pinned = [super::farm::FARM_CONNECT, super::farm::BUCK2_FARM]
            .iter()
            .filter_map(|action| super::farm::pin(uses, action))
            .next();
        let refs = entry(step, "with").and_then(|w| text_of(Some(w), "repository"));
        let checkout = refs
            .filter(|r| *r == super::farm::KOMIRA)
            .and_then(|_| entry(step, "with").and_then(|w| text_of(Some(w), "ref")));
        for commit in pinned.into_iter().chain(checkout) {
            if commit != KOMIRA_COMMIT {
                problems.push(format!(
                    "{FILE}: job {MOJO_JOB}: komira's actions and the sources of assert_remote must name the one commit {KOMIRA_COMMIT}, not {commit}"
                ));
            }
        }
    }
    problems
}

/// What is wrong with the steps of the job `j`, which must be `want` (each step with keys
/// among `keys`), as `who` says; `label` names the constant that holds them.
fn step_problems(who: &str, j: &Node, keys: &[&str], want: &[&str], label: &str) -> Vec<String> {
    let steps = match entry(j, "steps").map(|s| &s.value) {
        Some(Value::Seq(items)) => &items[..],
        _ => &[],
    };
    let mut problems = Vec::new();
    for (at, step) in steps.iter().enumerate() {
        for key in other_keys(step, keys) {
            problems.push(format!("{who} step {} has the key {key}", at + 1));
        }
    }
    if steps.len() != want.len() {
        problems.push(format!(
            "{who} has {} steps, not the {} of mac_farm::{label}",
            steps.len(),
            want.len()
        ));
    }
    for (at, (step, want)) in steps.iter().zip(want).enumerate() {
        let got = shape(step);
        if got != *want {
            problems.push(format!("{who} step {} is `{got}`, not `{want}`", at + 1));
        }
    }
    problems
}
