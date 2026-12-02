//! Steps 7 to 18 of a force (design section 5.6), under the service's lock only, each part
//! journaled in the force record before the next begins:
//!
//! 9. the `run` units of the version left and those of the target are stopped (the union of the
//!    two lists); a unit that is not running is no error, and a manifest of the version left that
//!    cannot be read is logged and leaves the target's units to stop alone;
//! 10. nothing: no version this daemon stages places a path of its own, so there is none to
//!     unlink;
//! 11. the target's installer activates it ([`crate::repository::Repository::activate_version`]):
//!     its tree checked against its seal first, the package installed, its units enabled, and
//!     `current` switched to the target; `previous` becomes the version left, and a switch to the
//!     version `current` names changes nothing;
//! 12. nothing, for the same reason;
//! 13. `daemon-reload`; then step 13a, the reconcile: the target's `[hook] boot` step, from
//!     `current`, as the daemon's start runs it but with `updater.after_force = true` in its params ([`crate::boot_step`]), so
//!     that what the hook sets up and keeps (its record, the holds and drains of the update the
//!     force stopped, files its steps make) is put right before the target runs. It must exit 0,
//!     or the force fails `boot_step_failed` and starts nothing. A target whose manifest runs no
//!     unit and has a hook command makes its whole effect in its hook: with no boot step the
//!     force has applied nothing of it, and fails `hook_not_run` rather than report the host
//!     converged. A target with run units and no boot step runs nothing here;
//! 14. and 15. the target's `run` units are started, and the run set must be seen live (one of
//!     its units active, as the observer reads a run set; a standby unit kept inactive by design
//!     fails nothing) within `force_start_secs`, polled on the daemon's clock; then the units seen
//!     active are watched for `force_settle_secs` more, and one that stops is started once more
//!     ([`crate::builtin::start_and_settle`]), the last look being the last thing before the
//!     verdict;
//! 16. the verdict, `Succeeded` or `Failed` with `link_failed` (steps 9 to 12),
//!     `daemon_reload_failed` (step 13), `boot_step_failed` or `hook_not_run` (step 13a) or
//!     `start_failed` (steps 14 and 15, the settle included). The force record keeps
//!     `start_failed` for the two of step 13a, which an earlier release reads; the step record's
//!     reason, which the reply and the heartbeat carry, names them;
//! 18. when the force switched `current` to another version, the prune, whatever the verdict
//!     ([`crate::prune::confirmed_switch`]), after the force lock point
//!     ([`crate::prune::ForceLockPoint`]).
//!
//! Step 17, the report, is the verdict in the record: the status read model reports it
//! ([`crate::ServiceStatus::forced`]). After a failure the host stays where it is: nothing is
//! rolled back, the daemon does not try again, and the repair is a second force. Every part is
//! safe to run twice (the boot step is the hook's reconcile, which a daemon's start runs again
//! too), so a force journaled with no verdict is run again from its top. A boot step whose unit
//! cannot be stopped ends the force `boot_step_failed` and keeps the service's lock for good, as
//! at the daemon's start (`unstoppable_unit`).

use std::collections::BTreeSet;

use hostkeeper_config::manifest::{Expected, Manifest};
use hostkeeper_config::names::{ServiceName, Version};
use hostkeeper_hook::{Class, Phase, Verdict};
use hostkeeper_steps::record::{Record, State};
use hostkeeper_steps::{
    ForceFailure, ForcePhase, ForceRecord, ForceVerdict, Layout, RecordStore, StepExit,
};

use super::Target;
use crate::boot::ALERT_UNSTOPPABLE;
use crate::boot_step::{self, Caller, NotRun};
use crate::executor::{Ctx, Reply};
use crate::locks::ServiceGuard;
use crate::prune;
use crate::refusal::Refusal;

/// The alert of a force that ended `Failed` once it had begun to change the host.
pub const ALERT_FORCE_FAILED: &str = "force_failed";
/// The reason of a force whose target's boot step (step 13a) did not exit 0, or could not run.
pub const REASON_BOOT_STEP_FAILED: &str = "boot_step_failed";
/// The reason of a force whose target runs no unit and has a hook but no boot step (step 13a):
/// its hook is its whole effect, and the force ran none of it.
pub const REASON_HOOK_NOT_RUN: &str = "hook_not_run";

/// What failed, once the force had begun to change the host.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Failure {
    /// Steps 9 to 12: `link_failed`.
    Link,
    /// Step 13: `daemon_reload_failed`.
    Reload,
    /// Step 13a: the boot step, `boot_step_failed`.
    BootStep,
    /// Step 13a: a hook-only target with no boot step, `hook_not_run`.
    HookNotRun,
    /// Steps 14 and 15: `start_failed`.
    Start,
}

impl Failure {
    /// What the force record keeps: a failure of step 13a is kept as `start_failed`, one of the
    /// tokens an earlier release reads (none of the target's units was started).
    fn recorded(self) -> ForceFailure {
        match self {
            Failure::Link => ForceFailure::LinkFailed,
            Failure::Reload => ForceFailure::DaemonReloadFailed,
            Failure::BootStep | Failure::HookNotRun | Failure::Start => ForceFailure::StartFailed,
        }
    }

    /// The reason the step record, the reply and the heartbeat give.
    fn token(self) -> &'static str {
        match self {
            Failure::BootStep => REASON_BOOT_STEP_FAILED,
            Failure::HookNotRun => REASON_HOOK_NOT_RUN,
            Failure::Link | Failure::Reload | Failure::Start => self.recorded().token(),
        }
    }
}

/// Why the parts of a force stopped before the end.
enum Stop {
    /// A part failed: the force ends `Failed` with this reason, and the text says what failed.
    Failed(Failure, String),
    /// The boot step's unit could not be stopped: the force ends `Failed` with
    /// `boot_step_failed`, and the service's lock is kept for good.
    Stuck(String),
    /// The record could not be written: the force stops without a verdict, and a resend of the
    /// order, or the next start, runs it again from its top.
    Journal(Reply),
}

/// A part of steps 9 to 12 that failed.
fn link_failed(error: impl ToString) -> Stop {
    Stop::Failed(Failure::Link, error.to_string())
}

/// Steps 8 to 18 for the force `force` journals in `rec`, to `target`, with `held` the service's
/// lock, which is kept for good when the boot step's unit could not be stopped.
pub(super) fn run(
    ctx: &Ctx,
    held: ServiceGuard<'_>,
    mut rec: Record,
    mut force: ForceRecord,
    target: &Target,
) -> Reply {
    let service = &target.manifest.name;
    let store = ctx.store(service);
    let mut stuck = false;
    let failure = match parts(ctx, &store, &mut rec, &mut force, target) {
        Ok(()) => None,
        Err(Stop::Failed(failure, why)) => Some((failure, why)),
        Err(Stop::Stuck(why)) => {
            stuck = true;
            Some((Failure::BootStep, why))
        }
        Err(Stop::Journal(reply)) => return reply,
    };
    let failure = failure.map(|(failure, why)| {
        ctx.alert(
            ALERT_FORCE_FAILED,
            &format!("service={service}: {}: {why}", failure.token()),
        );
        failure
    });
    let switched = force.phase >= ForcePhase::Switched;
    let (verdict, reason) = verdict_of(switched, failure);
    force.verdict = Some(match failure {
        None => ForceVerdict::Succeeded,
        Some(failure) => ForceVerdict::Failed {
            reason: failure.recorded(),
        },
    });
    force.phase = ForcePhase::Verdicted;
    rec.state = State::Finished {
        verdict: verdict.clone(),
        reason: reason.clone(),
    };
    let moved = switched & force.moves_current();
    rec.force = Some(force);
    if let Err(error) = store.save(&rec) {
        return Reply::Interrupted {
            refusal: Refusal::StoreFailed,
            detail: error.to_string(),
        };
    }
    // Step 18: a switch of `current` is confirmed whatever the verdict. A prune that fails is
    // an alert, and the verdict stands.
    if moved {
        ctx.force_lock_point.after_switch_before_prune();
        prune::confirmed_switch(ctx, &held, service, &target.manifest.version);
    }
    if stuck {
        held.keep();
    }
    Reply::Finished {
        verdict,
        reason,
        resent: false,
    }
}

/// The verdict of a force and its reason: a failure after the switch is past the commit, one
/// before it is not; a target whose boot step fails, that has none to apply its hook with, or
/// whose units do not start is blamed on the release, a failure to link or reload on the host.
fn verdict_of(switched: bool, failure: Option<Failure>) -> (Verdict, Option<String>) {
    let Some(failure) = failure else {
        return (
            Verdict::Succeeded {
                promotion_pending: false,
            },
            None,
        );
    };
    let phase = match switched {
        true => Phase::AfterCommit,
        false => Phase::BeforeCommit,
    };
    let class = match failure {
        Failure::BootStep | Failure::HookNotRun | Failure::Start => Class::Release,
        Failure::Link | Failure::Reload => Class::Environment,
    };
    (
        Verdict::Failed { phase, class },
        Some(failure.token().to_owned()),
    )
}

/// Writes the force record at `phase`, before the part that follows it begins. The recorded phase
/// never goes back: a force run again from its top keeps the furthest phase it reached, so that a
/// failure on the second run still counts the switch it made on the first.
fn journal(
    store: &RecordStore,
    rec: &mut Record,
    force: &mut ForceRecord,
    phase: ForcePhase,
) -> Result<(), Stop> {
    force.phase = force.phase.max(phase);
    rec.force = Some(force.clone());
    store.save(rec).map_err(|error| {
        Stop::Journal(Reply::Interrupted {
            refusal: Refusal::StoreFailed,
            detail: error.to_string(),
        })
    })
}

/// Steps 8 to 15, 13a among them. Steps 10 and 12 have nothing to do for a version a repository installer
/// staged, which places nothing, and stay in the journal as the phases a record of an earlier
/// release names.
fn parts(
    ctx: &Ctx,
    store: &RecordStore,
    rec: &mut Record,
    force: &mut ForceRecord,
    target: &Target,
) -> Result<(), Stop> {
    let manifest = &target.manifest;
    let service = &manifest.name;
    let placer = ctx.placer();
    journal(store, rec, force, ForcePhase::Started)?;
    stop_left(ctx, service, force.from_version.as_deref(), &manifest.run).map_err(link_failed)?;
    journal(store, rec, force, ForcePhase::UnitsStopped)?;
    let layout = Layout::package(&ctx.dirs.packages.join(service.as_str()));
    let dir = layout.version_path(manifest.version.as_str());
    journal(store, rec, force, ForcePhase::Unlinked)?;
    layout
        .check_tree(manifest.version.as_str())
        .map_err(link_failed)?;
    // A force reports no `drift_repaired`: what its `activate` repaired is dropped. The
    // installer's `activate` installs the package, enables its units and switches `current`
    // once the package manager shows it.
    let repository = ctx.repository();
    let activated = repository.activate_version(service, &manifest.version, &dir, &target.entry);
    drop(repository.take_repaired(service));
    activated.map_err(link_failed)?;
    journal(store, rec, force, ForcePhase::Switched)?;
    journal(store, rec, force, ForcePhase::Linked)?;
    placer
        .reload()
        .map_err(|error| Stop::Failed(Failure::Reload, error.to_string()))?;
    journal(store, rec, force, ForcePhase::Reloaded)?;
    reconcile(ctx, manifest)?;
    start(ctx, &manifest.run).map_err(|why| Stop::Failed(Failure::Start, why))?;
    journal(store, rec, force, ForcePhase::UnitsStarted)
}

/// Step 13a: the boot step of the target `manifest`, which `current` now names, run as a force
/// runs it ([`boot_step::run`], [`Caller::Force`]). It passes when the step exits 0, or when the
/// manifest names none and the target has a `run` unit or no hook command (the built-in steps);
/// a target that runs no unit and has a hook command but no boot step fails `hook_not_run`.
fn reconcile(ctx: &Ctx, manifest: &Manifest) -> Result<(), Stop> {
    let service = &manifest.name;
    match boot_step::run(ctx, service, Caller::Force) {
        Ok(Some(StepExit { code: Some(0), .. })) => Ok(()),
        Ok(Some(exit)) => Err(Stop::Failed(
            Failure::BootStep,
            boot_step::failed_exit(exit),
        )),
        Ok(None) if hook_only(manifest) => Err(Stop::Failed(
            Failure::HookNotRun,
            format!(
                "{service} {} runs no unit and has a hook but no boot step, so a force applies nothing of it",
                manifest.version
            ),
        )),
        Ok(None) => Ok(()),
        Err(NotRun::Failed(why)) => Err(Stop::Failed(Failure::BootStep, why)),
        Err(NotRun::Unstoppable { why, .. }) => {
            ctx.alert(ALERT_UNSTOPPABLE, &format!("service={service}: {why}"));
            Err(Stop::Stuck(why))
        }
    }
}

/// Whether the whole effect of `manifest` is its hook's: it runs no unit, and it has a hook
/// command (a version with none runs the built-in steps, which do nothing but start units).
fn hook_only(manifest: &Manifest) -> bool {
    manifest.run.is_empty() & !manifest.hook.command.is_empty()
}

/// Step 9: stops the `run` units of the version `from`, which `current` named when the force
/// began, those its manifest names, and the units of `target_run`, the target's own, that are
/// active: a job the target's units share with the version left, or one that is running and left
/// no manifest to name it, is stopped too, so that the start that follows is of a fresh process.
/// A unit of the target's that the version left does not name and that is not active is not
/// stopped (the service manager may not know it yet, and an OpenRC stop of an init script not
/// placed fails). A manifest of `from` that cannot be read is logged, and the target's active
/// units are stopped alone.
fn stop_left(
    ctx: &Ctx,
    service: &ServiceName,
    from: Option<&str>,
    target_run: &[String],
) -> Result<(), String> {
    let mut units: BTreeSet<String> = BTreeSet::new();
    if let Some(from) = from {
        match left_run(ctx, service, from) {
            Ok(run) => units.extend(run),
            Err(why) => ctx.log(&format!(
                "force of {service}: the manifest of {from} cannot be read ({why}); only the target's active run units are stopped"
            )),
        }
    }
    units.extend(
        target_run
            .iter()
            .filter(|unit| ctx.units.is_active(unit).unwrap_or(false))
            .cloned(),
    );
    for unit in &units {
        ctx.units
            .stop_unit(unit)
            .map_err(|error| error.to_string())?;
    }
    Ok(())
}

/// The `run` units of the manifest of `version` of `service`, read from its version directory.
fn left_run(ctx: &Ctx, service: &ServiceName, version: &str) -> Result<Vec<String>, String> {
    Version::new(version)
        .map_err(|e| e.to_string())
        .and_then(|version| {
            let dir = ctx
                .dirs
                .packages
                .join(service.as_str())
                .join(version.as_str());
            let expected = Expected {
                name: service.clone(),
                version,
                platform: hostkeeper_config::platform::Platform::current(),
            };
            crate::target::manifest(&dir, &expected, &ctx.own_version)
                .map(|manifest| manifest.run)
                .map_err(|error| error.to_string())
        })
}

/// Steps 14 and 15: starts each of `run`, then asks after them until one has been seen active
/// (the run set is live), every [`super::FORCE_POLL_SECS`] on the daemon's clock, within
/// `force_start_secs` of the start; then watches the units seen active for `force_settle_secs`,
/// starting one that stops once more ([`crate::builtin::start_and_settle`]). An answer that is an
/// error counts as not active. The `Err` names the unit and what was seen.
fn start(ctx: &Ctx, run: &[String]) -> Result<(), String> {
    crate::builtin::start_and_settle(
        &*ctx.units,
        &*ctx.clock,
        run,
        ctx.config.bounds.force_start_secs,
        "force_start_secs",
        ctx.config.bounds.force_settle_secs,
    )
}
