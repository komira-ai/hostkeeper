//! The step runner: one update of one service, from `prepare` to its verdict, through a
//! [`StepLauncher`], with every move written to the step record first.
//!
//! The runner runs inside the daemon, the one root process of the host
//! (docs/design/hostkeeper-design.md, 6.2). It asks [`hostkeeper_hook::next`] what follows each
//! step, it runs nothing that is not in a staged release it has checked against the digest the
//! updater verified, and a crash at any point leaves a record that [`StepRunner::run`] picks up: a step found `running` has its unit
//! stopped by name and is run again, a step found `done` is not.
//!
//! The daemon's own moves around the hook's steps, `current` and `previous` switched to
//! the target immediately before `cutover` and back immediately before an update's `rollback`
//! (design section 5.2, steps 5 and 6; a first install's package is removed after its hook's
//! `rollback` is recorded done), come in through [`StepRunner::with_switch`]: the runner calls the
//! [`Switch`] around those steps, resumed ones included, so the switch must be idempotent. A third call, [`Toward::Confirmed`], comes once a `cleanup` has succeeded and
//! before the verdict is written (and before the post-success watcher begins): if it fails the
//! runner stops with the record still at `cleanup` done, so the next run calls it again.
//! A `force` of the service may flag the record `forced` while an update runs (design section
//! 5.6, steps 4 to 6). The runner reads the flag on disk, under the record lock, before it
//! launches any step (a resumed one included) and in every write after a step returns: once it
//! is set, the update is closed `Failed`, `forced_over` ([`Record::close_forced_over`]), its
//! params file is removed, and nothing more is launched, `rollback` and `cleanup` included.
//! An `abort` ([`StepRunner::abort`]) is read at the same places, from memory: the update is
//! closed `Halt`, `aborted_by_operator`, with nothing more launched either.

use std::collections::BTreeMap;
use std::io;
use std::num::NonZeroU64;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use hostkeeper_config::names::{MAX_UNIT_NAME, is_service_name};
use hostkeeper_hook::{
    AFTER_FORCE_KEY, ARTIFACT_DIGEST_KEY, Context, Invocation, Next, Outcome, PREVIOUS_RELEASE_KEY,
    PREVIOUS_VERSION_KEY, Params, Phase, Report, STAGED_RELEASE_KEY, Scalar, Step,
    TARGET_VERSION_KEY, Verdict, next,
};

use crate::artifact::{ArtifactError, Staged};
use crate::clock::{BootId, Clock, Stamp};
use crate::deadman::Watch;
use crate::launcher::{BUILTIN_EXIT, Bound, LaunchError, StepCall, StepExit, StepLauncher};
use crate::order_util::{
    PreviousHook, hook_of, longest_step_unit, path_str, same_update, wait_secs,
};
use crate::record::{HookSel, Loaded, Progress, Record, RecordError, RecordStore, SCHEMA, State};
pub use crate::switch::{Builtin, Switch, SwitchError, Toward};
use crate::switch::{remove_after, remove_unstarted};
pub use window::REASON_VERIFY_DEADLINE;
use window::{rollback_wait, verdict_reason};

mod window;

/// The protocol version of this updater: an order's `min_updater_protocol` above it is
/// `Deferred` with the reason `updater_old` until the updater has updated itself.
pub const UPDATER_PROTOCOL: u32 = 1;
/// The wait before a deferred step is run again when the hook gave no `retry_after_secs`.
pub const DEFAULT_RETRY_SECS: u64 = 60;
/// The wait between two runs of `verify` by the post-success watcher when the hook gave none.
pub const WATCH_POLL_SECS: u64 = 30;
/// The reason of a `halt` for a staged release that no longer has its digest.
pub const REASON_ARTIFACT_CHANGED: &str = "artifact_changed";
/// The longest wait a hook can ask for between two runs of a step.
pub const MAX_RETRY_SECS: u64 = 3600;
/// The reason a cleared halt is recorded with.
pub const REASON_HALT_CLEARED: &str = "halt_cleared";
/// The reason of a `Deferred` for a hook that needs a newer updater.
pub const REASON_UPDATER_OLD: &str = "updater_old";
/// The reason of the `Halt` that ends an update an operator aborted ([`StepRunner::abort`]).
pub const REASON_ABORTED: &str = "aborted_by_operator";
/// The reason of the `Halt` that ends an aborted update whose unit could not be stopped
/// ([`RecordStore::close_halted`]).
pub const REASON_UNSTOPPABLE: &str = "unstoppable";
/// The reason of a `rollback` that declines a first install: there is no previous release to go
/// back to (design section 5.7, step 6).
pub const REASON_NO_PREVIOUS_RELEASE: &str = "no_previous_release";

/// The bounds of the manifest's `hook.timeout_secs` and the other hook keys the runner reads (and
/// no other key of it).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Bounds {
    /// `0` is the updater's ceiling ([`crate::PREPARE_CEILING_SECS`]); for any other step, not run.
    pub prepare_secs: u64,
    pub cutover_secs: u64,
    pub verify_secs: u64,
    pub rollback_secs: u64,
    pub cleanup_secs: u64,
    /// After `cutover` succeeded, `verify` must succeed by then or the update rolls back.
    pub verify_deadline_secs: u64,
    /// The ceiling on a pending promotion; also written to the params file.
    pub promotion_ceiling_secs: u64,
    /// How often a failed `cleanup` is run again.
    pub cleanup_retries: u32,
    /// How long a deferred `rollback` is run again from its first deferral before a deferral is a
    /// failure: the manifest's `hook.rollback_defer_secs`, else its `timeout_secs.rollback`.
    pub rollback_defer_secs: u64,
}

impl Bounds {
    /// The bound of one step.
    pub fn timeout(&self, step: Step) -> u64 {
        match step {
            Step::Prepare => self.prepare_secs,
            Step::Cutover => self.cutover_secs,
            Step::Verify => self.verify_secs,
            Step::Rollback => self.rollback_secs,
            Step::Cleanup => self.cleanup_secs,
            // Not steps of an update: the runner never runs them, and they have no bound here.
            Step::Uninstall | Step::Drain | Step::Resume => 0,
        }
    }

    /// The bound of one step as it runs: the ceiling for a `prepare` of 0 ([`crate::ceiling`]),
    /// the seconds otherwise, and `None` for 0 of any other step (a step with nothing left of its
    /// bound is not started). Never [`Bound::Unbounded`].
    pub fn bound(&self, step: Step) -> Option<Bound> {
        match (step, NonZeroU64::new(self.timeout(step))) {
            (_, Some(secs)) => Some(Bound::Secs(secs)),
            (Step::Prepare, None) => Some(Bound::Secs(crate::ceiling::PREPARE_CEILING)),
            (_, None) => None,
        }
    }
}

/// One update of one service.
#[derive(Clone, Debug)]
pub struct UpdateOrder {
    /// The service, a name that keeps [`hostkeeper_config::names::is_service_name`].
    pub service: String,
    pub target_version: String,
    pub previous_version: Option<String>,
    /// The sha256 of the package the updater staged (the digest the order names): 64
    /// lower-case hex digits. It is written to every step's params file as
    /// `updater.artifact_digest` = `sha256:<hex>`, and an order with another artifact digest is
    /// another update even for the same tree.
    ///
    /// **This crate does not bind the digest to the staged bytes.** The step that stages the
    /// package must see that the digest is of what it staged, then seal the tree with
    /// [`Staged::seal`].
    pub artifact_digest: String,
    /// The verified staged release (the tree staged from that package).
    pub staged: Staged,
    /// The release being replaced, kept staged until `cleanup` has succeeded; `None` on the first
    /// install.
    pub previous: Option<Staged>,
    /// The hook executable within a release: the program of the manifest's `[hook] command`.
    pub hook_binary: PathBuf,
    /// The arguments of the manifest's hook command after its program, given before the step;
    /// empty for the built-in steps.
    pub hook_args: Vec<String>,
    /// The previous release's own hook, for the `rollback` fallback to it; `None`: the fallback
    /// runs [`Self::hook_binary`] and [`Self::hook_args`] from the previous release.
    pub previous_hook: Option<PreviousHook>,
    pub bounds: Bounds,
    /// The manifest's `[params]` table.
    pub declared_params: Params,
    /// The lowest updater protocol the release asks for; `None` asks for none.
    pub min_updater_protocol: Option<u32>,
    /// The coordinator's try of the order (`Order.try`), kept in the record as `order_try`;
    /// `None` for an update that came without one.
    pub order_try: Option<u64>,
    /// Every step is built in: no command is launched, and the release is checked as a tree
    /// ([`Staged::check_tree`]), with no hook. Each step runs the [`Builtin`] of
    /// [`StepRunner::with_builtin`], or, with none, ends at once as a hook that exits 0 and prints
    /// nothing ([`BUILTIN_EXIT`]). The record is the one that hook gives.
    pub builtin_steps: bool,
}

/// How an update ended.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Finished {
    pub verdict: Verdict,
    /// The hook's `reason` token, or the updater's own ([`REASON_ARTIFACT_CHANGED`],
    /// [`REASON_UPDATER_OLD`], [`crate::REASON_PREPARE_CEILING`]).
    pub reason: Option<String>,
}

/// Why the runner stopped without a verdict. The record says where it was; calling
/// [`StepRunner::run`] again resumes.
#[derive(Debug, thiserror::Error)]
pub enum RunError {
    #[error(transparent)]
    Record(#[from] RecordError),
    #[error(transparent)]
    Launch(#[from] LaunchError),
    #[error("the order is not valid: {0}")]
    BadOrder(&'static str),
    /// The service name keeps its rule, but a unit a step of it runs in,
    /// `updater-<service>-<step>-<generation>.service`, would be longer than
    /// [`MAX_UNIT_NAME`] bytes for some step and generation. Nothing ran.
    #[error(
        "the service name {service:?} is too long for the units its steps run in: \
         `updater-<service>-<step>-<generation>.service` would pass {MAX_UNIT_NAME} bytes"
    )]
    UnitNameTooLong { service: String },
    #[error("an update of {service} to {target} is not finished")]
    Busy { service: String, target: String },
    #[error("the step record has schema {0}, newer than this updater writes")]
    RecordNewer(u64),
    /// The staged release could not be read (out of descriptors, an I/O error): nothing ran and
    /// the step is still `pending` in the record. Calling [`StepRunner::run`] again checks the
    /// release again.
    #[error(
        "the staged release cannot be read now; nothing ran and the step is still pending: {0}"
    )]
    Unreadable(ArtifactError),
    /// The switch before `cutover` or `rollback` failed ([`StepRunner::with_switch`]): nothing of
    /// the step ran and it is still `pending` in the record. Calling [`StepRunner::run`] again
    /// switches again.
    #[error("the switch before the step failed; nothing ran and the step is still pending: {0}")]
    Switch(String),
    /// The dead-man could not stop the step at its bound, and the step ended later: it is left
    /// `running` in the record, so that [`StepRunner::run`] again stops its unit by name before
    /// anything else and runs the step again. `error` is the launcher's, as its stop gave it.
    #[error("the dead-man could not stop {unit} at its bound ({error}); the step is left running")]
    Unstopped {
        unit: String,
        #[source]
        error: Arc<LaunchError>,
    },
}

/// A test's way to make the check of the staged release fail with an I/O error before a step:
/// `Some` for the step whose check fails. It can only make a check fail, never pass.
pub type CheckFault = Arc<dyn Fn(Step) -> Option<io::Error> + Send + Sync>;

enum Ran {
    Exit(StepExit),
    NoStart,
}

/// Runs the updates of one service.
pub struct StepRunner {
    launcher: Arc<dyn StepLauncher>,
    clock: Arc<dyn Clock>,
    store: RecordStore,
    watch: Arc<Watch>,
    fault: Option<CheckFault>,
    switch: Option<Switch>,
    builtin: Option<Builtin>,
    /// [`StepRunner::with_held_success`].
    held_success: bool,
    /// The generation of the update an abort asked to end ([`StepRunner::abort`]); 0 for none.
    aborted: AtomicU64,
    /// [`StepRunner::spent`]: each window stamp of another or an unknown boot, and the second on
    /// the monotonic clock at which this runner first met it.
    met: Mutex<BTreeMap<(Option<BootId>, u64), u64>>,
}

impl StepRunner {
    pub fn new(
        launcher: Arc<dyn StepLauncher>,
        clock: Arc<dyn Clock>,
        store: RecordStore,
    ) -> StepRunner {
        StepRunner {
            launcher,
            clock,
            store,
            watch: Watch::new(),
            fault: None,
            switch: None,
            builtin: None,
            held_success: false,
            aborted: AtomicU64::new(0),
            met: Mutex::default(),
        }
    }

    /// Asks the runner to end the unfinished hooked update the record holds, at its next look:
    /// before it launches any step, and in the write that records how a step ended. It then
    /// launches nothing more (no `rollback`, no `cleanup`, no watcher) and closes the update
    /// `Finished{Halt}`, `aborted_by_operator`, through the record's durable write. The ask is
    /// made under the record lock, as a `force`'s flag is, so a write of the record either sees it
    /// or came before it, and it names the update's generation, so it never ends another update.
    /// The record as it stood; `None`, and nothing asked, when it is absent, finished, the journal
    /// of a force, or written by a newer daemon.
    pub fn abort(&self) -> Result<Option<Record>, RunError> {
        let _held = self.store.hold();
        let rec = match self.store.load()? {
            Loaded::Current(rec) => rec,
            Loaded::Absent | Loaded::Newer { .. } => return Ok(None),
        };
        let unfinished = !matches!(rec.state, State::Finished { .. }) & rec.force.is_none();
        match unfinished {
            true => self.aborted.store(rec.generation, Ordering::SeqCst),
            false => return Ok(None),
        }
        Ok(Some(*rec))
    }

    /// Whether an abort asked to end the update of `generation`.
    fn aborting(&self, generation: u64) -> bool {
        self.aborted.load(Ordering::SeqCst) == generation
    }

    /// Under the record lock the caller holds: when an abort asked to end `rec`'s update, closes
    /// `rec` `Halt`, `aborted_by_operator`, or, when the abort already closed the record on disk
    /// (it could not stop the step's unit, [`RecordStore::close_halted`]), makes `rec` that
    /// record, so that writing it changes nothing. `true` when `rec` is closed.
    fn take_abort(&self, rec: &mut Record) -> Result<bool, RunError> {
        let asked =
            self.aborted
                .compare_exchange(rec.generation, 0, Ordering::SeqCst, Ordering::SeqCst);
        if asked.is_err() {
            return Ok(false);
        }
        let closed = match self.store.load()? {
            Loaded::Current(disk)
                if (disk.generation == rec.generation)
                    & matches!(disk.state, State::Finished { .. }) =>
            {
                Some(disk)
            }
            _ => None,
        };
        match closed {
            Some(disk) => *rec = *disk,
            None => {
                rec.state = State::Finished {
                    verdict: Verdict::Halt,
                    reason: Some(REASON_ABORTED.to_owned()),
                };
            }
        }
        Ok(true)
    }

    /// The same runner, the `Succeeded` of an update or an install returned and never written:
    /// the record stays at the step that reached it (`done` at `cleanup`), unfinished, for the
    /// caller to finish. This is the updater's own update or install (design section 6.6), which
    /// only its new binary may record as succeeded, once it has run
    /// ([`crate::selfupdate::follow_on`], [`crate::selfupdate::settle`]), or this one, when it
    /// already is the version ordered. A run of the same order again recomputes the same verdict
    /// from the record and launches nothing.
    pub fn with_held_success(mut self) -> StepRunner {
        self.held_success = true;
        self
    }

    /// The same runner, `switch` called before every run of `cutover` and of `rollback`.
    pub fn with_switch(mut self, switch: Switch) -> StepRunner {
        self.switch = Some(switch);
        self
    }

    /// The same runner, `builtin` run for each step of an order with `builtin_steps` in place of
    /// a command.
    pub fn with_builtin(mut self, builtin: Builtin) -> StepRunner {
        self.builtin = Some(builtin);
        self
    }

    /// The switch before `step`, if the runner has one and the step has one. `Some` is the exit
    /// the switch ended the step with ([`SwitchError::Ended`]).
    fn switch_for(&self, order: &UpdateOrder, step: Step) -> Result<Option<StepExit>, RunError> {
        let toward = match step {
            Step::Cutover => Toward::Target,
            // A first install's package is removed after its hook's `rollback` has run
            // ([`crate::switch::remove_after`]), not before.
            Step::Rollback if order.previous.is_none() => return Ok(None),
            Step::Rollback => Toward::Back,
            _ => return Ok(None),
        };
        match self.switch.as_ref().map(|switch| switch(toward, order)) {
            None | Some(Ok(())) => Ok(None),
            Some(Err(SwitchError::Failed(why))) => Err(RunError::Switch(why)),
            Some(Err(SwitchError::Ended(exit))) => Ok(Some(exit)),
        }
    }

    /// The confirming call of the switch, if the runner has one. A step cannot end here: an
    /// `Ended` is a failure with its text.
    fn confirm(&self, order: &UpdateOrder) -> Result<(), RunError> {
        match &self.switch {
            Some(switch) => switch(Toward::Confirmed, order)
                .map_err(|error| RunError::Switch(error.to_string())),
            None => Ok(()),
        }
    }

    /// The same runner, its check of the staged release failed wherever `fault` says: the seam of
    /// the tests of a release that cannot be read for a moment.
    pub fn with_check_fault(mut self, fault: CheckFault) -> StepRunner {
        self.fault = Some(fault);
        self
    }

    /// What the dead-man watches: give it to [`crate::DeadMan::new`].
    pub fn watch(&self) -> Arc<Watch> {
        Arc::clone(&self.watch)
    }

    /// Clears a `halt`: the next order runs. `false` when the record holds no halt.
    pub fn clear_halt(&self) -> Result<bool, RunError> {
        let mut rec = match self.store.load()? {
            Loaded::Newer { schema } => return Err(RunError::RecordNewer(schema)),
            Loaded::Absent => return Ok(false),
            Loaded::Current(rec) => rec,
        };
        let halted = matches!(
            rec.state,
            State::Finished {
                verdict: Verdict::Halt,
                ..
            }
        );
        if !halted {
            return Ok(false);
        }
        rec.state = State::Finished {
            verdict: Verdict::Deferred {
                retry_after_secs: None,
            },
            reason: Some(REASON_HALT_CLEARED.to_owned()),
        };
        self.store.save(&rec)?;
        Ok(true)
    }

    /// How the last update of this service ended, `None` when none has or one is under way.
    pub fn last_result(&self) -> Result<Option<Finished>, RunError> {
        Ok(match self.store.load()? {
            Loaded::Current(rec) => match rec.state {
                State::Finished { verdict, reason } => Some(Finished { verdict, reason }),
                _ => None,
            },
            Loaded::Absent => None,
            Loaded::Newer { schema } => return Err(RunError::RecordNewer(schema)),
        })
    }

    /// Runs the update to its verdict, or resumes the unfinished one the record holds.
    ///
    /// An order for a different update while one is unfinished is [`RunError::Busy`], except
    /// that a post-success watcher is stopped by a new order (3.2). A record that is finished
    /// starts the next generation: the verdict of a finished update is read with
    /// [`StepRunner::last_result`].
    pub fn run(&self, order: &UpdateOrder) -> Result<Finished, RunError> {
        self.run_with(order, false)
    }

    /// As [`StepRunner::run`], but the post-success watcher is not run here: once the update has
    /// reached it (or at once, when the record is already in it) this returns
    /// `Succeeded { promotion_pending: true }` and leaves the record in the watcher, for a later
    /// [`StepRunner::run`] of the same order to watch. The daemon's start pass runs each
    /// unfinished update with it, so that a watcher, which may run for as long as the promotion
    /// ceiling, does not hold up the start (design section 6.5).
    pub fn run_until_watching(&self, order: &UpdateOrder) -> Result<Finished, RunError> {
        self.run_with(order, true)
    }

    fn run_with(&self, order: &UpdateOrder, handoff: bool) -> Result<Finished, RunError> {
        let staged = path_str(order.staged.dir())?;
        let previous = match (&order.previous, &order.previous_version) {
            (Some(previous), Some(_)) => Some(path_str(previous.dir())?),
            (None, None) => None,
            _ => return Err(RunError::BadOrder("the previous release or version alone")),
        };
        if !is_service_name(&order.service) {
            return Err(RunError::BadOrder("the service name"));
        }
        if longest_step_unit(&order.service) > MAX_UNIT_NAME {
            return Err(RunError::UnitNameTooLong {
                service: order.service.clone(),
            });
        }
        let hex = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);
        if order.artifact_digest.len() != 64 || !order.artifact_digest.bytes().all(hex) {
            return Err(RunError::BadOrder("the artifact digest"));
        }
        if order
            .min_updater_protocol
            .is_some_and(|needed| needed > UPDATER_PROTOCOL)
        {
            return Ok(Finished {
                verdict: Verdict::Deferred {
                    retry_after_secs: None,
                },
                reason: Some(REASON_UPDATER_OLD.to_owned()),
            });
        }
        self.store.check_private()?;
        let mut after_force = false;
        let generation = match self.store.load()? {
            Loaded::Newer { schema } => return Err(RunError::RecordNewer(schema)),
            Loaded::Absent => 1,
            Loaded::Current(rec) => {
                // A verdict stands: the same order again (the same update, and the same try of
                // it) is answered with it and runs nothing, and a halt holds the service for every
                // order until `clear_halt`. A `Deferred` is run again, because the order comes
                // back after its wait; so is an update the coordinator orders again with another
                // try, a new order of the same package.
                if let State::Finished { verdict, reason } = &rec.state {
                    let ended =
                        matches!(verdict, Verdict::Succeeded { .. } | Verdict::Failed { .. });
                    let again = same_update(&rec, order) & (rec.order_try == order.order_try);
                    if matches!(verdict, Verdict::Halt) || (ended && again) {
                        // The updater may have died between the verdict and the removal.
                        self.store.remove_params()?;
                        return Ok(Finished {
                            verdict: verdict.clone(),
                            reason: reason.clone(),
                        });
                    }
                }
                let unfinished = !matches!(rec.state, State::Finished { .. });
                if unfinished && same_update(&rec, order) {
                    return self.advance(order, *rec, handoff);
                }
                if unfinished && rec.progress.watching.is_none() {
                    return Err(RunError::Busy {
                        service: rec.service,
                        target: rec.target_version,
                    });
                }
                // A watcher that is stopped by a new order may have a `verify` still alive.
                if matches!(rec.state, State::Running { .. }) {
                    self.launcher.stop(&rec.unit(rec.step))?;
                }
                after_force = rec.after_force_next();
                rec.generation + 1
            }
        };
        let rec = self.begin(order, (generation, after_force), staged, previous)?;
        self.advance(order, rec, handoff)
    }

    /// Writes the params file and the first record of an update; `after_force` puts
    /// `updater.after_force` in the params file.
    fn begin(
        &self,
        order: &UpdateOrder,
        (generation, after_force): (u64, bool),
        staged: &str,
        previous: Option<&str>,
    ) -> Result<Record, RunError> {
        let mut params = order
            .declared_params
            .clone()
            .with_promotion_ceiling_secs(order.bounds.promotion_ceiling_secs);
        let text = |s: &str| Scalar::Text(s.to_owned());
        params.insert(STAGED_RELEASE_KEY, text(staged));
        params.insert(TARGET_VERSION_KEY, text(&order.target_version));
        params.insert(
            ARTIFACT_DIGEST_KEY,
            text(&format!("sha256:{}", order.artifact_digest)),
        );
        if let Some(previous) = previous {
            params.insert(PREVIOUS_RELEASE_KEY, text(previous));
        }
        if let Some(version) = &order.previous_version {
            params.insert(PREVIOUS_VERSION_KEY, text(version));
        }
        if after_force {
            params.insert(AFTER_FORCE_KEY, Scalar::Bool(true));
        }
        self.store.save_params(&params.to_toml())?;
        let rec = Record {
            schema: SCHEMA,
            service: order.service.clone(),
            target_version: order.target_version.clone(),
            artifact_digest: order.staged.digest().to_owned(),
            tarball_digest: order.artifact_digest.clone(),
            previous_digest: order.previous.as_ref().map(|p| p.digest().to_owned()),
            generation,
            params: self.store.params_path(),
            step: Step::Prepare,
            attempt: 1,
            state: State::Pending,
            hook: HookSel::New,
            progress: Progress::default(),
            order_try: order.order_try,
            forced: false,
            force: None,
            after_force_untold: after_force,
        };
        self.store.save(&rec)?;
        Ok(rec)
    }

    fn advance(
        &self,
        order: &UpdateOrder,
        mut rec: Record,
        handoff: bool,
    ) -> Result<Finished, RunError> {
        loop {
            let finished = matches!(rec.state, State::Finished { .. });
            // A force flagged the update, or an abort asked to end it: it ends here, before
            // anything else is launched.
            if !finished && self.interrupted(&mut rec)? {
                continue;
            }
            // The watcher is left to a later run ([`StepRunner::run_until_watching`]).
            if handoff & rec.progress.watching.is_some() & !finished {
                return Ok(Finished {
                    verdict: Verdict::Succeeded {
                        promotion_pending: true,
                    },
                    reason: None,
                });
            }
            match rec.state.clone() {
                State::Finished { verdict, reason } => {
                    self.store.remove_params()?;
                    return Ok(Finished { verdict, reason });
                }
                State::Running { .. } => {
                    // The updater died with the step's unit possibly alive: stop it by name and
                    // wait for it to end before the step is started again (3.5).
                    self.launcher.stop(&rec.unit(rec.step))?;
                    rec.attempt = rec.attempt.saturating_add(1);
                    rec.state = State::Pending;
                    self.write(&mut rec)?;
                }
                State::Pending => self.start(order, &mut rec)?,
                State::Done { code, last_line } => {
                    // Removed only once `rollback` is recorded done: a crash never reruns it after.
                    let exit = StepExit {
                        code,
                        last_line,
                        stderr_tail: Vec::new(),
                    };
                    let sw = self.switch.as_ref();
                    let exit = remove_after(sw, order, rec.step, exit).map_err(RunError::Switch)?;
                    self.after(order, &mut rec, exit.code, exit.last_line)?
                }
            }
        }
    }

    /// Checks the release, records the step as running, runs it, records how it ended.
    fn start(&self, order: &UpdateOrder, rec: &mut Record) -> Result<(), RunError> {
        let release = match rec.hook {
            HookSel::New => &order.staged,
            HookSel::Previous => order.previous.as_ref().unwrap_or(&order.staged),
        };
        let checked = match self.fault.as_ref().and_then(|fault| fault(rec.step)) {
            Some(error) => Err(ArtifactError::Io(error)),
            // Built-in steps exec nothing: the tree is checked without a hook, and the
            // executable passed on is empty.
            None if order.builtin_steps => release.check_tree().map(|()| PathBuf::new()),
            None => release.check(hook_of(order, rec.hook).0),
        };
        let ran = match checked {
            Ok(executable) => match self.launch(order, rec, &executable)? {
                Some(ran) => ran,
                // A force flagged the update before its step was launched: it is closed.
                None => return Ok(()),
            },
            // The hook cannot be started: a failed step, and for `rollback` the one case to go
            // to the previous release's hook (3.3).
            Err(ArtifactError::BadHookPath(_) | ArtifactError::HookMissing(_)) => Ran::NoStart,
            // The tree could not be read (out of descriptors, an I/O error): that passes, and it
            // says nothing about the tree. Nothing runs, nothing is written: the step is still
            // pending, and the next run checks again.
            Err(error @ ArtifactError::Io(_)) => return Err(RunError::Unreadable(error)),
            // The tree is not what was verified: nothing from it runs.
            Err(
                ArtifactError::Changed { .. }
                | ArtifactError::Untrusted(_)
                | ArtifactError::Unsupported(_),
            ) => {
                rec.state = State::Finished {
                    verdict: Verdict::Halt,
                    reason: Some(REASON_ARTIFACT_CHANGED.to_owned()),
                };
                return self.write(rec);
            }
        };
        rec.state = match ran {
            Ran::Exit(exit) => {
                // A failed or deferred step leaves its standard error; a success keeps the last.
                if exit.code != Some(0) {
                    rec.progress.stderr_tail = exit.stderr_tail;
                }
                State::Done {
                    code: exit.code,
                    last_line: exit.last_line,
                }
            }
            Ran::NoStart => {
                let sw = self.switch.as_ref();
                let ended = remove_unstarted(sw, order, rec.step).map_err(RunError::Switch)?;
                if let Some(exit) = ended {
                    State::Done {
                        code: exit.code,
                        last_line: exit.last_line,
                    }
                } else if rec.step == Step::Rollback
                    && rec.hook == HookSel::New
                    && order.previous.is_some()
                {
                    rec.hook = HookSel::Previous;
                    State::Pending
                } else {
                    State::Done {
                        code: None,
                        last_line: None,
                    }
                }
            }
        };
        self.write(rec)
    }

    /// Launches the step `rec` is at. `None`, and nothing launched, when the write of the record
    /// as `running` found it flagged by a force: the record is closed instead.
    fn launch(
        &self,
        order: &UpdateOrder,
        rec: &mut Record,
        executable: &Path,
    ) -> Result<Option<Ran>, RunError> {
        // `current` and the links are switched before the step starts; a failed switch leaves it
        // pending, and nothing of it runs. A switch that ended the step gives its exit: nothing
        // is recorded running or launched.
        if let Some(exit) = self.switch_for(order, rec.step)? {
            return Ok(Some(Ran::Exit(exit)));
        }
        let started = Stamp::now(&*self.clock);
        // Nothing is left of the bound (the verify window has passed): the step is not started,
        // and ends as a failure. No step is launched unbounded ([`Bounds::bound`]).
        let Some(Bound::Secs(secs)) = self.bound(order, rec) else {
            return Ok(Some(Ran::Exit(StepExit {
                code: None,
                last_line: None,
                stderr_tail: Vec::new(),
            })));
        };
        let bound = Bound::Secs(secs);
        let deadline_secs = started.mono_secs.saturating_add(secs.get());
        // Recorded `running` before the launch, so that a crash is resumed by stopping the unit by
        // name.
        rec.state = State::Running {
            started,
            deadline_secs,
            unbounded: false,
        };
        self.write(rec)?;
        // A force flagged the update, or an abort asked to end it: the write closed it.
        if matches!(rec.state, State::Finished { .. }) {
            return Ok(None);
        }
        let unit = rec.unit(rec.step);
        let artifact = (rec.step == Step::Prepare).then(|| order.staged.dir().to_path_buf());
        self.watch.arm(&unit, deadline_secs);
        let result = match order.builtin_steps {
            true => Ok(match &self.builtin {
                Some(builtin) => builtin(rec.step, order, bound),
                None => BUILTIN_EXIT,
            }),
            false => self.launcher.run(&StepCall {
                service: &order.service,
                invocation: Invocation {
                    step: rec.step,
                    artifact,
                    params: Some(rec.params.clone()),
                },
                hook_args: hook_of(order, rec.hook).1,
                executable,
                unit: &unit,
                bound,
            }),
        };
        let stop_error = self.watch.disarm();
        // An aborted step's report is not read, whoever stopped it: the write of its end closes
        // the update.
        if self.aborting(rec.generation) {
            return Ok(Some(Ran::Exit(StepExit {
                code: None,
                last_line: None,
                stderr_tail: Vec::new(),
            })));
        }
        // A step the dead-man could not stop at its bound ran past it: what it reports is not
        // read. It stays `running` in the record, and the next run stops its unit by name first.
        if let Some(error) = stop_error {
            return Err(RunError::Unstopped { unit, error });
        }
        let reached = self.clock.mono_secs() >= deadline_secs;
        // A hook that ran to its own exit has read the params file: the step's end, written next,
        // no longer carries `updater.after_force` to the next update.
        if let Ok(StepExit { code: Some(_), .. }) = &result {
            rec.after_force_untold = false;
        }
        match result {
            Ok(exit) => Ok(Some(Ran::Exit(crate::ceiling::read(
                order, rec.step, exit, reached,
            )))),
            Err(LaunchError::NoStart(_)) => Ok(Some(Ran::NoStart)),
            Err(e) => Err(e.into()),
        }
    }

    /// Whether the record on disk is this update's and a force flagged it `forced`. The caller
    /// holds the record lock.
    fn flagged(&self, rec: &Record) -> Result<bool, RunError> {
        Ok(match self.store.load()? {
            Loaded::Current(disk) => {
                disk.forced & disk.force.is_none() & (disk.generation == rec.generation)
            }
            Loaded::Absent | Loaded::Newer { .. } => false,
        })
    }

    /// Writes `rec`, under the record lock; when a force flagged the update meanwhile, `rec` is
    /// closed `forced_over` first, so that the write never clears the flag, and when an abort
    /// asked to end it, `rec` is closed `Halt` first ([`StepRunner::take_abort`]).
    fn write(&self, rec: &mut Record) -> Result<(), RunError> {
        let _held = self.store.hold();
        if self.flagged(rec)? {
            rec.close_forced_over();
        } else {
            self.take_abort(rec)?;
        }
        let succeeded = matches!(
            rec.state,
            State::Finished {
                verdict: Verdict::Succeeded { .. },
                ..
            }
        );
        // The updater's own update or install: its success is the new binary's to write.
        if self.held_success & succeeded {
            return Ok(());
        }
        Ok(self.store.save(rec)?)
    }

    /// The one look at what interrupts an update, under the record lock: when a force flagged
    /// it, closes `rec` `forced_over`, and when an abort asked to end it, closes `rec` `Halt`
    /// ([`StepRunner::take_abort`]); either is written. `true` when `rec` is closed.
    fn interrupted(&self, rec: &mut Record) -> Result<bool, RunError> {
        let _held = self.store.hold();
        let closed = match self.flagged(rec)? {
            true => {
                rec.close_forced_over();
                true
            }
            false => self.take_abort(rec)?,
        };
        if closed {
            self.store.save(rec)?;
        }
        Ok(closed)
    }

    /// Decides from a step that ended what comes next.
    fn after(
        &self,
        order: &UpdateOrder,
        rec: &mut Record,
        code: Option<i32>,
        last_line: Option<String>,
    ) -> Result<(), RunError> {
        let step = rec.step;
        let report = rec.progress.read_line(code, last_line.as_deref());
        let outcome = Outcome::from_exit(code);
        if rec.progress.watching.is_some() {
            self.watching(order, rec, outcome, &report);
            return self.write(rec);
        }
        let rollback_left = self.rollback_left(order, rec, outcome);
        let mut ctx = Context {
            committed: rec.progress.committed,
            promotion_pending: rec.progress.promotion_pending,
            then: rec.progress.then.clone(),
            verify_deadline_passed: self.verify_window_passed(order, rec, &report),
            retries_left: match step {
                Step::Rollback => rollback_left.is_some(),
                Step::Cleanup => rec.progress.retry < order.bounds.cleanup_retries,
                _ => false,
            },
        };
        ctx.observe(step, &report);
        rec.progress.committed = ctx.committed;
        rec.progress.promotion_pending = ctx.promotion_pending;
        let passed = ctx.verify_deadline_passed;
        let ended = self.window_ended(order, rec, (outcome, code), &report, passed);
        // A first install has no release to go back to: a `rollback` that fails saying so
        // declines the install, which ends `Failed` rather than in a halt (C3).
        let declined = (step == Step::Rollback)
            & order.previous.is_none()
            & (outcome == Outcome::Failure)
            & (report.reason.as_deref() == Some(REASON_NO_PREVIOUS_RELEASE));
        let then = match declined {
            true => Next::Report(Verdict::Failed {
                phase: match ctx.committed {
                    true => Phase::AfterCommit,
                    false => Phase::BeforeCommit,
                },
                class: report.class,
            }),
            false => match &ended {
                Some(ended) => ended.rollback(ctx.committed),
                None => next(step, outcome, &report, &ctx),
            },
        };
        match then {
            Next::Run(then) => {
                if step == Step::Cutover {
                    rec.progress.verify_started = Some(Stamp::now(&*self.clock));
                }
                rec.progress.retry = 0;
                self.move_to(rec, then);
            }
            Next::Again { step, after_secs } => {
                let written = matches!(step, Step::Verify | Step::Rollback);
                if written && self.written_before_the_wait(rec)? {
                    return Ok(());
                }
                let wait = wait_secs(after_secs, DEFAULT_RETRY_SECS);
                self.clock.sleep_secs(rollback_wait(wait, rollback_left));
                if step != Step::Verify {
                    rec.progress.retry += 1;
                }
                rec.attempt = rec.attempt.saturating_add(1);
                rec.state = State::Pending;
            }
            Next::Rollback { then } => {
                rec.progress.then = Some(then);
                rec.progress.reason = report.reason;
                if let Some(ended) = &ended {
                    ended.keep(&mut rec.progress);
                }
                rec.progress.keep_cause();
                rec.progress.retry = 0;
                rec.progress.rollback_deferred = None;
                self.move_to(rec, Step::Rollback);
            }
            Next::Report(verdict) => {
                // A `cleanup` succeeded: the switch is confirmed before the verdict is written
                // or the watcher begins. On `Err` the record on disk is still `cleanup` done.
                if matches!(verdict, Verdict::Succeeded { .. }) {
                    self.confirm(order)?;
                }
                let reason = verdict_reason(step, outcome, report.reason, &mut rec.progress);
                self.report(rec, verdict, reason);
            }
        }
        self.write(rec)
    }

    fn move_to(&self, rec: &mut Record, step: Step) {
        rec.step = step;
        rec.attempt = 1;
        rec.state = State::Pending;
    }

    /// The update is over, or (a pending promotion) the watcher begins.
    fn report(&self, rec: &mut Record, verdict: Verdict, reason: Option<String>) {
        match verdict {
            Verdict::Succeeded {
                promotion_pending: true,
            } => {
                rec.progress.watching = Some(Stamp::now(&*self.clock));
                // The verify window is over: the watcher is bounded by the promotion ceiling.
                rec.progress.verify_started = None;
                rec.progress.retry = 0;
                self.move_to(rec, Step::Verify);
            }
            verdict => rec.state = State::Finished { verdict, reason },
        }
    }

    /// The post-success watcher: `verify` again until it exits `0` without the flag. It is
    /// outside the table of the contract and never runs `rollback`: the commit has happened.
    fn watching(&self, order: &UpdateOrder, rec: &mut Record, outcome: Outcome, report: &Report) {
        let after_commit = Verdict::Failed {
            phase: Phase::AfterCommit,
            class: report.class,
        };
        let over = rec
            .progress
            .watching
            .as_ref()
            .is_some_and(|began| self.spent(began) >= order.bounds.promotion_ceiling_secs);
        let verdict = match outcome {
            Outcome::Success if !report.promotion_pending => Verdict::Succeeded {
                promotion_pending: false,
            },
            Outcome::Success if !over => {
                self.clock
                    .sleep_secs(wait_secs(report.retry_after_secs, WATCH_POLL_SECS));
                rec.attempt = rec.attempt.saturating_add(1);
                rec.state = State::Pending;
                return;
            }
            Outcome::Halt => Verdict::Halt,
            _ => after_commit,
        };
        rec.state = State::Finished {
            verdict,
            reason: report.reason.clone(),
        };
    }
}
