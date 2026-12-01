//! The update hook of the `pxe` .deb (docs/design/two-programs.md, section 6.1): the steps
//! hostkeeper's daemon runs as `pxe update-hook <step> [<staged release>] --params <file>`. The
//! manifest's hook command is `["/usr/lib/pxe/pxe", "update-hook"]`, and the daemon runs the
//! sealed copy of that file, `/var/lib/hostkeeper/packages/pxe/<version>/tree/usr/lib/pxe/pxe`;
//! nothing here derives a path from the running program.
//!
//! The package's version directory is sealed read-only by the daemon, so the boot sets live
//! beside it, in the package param `boot_dir` (`/var/lib/pxe`): `<boot_dir>/<version>/` is what
//! [`crate::fetch`] writes and `serve` serves, and `<boot_dir>/current` is a symlink to the
//! version served, which the unit's `serve --dir` names. Each step except `verify` holds an
//! exclusive, non-blocking `flock` on `boot_dir` for its whole run; a held lock fails the step
//! with the reason `locked`. Every step can be run again.
//!
//! - `prepare` ([`prepare`]): checks the settings file, the daemon config and the whole `serve`
//!   command line they make, then fetches and seals `<boot_dir>/<version>`. A sealed directory
//!   of that version with a boot set for every platform asked for is left as it is. It never
//!   changes `current` or the unit, so the server a client reaches is untouched.
//! - `cutover`: points `current` at the version (a new symlink renamed over the old) and
//!   restarts the unit, which is how the unit is first started: dpkg installed it and
//!   hostkeeper's apt activate enabled it through `[Install]`, and nothing starts it before. The
//!   unit is `Type=notify` and `serve` says it is ready only after its
//!   whole start, so the restart returns once `serve` is serving or has refused.
//! - `verify`: the unit is active, or the step is deferred (exit 75, `retry_after_secs` 2).
//! - `rollback`: with a previous version whose directory is there, points `current` back at it
//!   and restarts the unit (neither when `current` already points at it, as after a failed
//!   `prepare`); otherwise (a first install) stops the unit (`systemctl stop` exits 5
//!   for a unit that is not loaded, which a first install's rollback meets, and 5 is accepted)
//!   and removes `current`. The target's directory is then removed unless it is the previous.
//! - `cleanup`: removes every entry of `boot_dir` but `current` and the target.
//! - `uninstall`: removes `boot_dir` whole. The daemon has stopped the `run` units, and `apt`
//!   removes the unit file and its links with the package; the settings file is the operator's
//!   and stays.
//! - `reconcile`, the boot step (the manifest's `hook.boot`, [`RECONCILE_STEP`]), which the
//!   daemon runs at each of its starts and after a force has switched the package, before it
//!   starts the unit: when `current` already points at the target's directory it does nothing;
//!   otherwise it does what `prepare` does (fetch and seal the target's boot sets, or keep them
//!   when they are sealed already), then points `current` at the target and runs `systemctl
//!   try-restart` of the unit, which restarts a running server on the new boot sets and starts
//!   none (the force starts it). So the unit never serves the boot sets of another version than
//!   the package's after a force, and a target whose boot sets cannot be fetched is refused (the
//!   force fails `boot_step_failed` and the unit is not started). It runs with no step before it
//!   and can be run again; `updater.after_force` changes nothing, since the hook keeps no record.
//!
//! `prepare` is also given the staged release directory, which must be byte for byte the params'
//! `updater.staged_release` (a step given another is refused as `bad_params`); it is not
//! otherwise used, since the boot sets are not part of the package.
//!
//! The package params are `release`, `settings`, `boot_dir` and `unit` ([`params`]); the
//! updater's `updater.target_version` and `updater.previous_version` name the versions.
//!
//! A step that fails or is deferred prints `pxe <step>: <text>` on standard error and one JSON
//! report as the last line of standard output ([`hostkeeper_hook::Report`]); one that succeeds
//! prints nothing on standard output. Exit 0 is success, 1 failure, 75 deferred.
//!
//! `systemctl` is run as `/usr/bin/systemctl` with an empty environment, through the
//! [`Systemctl`] port.

mod boot;
mod lock;
mod params;
pub(crate) mod prepare;
mod steps;
mod systemctl;

use std::io::Write;
use std::path::Path;

use hostkeeper_hook::{Class, Outcome, Params, Report, STAGED_RELEASE_KEY, Step};

pub(crate) use prepare::{FetchJob, fetch_with};
pub(crate) use systemctl::{HostSystemctl, Systemctl};

use params::HookParams;

/// What the steps take from their host: the user the settings file, the daemon config, `gh` and
/// the trusted root must belong to (root), `systemctl`, and the download of the boot sets (run
/// as that user's files require).
pub(crate) struct Host<'a> {
    pub(crate) owner: u32,
    pub(crate) systemctl: &'a dyn Systemctl,
    pub(crate) fetch: &'a dyn Fn(&FetchJob, u32) -> Result<crate::seal::Seal, String>,
}

/// How a step ended other than in success: the exit status, the report and the text for the
/// operator.
#[derive(Debug)]
pub(crate) struct Failure {
    outcome: Outcome,
    report: Report,
    text: String,
}

impl Failure {
    fn new(outcome: Outcome, class: Class, reason: &str, text: String) -> Failure {
        Failure {
            outcome,
            report: Report {
                class,
                reason: Some(reason.to_owned()),
                detail: Some(text.clone()),
                ..Report::default()
            },
            text,
        }
    }

    /// A failure of the host or its settings, not of the release.
    fn environment(reason: &str, text: String) -> Failure {
        Failure::new(Outcome::Failure, Class::Environment, reason, text)
    }

    /// A filesystem error at `path`: the reason `io_failed`, of class `environment`.
    fn io(path: &Path, error: &std::io::Error) -> Failure {
        Failure::environment("io_failed", format!("{}: {error}", path.display()))
    }

    /// A failure of the release.
    fn release(reason: &str, text: String) -> Failure {
        Failure::new(Outcome::Failure, Class::Release, reason, text)
    }

    /// A step to run again later.
    fn deferred(reason: &str, retry_after_secs: u64, text: String) -> Failure {
        let mut failure = Failure::new(Outcome::Deferred, Class::Environment, reason, text);
        failure.report.retry_after_secs = Some(retry_after_secs);
        failure
    }
}

/// The name of the hook's boot step, the manifest's `hook.boot`.
pub(crate) const RECONCILE_STEP: &str = "reconcile";

/// Runs `step` as the params file `params` says; `staged` is the staged release directory
/// `prepare` was given. Returns the exit status. Human text goes to `err`, the JSON report of a
/// failed or deferred step to `out`.
pub(crate) fn run(
    host: &Host<'_>,
    step: Step,
    params: &Path,
    staged: Option<&Path>,
    out: &mut dyn Write,
    err: &mut dyn Write,
) -> u8 {
    let ran = execute(host, step, params, staged, err);
    ended(&step.to_string(), ran, out, err)
}

/// Runs the boot step [`RECONCILE_STEP`] as the params file `params` says, and reports it as
/// [`run`] reports a step.
pub(crate) fn run_reconcile(
    host: &Host<'_>,
    params: &Path,
    out: &mut dyn Write,
    err: &mut dyn Write,
) -> u8 {
    let ran = read_params(params)
        .and_then(|read| HookParams::of(&read, true))
        .and_then(|params| steps::reconcile(host, &params, err));
    ended(RECONCILE_STEP, ran, out, err)
}

/// The exit status of the step `name` that ended as `ran`: 0, or the failure said on `err` and
/// reported on `out`.
fn ended(name: &str, ran: Result<(), Failure>, out: &mut dyn Write, err: &mut dyn Write) -> u8 {
    match ran {
        Ok(()) => 0,
        Err(failure) => {
            drop(writeln!(err, "pxe {name}: {}", failure.text));
            drop(failure.report.write_to(out));
            u8::try_from(failure.outcome.code()).unwrap_or(1)
        }
    }
}

/// The params file `params_file`, read: `bad_params` when it does not read.
fn read_params(params_file: &Path) -> Result<Params, Failure> {
    Params::read(params_file)
        .map_err(|e| Failure::environment("bad_params", format!("{}: {e}", params_file.display())))
}

/// Reads the params, then runs the step.
fn execute(
    host: &Host<'_>,
    step: Step,
    params_file: &Path,
    staged: Option<&Path>,
    err: &mut dyn Write,
) -> Result<(), Failure> {
    let read = read_params(params_file)?;
    if let Some(given) = staged {
        match read.staged_release() {
            Some(known) if known.as_os_str() == given.as_os_str() => {}
            _ => {
                return Err(Failure::environment(
                    "bad_params",
                    format!(
                        "prepare was given {}, which is not the params' {STAGED_RELEASE_KEY}",
                        given.display()
                    ),
                ));
            }
        }
    }
    let params = HookParams::of(&read, !matches!(step, Step::Verify | Step::Uninstall))?;
    match step {
        Step::Prepare => prepare::prepare(host, &params, err),
        Step::Cutover => steps::cutover(host, &params),
        Step::Verify => steps::verify(host, &params),
        Step::Rollback => steps::rollback(host, &params),
        Step::Cleanup => steps::cleanup(&params),
        Step::Uninstall => steps::uninstall(&params),
        Step::Drain | Step::Resume => Err(Failure::environment(
            "unsupported_step",
            "the pxe hook has no such step".to_owned(),
        )),
    }
}

#[cfg(test)]
pub(crate) mod tests;
