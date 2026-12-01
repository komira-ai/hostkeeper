//! The run of a service's `[hook] boot` step from `current` (design section 6.5): at the daemon's
//! start ([`crate::executor::Daemon::after_boot`]), and after a force has switched `current`,
//! before it starts the target's `run` units ([`crate::verbs::force`]).
//!
//! The step is the hook's reconcile: it is run with no `prepare` before it, at every start and
//! after every force, so it must be safe to run again and safe on a host no step of an update has
//! touched. Run by a force, its params file also holds `updater.after_force = true`, which tells
//! the hook that an update its record may hold was stopped and none of its steps runs again: the
//! hook sets that record at rest and lets go of what the update held. The bound is the manifest's
//! `cutover` bound at a start; after a force it is the `prepare` bound (the updater's ceiling
//! when that is 0) plus the `cutover` bound, since the step may have to do what both would have
//! done.

use std::fmt;
use std::num::NonZeroU64;
use std::path::PathBuf;

use hostkeeper_config::manifest::{Expected, Hook};
use hostkeeper_config::names::ServiceName;
use hostkeeper_hook::{AFTER_FORCE_KEY, Scalar};
use hostkeeper_steps::record::Loaded;
use hostkeeper_steps::runner::REASON_ARTIFACT_CHANGED;
use hostkeeper_steps::{
    AdditiveCall, Bound, LaunchError, Layout, PREPARE_CEILING_SECS, Seal, Staged, StepExit,
    read_seal,
};

use crate::boot::{boot_params, current_version};
use crate::executor::Ctx;
use crate::files;
use crate::locks::Package;
use crate::verb::{HookedVerb, PackageDigest};

/// Who runs the boot step.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Caller {
    /// The daemon's start, after its start pass.
    Start,
    /// A force, once `current` names its target.
    Force,
}

/// Why the boot step did not run to an exit.
#[derive(Debug)]
pub(crate) enum NotRun {
    /// It could not be run, or its launcher failed and its unit was stopped.
    Failed(String),
    /// Its launcher failed and its unit could not be stopped: it may still run. `package` is the
    /// version of `current`, as its seal names it, which the caller holds the service's lock for.
    Unstoppable {
        why: String,
        package: Option<Package>,
    },
}

fn text(error: impl fmt::Display) -> NotRun {
    NotRun::Failed(error.to_string())
}

/// The bound of the boot step of `hook` run by `caller`.
fn bound(hook: &Hook, caller: Caller) -> NonZeroU64 {
    let cutover = hook.timeout_secs.cutover;
    match caller {
        Caller::Start => cutover,
        Caller::Force => {
            let prepare = hook
                .timeout_secs
                .prepare
                .map_or(PREPARE_CEILING_SECS, NonZeroU64::get);
            cutover.saturating_add(prepare)
        }
    }
}

/// Runs the `boot` step of `service` from `current`: a tree that still has the digest of its
/// seal, the manifest's hook, the params file of the update mechanism, the unit
/// `updater-<service>-boot-<generation>` (a unit of that name left by an earlier run is stopped
/// first), bounded as `caller` says ([`bound`]). `None` when there is nothing to run: no
/// `current`, or a manifest that names no `boot` step.
///
/// A launcher that fails after it may have started the unit (anything but `NoStart`) leaves
/// the unit possibly alive: it is stopped before its params file goes, and when it cannot be
/// stopped the params file stays and the answer is [`NotRun::Unstoppable`], for the caller to
/// keep the service locked, so that no order of it runs beside the step.
pub(crate) fn run(
    ctx: &Ctx,
    service: &ServiceName,
    caller: Caller,
) -> Result<Option<StepExit>, NotRun> {
    let package_dir = ctx.dirs.packages.join(service.as_str());
    let Some(version) = current_version(&package_dir).map_err(NotRun::Failed)? else {
        return Ok(None);
    };
    let layout = Layout::package(&package_dir);
    let dir = layout.version_path(version.as_str());
    let expected = Expected {
        name: service.clone(),
        version: version.clone(),
        platform: hostkeeper_config::platform::Platform::current(),
    };
    let manifest = crate::target::manifest(&dir, &expected, &ctx.own_version).map_err(text)?;
    let Some(step) = manifest.hook.boot.as_deref() else {
        return Ok(None);
    };
    let seal = read_seal(&layout.seal_path(version.as_str())).map_err(text)?;
    let seal = Seal::parse(&seal).map_err(text)?;
    let staged = Staged::seal(&dir).map_err(text)?;
    if staged.digest() != seal.tree_digest() {
        return Err(NotRun::Failed(format!(
            "{REASON_ARTIFACT_CHANGED}: {} is not the tree its seal names",
            dir.display()
        )));
    }
    let command = &manifest.hook.command;
    let hook = command.first().map(PathBuf::from).unwrap_or_default();
    let hook_args = command.get(1..).unwrap_or_default();
    let executable = staged.check(&hook).map_err(text)?;
    let mut params = boot_params(&manifest, &dir, &version).map_err(NotRun::Failed)?;
    if caller == Caller::Force {
        params.insert(AFTER_FORCE_KEY, Scalar::Bool(true));
    }
    files::make_private(&ctx.service_dir(service)).map_err(text)?;
    let store = ctx.store(service);
    let generation = match store.load() {
        Ok(Loaded::Current(rec)) => rec.generation,
        _ => 0,
    };
    let unit = format!("updater-{service}-boot-{generation}");
    ctx.launcher.stop(&unit).map_err(text)?;
    store.save_params(&params.to_toml()).map_err(text)?;
    let ran = ctx.launcher.run_additive(&AdditiveCall {
        service: service.as_str(),
        step,
        hook_args,
        params: &store.params_path(),
        executable: &executable,
        unit: &unit,
        bound: Bound::Secs(bound(&manifest.hook, caller)),
    });
    let ended = match ran {
        Ok(exit) => Ok(Some(exit)),
        Err(error @ LaunchError::NoStart(_)) => Err(text(error)),
        // The unit may have started and run on: it is stopped before its params file goes.
        Err(error) => match ctx.launcher.stop(&unit) {
            Ok(()) => Err(NotRun::Failed(format!(
                "{error}; its unit {unit} was stopped"
            ))),
            Err(stop) => {
                // The seal's package digest was checked when the seal was read.
                let package = PackageDigest::new(seal.package_digest()).map(|digest| Package {
                    verb: HookedVerb::Update,
                    version,
                    digest,
                });
                let why = format!(
                    "{error}; its unit {unit} could not be stopped ({stop}), so {service} stays locked"
                );
                return Err(NotRun::Unstoppable { why, package });
            }
        },
    };
    store.remove_params().map_err(text)?;
    ended
}

/// The words of a boot step that ran to `exit` and did not exit 0.
pub(crate) fn failed_exit(exit: StepExit) -> String {
    format!(
        "the boot step ended with code {:?}: {}",
        exit.code,
        exit.last_line.unwrap_or_default()
    )
}
