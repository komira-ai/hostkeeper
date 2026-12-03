//! The daemon's built-in steps (packages-lifecycle.md section 6.3): the steps of a service whose
//! version has no hook command, shipped code like an installer, which the step runner runs in
//! place of a hook ([`hostkeeper_steps::StepRunner::with_builtin`]).
//!
//! | Step | Does |
//! |---|---|
//! | `prepare`, `cleanup`, `uninstall` | Nothing |
//! | `cutover` | Restarts every `run` unit and waits, within the step's bound, for the run set to be live (one of its units active); a set none of whose units is active in time is `Failed`, `release`, [`REASON_UNIT_INACTIVE`] |
//! | `verify` | Passes when the run set is live (one of its units active) and the health URL, if any, answers 2xx; otherwise defers ([`VERIFY_RETRY_SECS`]), until the runner's verify window is over |
//! | `rollback` | Restarts the `run` units of the release `current` was switched back to; for a first install, whose package the switch removed, nothing |
//!
//! A force also watches the units it saw active for `force_settle_secs`
//! ([`start_and_settle`]); the built-in steps do not.
//!
//! A run set is live when any one of its units is active, as the observer reads it
//! (`hostkeeper_observe`): a standby unit kept inactive by design (one of tierstore's two
//! instances) neither fails a cutover nor holds a verify (design 5.6 and 5.8).
//!
//! They apply to a repository version (one with `target.json`, [`crate::target`]) whose manifest
//! names no hook command. The daemon's own service runs [`BUILTIN_EXIT`], every step
//! exiting 0, whatever its version: its unit runs the daemon, and its new binary switches once it
//! has started ([`crate::own_package`]); so does a version of another service without
//! `target.json`.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use hostkeeper_config::manifest::{Expected, HostkeeperVersion, Manifest};
use hostkeeper_config::names::{ServiceName, Version};
use hostkeeper_hook::Step;
use hostkeeper_observe::{HealthView, Observer};
use hostkeeper_placed::UnitControl;
use hostkeeper_steps::{BUILTIN_EXIT, Bound, Builtin, Clock, StepExit, UpdateOrder};

use crate::target::{self, TARGET_FILE};
use crate::verbs::force::SELF_SERVICE;

/// The reason of a `cutover` whose `run` unit did not become active within the step's bound.
pub const REASON_UNIT_INACTIVE: &str = "unit_inactive";
/// The reason of a `verify` that defers: no `run` unit is active, or the health URL did not
/// answer 2xx.
pub const REASON_NOT_SERVING: &str = "not_serving";
/// The seconds a deferring `verify` asks to be run again after.
pub const VERIFY_RETRY_SECS: u64 = 5;
/// How often a unit is asked whether it is active, in seconds of the daemon's clock: a force's
/// look ([`crate::verbs::force::FORCE_POLL_SECS`]).
pub const POLL_SECS: u64 = crate::verbs::force::FORCE_POLL_SECS;

/// What the built-in steps look at the host through.
#[derive(Clone)]
pub struct BuiltinPorts {
    pub units: Arc<dyn UnitControl + Send + Sync>,
    pub clock: Arc<dyn Clock>,
    pub observer: Arc<Observer>,
    /// The packages directory, as the observer reads it.
    pub packages: PathBuf,
    /// The daemon's binary directory, as the observer reads it.
    pub binaries: PathBuf,
    pub own: HostkeeperVersion,
}

/// The built-in steps over `ports`, for the step runner.
pub fn builtin(ports: BuiltinPorts) -> Builtin {
    Arc::new(move |step: Step, order: &UpdateOrder, bound: Bound| run(&ports, step, order, bound))
}

/// Starts each of `run`, then asks after them until one has been seen active, every
/// [`POLL_SECS`] on `clock`, within `bound_secs` of the start: the run set is live, as the
/// observer reads it, and a unit kept inactive by design is a standby. An answer that is an error
/// counts as not active; an empty `run` has nothing to wait for. `Err` names what failed to
/// start, or every unit when none was active in time.
pub fn start_and_wait(
    units: &dyn UnitControl,
    clock: &dyn Clock,
    run: &[String],
    bound_secs: u64,
    bound_name: &str,
) -> Result<(), String> {
    wait_live(units, clock, run, bound_secs, bound_name).map(drop)
}

/// [`start_and_wait`], then the force's settle: the units seen active when the run set was live
/// are watched for `settle_secs` more, every [`POLL_SECS`] on `clock`. A watched unit that is not
/// active at a look (not loaded, or loaded and not running, or not answering) is started once
/// more, each unit once, and the window begins again at that start; a watched unit that was
/// started again and is not active at a later look, or whose start fails, is an `Err` naming it.
/// A unit not active at the look that found the set live is not watched, whether a standby or a
/// sibling slow to start: the run set is live as the observer reads it, one unit active. The last
/// look of the window is the last thing asked of the units.
pub fn start_and_settle(
    units: &dyn UnitControl,
    clock: &dyn Clock,
    run: &[String],
    start_secs: u64,
    start_name: &str,
    settle_secs: u64,
) -> Result<(), String> {
    let watched = wait_live(units, clock, run, start_secs, start_name)?;
    settle(units, clock, &watched, settle_secs)
}

/// Starts each of `run` and waits for the run set to be live as [`start_and_wait`] does; the
/// units found active at the look that ended the wait, in the order of `run`.
fn wait_live(
    units: &dyn UnitControl,
    clock: &dyn Clock,
    run: &[String],
    bound_secs: u64,
    bound_name: &str,
) -> Result<Vec<String>, String> {
    for unit in run {
        units.start_unit(unit).map_err(|error| error.to_string())?;
    }
    // The wait is of this process, so of this boot: the monotonic clock alone measures it, and an
    // unreadable boot id never makes it endless.
    let began = clock.mono_secs();
    loop {
        let active = active_units(units, run);
        if run.is_empty() || !active.is_empty() {
            return Ok(active);
        }
        let spent = clock.mono_secs().saturating_sub(began);
        if spent >= bound_secs {
            let names: Vec<&str> = run.iter().map(String::as_str).collect();
            return Err(format!(
                "not active within {bound_name} ({bound_secs}): {}",
                names.join(", ")
            ));
        }
        clock.sleep_secs(POLL_SECS.min(bound_secs - spent));
    }
}

/// Watches `watched` for `settle_secs` of `clock`, as [`start_and_settle`] says.
fn settle(
    units: &dyn UnitControl,
    clock: &dyn Clock,
    watched: &[String],
    settle_secs: u64,
) -> Result<(), String> {
    let mut restarted: BTreeSet<&str> = BTreeSet::new();
    let mut began = clock.mono_secs();
    loop {
        let down: Vec<&str> = watched
            .iter()
            .map(String::as_str)
            .filter(|unit| !units.is_active(unit).unwrap_or(false))
            .collect();
        let again: Vec<&str> = down
            .iter()
            .copied()
            .filter(|unit| restarted.contains(unit))
            .collect();
        if !again.is_empty() {
            return Err(format!(
                "{}: was active, stopped, and was not active again after one more start, within force_settle_secs ({settle_secs})",
                again.join(", ")
            ));
        }
        if !down.is_empty() {
            for unit in &down {
                units.start_unit(unit).map_err(|error| {
                    format!("{unit}: was active, stopped, and starting it again failed: {error}")
                })?;
                restarted.insert(unit);
            }
            began = clock.mono_secs();
            // The next look is a poll later: a unit started a moment ago is not asked at once.
            clock.sleep_secs(POLL_SECS.min(settle_secs));
            continue;
        }
        let spent = clock.mono_secs().saturating_sub(began);
        if spent >= settle_secs {
            return Ok(());
        }
        clock.sleep_secs(POLL_SECS.min(settle_secs - spent));
    }
}

/// The units of `run` that are active now, in order: an answer that is an error is not active.
fn active_units(units: &dyn UnitControl, run: &[String]) -> Vec<String> {
    run.iter()
        .filter(|unit| units.is_active(unit).unwrap_or(false))
        .cloned()
        .collect()
}

/// Whether the run set `run` is live: one of its units is active (an answer that is an error is
/// not), or it has none.
fn is_live(units: &dyn UnitControl, run: &[String]) -> bool {
    run.is_empty()
        || run
            .iter()
            .any(|unit| units.is_active(unit).unwrap_or(false))
}

/// The exit of a step that failed or deferred for `reason`, with `detail`.
fn exit(code: i32, class: &str, reason: &str, detail: &str, retry: Option<u64>) -> StepExit {
    let mut line = serde_json::json!({"class": class, "reason": reason, "detail": detail});
    if let Some(secs) = retry {
        line["retry_after_secs"] = serde_json::json!(secs);
    }
    StepExit {
        code: Some(code),
        last_line: Some(line.to_string()),
        stderr_tail: Vec::new(),
    }
}

/// Whether the version directory `dir` holds `target.json`: a repository version.
fn has_target(dir: &Path) -> bool {
    std::fs::symlink_metadata(dir.join(TARGET_FILE)).is_ok()
}

/// The manifest of the version in `dir` at `version` of `service`: of a repository version;
/// `None` for a version without `target.json`, `Err` for one whose manifest does not read.
fn repository_manifest(
    ports: &BuiltinPorts,
    service: &str,
    version: &str,
    dir: &Path,
) -> Option<Result<Manifest, String>> {
    if !has_target(dir) {
        return None;
    }
    let expected = || -> Result<Expected, String> {
        Ok(Expected {
            name: ServiceName::new(service).map_err(|e| e.to_string())?,
            version: Version::new(version).map_err(|e| e.to_string())?,
            platform: hostkeeper_config::platform::Platform::current(),
        })
    };
    Some(expected().and_then(|expected| {
        target::manifest(dir, &expected, &ports.own).map_err(|e| e.to_string())
    }))
}

/// One built-in step of `order`.
fn run(ports: &BuiltinPorts, step: Step, order: &UpdateOrder, bound: Bound) -> StepExit {
    if order.service == SELF_SERVICE {
        // hostkeeper's own steps restart nothing: its unit runs this daemon, and its new binary
        // switches once it has started ([`crate::own_package`]).
        return BUILTIN_EXIT;
    }
    let (version, dir) = match (step, &order.previous, order.previous_version.as_deref()) {
        (Step::Rollback, Some(previous), Some(version)) => (version, previous.dir()),
        _ => (order.target_version.as_str(), order.staged.dir()),
    };
    let manifest = match repository_manifest(ports, &order.service, version, dir) {
        None => return BUILTIN_EXIT,
        Some(Ok(manifest)) => manifest,
        Some(Err(why)) => return exit(1, "release", "manifest_invalid", &why, None),
    };
    let bound_secs = match bound {
        Bound::Secs(secs) => secs.get(),
        Bound::Unbounded => u64::MAX,
    };
    match step {
        Step::Prepare | Step::Cleanup | Step::Uninstall | Step::Drain | Step::Resume => {
            BUILTIN_EXIT
        }
        // A first install has nothing to start again: the switch back removed its package.
        Step::Rollback if order.previous.is_none() => BUILTIN_EXIT,
        Step::Cutover | Step::Rollback => restart(ports, &manifest.run, bound_secs, step),
        Step::Verify => verify(ports, &manifest.name, &manifest.run),
    }
}

/// Stops and starts every unit of `run`, then waits for the run set to be live.
fn restart(ports: &BuiltinPorts, run: &[String], bound_secs: u64, step: Step) -> StepExit {
    let stopped = run.iter().try_for_each(|unit| {
        ports
            .units
            .stop_unit(unit)
            .map_err(|error| error.to_string())
    });
    let started = stopped.and_then(|()| {
        start_and_wait(
            &*ports.units,
            &*ports.clock,
            run,
            bound_secs,
            &format!("the {} bound", step.name()),
        )
    });
    match started {
        Ok(()) => BUILTIN_EXIT,
        Err(why) => exit(1, "release", REASON_UNIT_INACTIVE, &why, None),
    }
}

/// Whether the run set `run` is live (one of its units active) and the health URL of `service`
/// answers 2xx.
fn verify(ports: &BuiltinPorts, service: &ServiceName, run: &[String]) -> StepExit {
    let inactive: Vec<&str> = match is_live(&*ports.units, run) {
        true => Vec::new(),
        false => run.iter().map(String::as_str).collect(),
    };
    let defer = |detail: &str| {
        exit(
            75,
            "environment",
            REASON_NOT_SERVING,
            detail,
            Some(VERIFY_RETRY_SECS),
        )
    };
    if !inactive.is_empty() {
        return defer(&format!("not active: {}", inactive.join(", ")));
    }
    let health = crate::observer::observe(
        &ports.observer,
        &ports.packages,
        &ports.binaries,
        &ports.own,
        service,
    );
    match health.map(|seen| seen.health) {
        Some(HealthView::Unhealthy { reason }) => {
            defer(&format!("the health URL is {}", reason.token()))
        }
        _ => BUILTIN_EXIT,
    }
}

#[cfg(test)]
#[path = "builtin_tests.rs"]
mod tests;
