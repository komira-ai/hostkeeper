//! The step record: the updater's memory of one update (docs/design/hostkeeper-design.md, 6.2).
//!
//! Before each step the record is written and fsynced (temporary file, fsync, rename, directory
//! fsync) with the step in state `running`; when the step ends it is written again as `done`
//! with the exit code and the hook's last line. It holds no secret. It carries a `schema`
//! number; a record newer than this binary is never changed, only reported.

use std::fs::{self, File};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use hostkeeper_hook::{Class, Phase, Report, Step, Verdict};
use serde::{Deserialize, Serialize};

use crate::clock::Stamp;
use crate::force::ForceRecord;

/// The schema this binary writes.
pub const SCHEMA: u32 = 1;
/// The record's file name in the state directory.
pub const RECORD_FILE: &str = "step-record.json";
/// The params file's name in the state directory.
pub const PARAMS_FILE: &str = "params.toml";
/// The reason of a hooked update a `force` stopped (design section 5.6, steps 4 to 6).
pub const REASON_FORCED_OVER: &str = "forced_over";
/// The reason of the `Failed` an update of the updater itself ends with when the binary that
/// runs after it is not the new one: the fallback, or a hand switch, put the previous one back
/// (design section 6.6).
pub const REASON_SELF_UPDATE_FALLBACK: &str = "self_update_fallback";
/// The reasons of the `Deferred` verdicts that a confirmed update of the updater itself clears
/// ([`RecordStore::clear_updater_old`]): a hook that needs a newer updater
/// ([`crate::runner::REASON_UPDATER_OLD`]) and a package that needs a newer daemon
/// (`daemon_too_old`).
pub const REASONS_CLEARED_BY_SELF_UPDATE: [&str; 2] =
    [crate::runner::REASON_UPDATER_OLD, "daemon_too_old"];

/// Which release's hook a step runs from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HookSel {
    /// The staged (new) release: the rule for every step.
    New,
    /// The previous release: `rollback` only, when the new hook cannot start at all.
    Previous,
}

/// Where a step is.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum State {
    /// The step is chosen and has not started (or its unit was stopped on resume).
    Pending,
    /// The step started at `started` and must end by `deadline_secs` on the same boot.
    Running {
        started: Stamp,
        /// The second it must end by; for an `unbounded` step the second it started, and read by
        /// nothing.
        deadline_secs: u64,
        /// The step had no bound: an updater from before the ceiling on a `prepare` of 0
        /// ([`crate::PREPARE_CEILING_SECS`]) wrote it for such a `prepare`, and did not arm the
        /// dead-man. This updater writes it false, and resumes such a step as any other.
        /// Written only when true, so a bounded step writes the bytes it always did, and a
        /// record without it (every record from before it existed) reads as bounded.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        unbounded: bool,
    },
    /// The step ended.
    Done {
        code: Option<i32>,
        last_line: Option<String>,
    },
    /// The update is over.
    Finished {
        verdict: Verdict,
        reason: Option<String>,
    },
}

/// What the runner remembers between steps, besides the step.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Progress {
    /// A step reported `reversible: false`.
    pub committed: bool,
    /// The last `verify` reported `promotion_pending`.
    pub promotion_pending: bool,
    /// What to report when the running `rollback` succeeds.
    pub then: Option<Verdict>,
    /// How many times `rollback` or `cleanup` was run again.
    pub retry: u32,
    /// When `cutover` succeeded: the verify window began.
    pub verify_started: Option<Stamp>,
    /// When the post-success watcher began; `Some` while it runs.
    pub watching: Option<Stamp>,
    /// The `reason` of the step that sent the update to `rollback`.
    #[serde(default)]
    pub reason: Option<String>,
    /// The update of the updater itself is over but for the restart: its new binary is in place
    /// and has not run yet (design section 6.6). The record stays unfinished (`done` at
    /// `cleanup`) until the next start settles it ([`crate::selfupdate::settle`]), so that no
    /// binary that does not know this field reads it as succeeded. Additive: written only when
    /// set, and a record without it loads as `None`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub awaiting_restart: Option<AwaitingRestart>,
    /// The coordinator's id of the order whose update of the updater itself this record settled
    /// ([`RecordStore::settle_awaiting_restart`], from [`AwaitingRestart::order_id`]), while its
    /// verdict is still to be reported: the binary that ran the order exited before its verdict
    /// was sent, so a daemon reads the record's verdict, under this id and `order_try`, as one to
    /// send, at every start, until the coordinator acknowledges it
    /// ([`RecordStore::verdict_acknowledged`]). Additive: written only when set, and a record
    /// without it loads as `None`; the next update writes a new record without it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub report_order_id: Option<String>,
    /// The update of the updater itself has run its new binary, which confirmed itself, and the
    /// `activate` of its own native package (`apt-get install hostkeeper=<V>` and the hold, or
    /// `installer -pkg`) is still to be done (docs/design/packages-native.md, section 10.4,
    /// step 5): the record stays unfinished (`done` at `cleanup`) until that `activate` ends it
    /// ([`RecordStore::settle_activate`]), so that a crash between the confirmation and the end of
    /// `activate` is resumed by the next start, and the verdict is reported only after it.
    /// Written only by the new binary, after its confirmation, so no older binary meets it.
    /// Additive: written only when set, and a record without it loads as `None`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub activate: Option<PendingActivate>,
    /// The `detail` of the last line that carried one of a step that did not succeed, under that
    /// line's `reason` ([`Progress::read_line`]): the prose of why a step ended as it did, which
    /// [`Record::finished_detail`] gives with the verdict whose reason it is. Additive: written
    /// only when set, and a record without it loads as `None`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<HookDetail>,
    /// How `verify` has deferred in this update's verify window: how often, since when, and what
    /// its last deferral said. The heartbeat shows it while the update runs, and a window that
    /// ends with the hook still deferring is reported with it ([`crate::runner`]). Additive:
    /// written only when set, and a record without it loads as `None`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deferrals: Option<Deferrals>,
    /// The reason and the `detail` of the failure that sent the update to `rollback`, as
    /// [`Progress::reason`] and [`Progress::detail`] held them then: a `rollback` that succeeds
    /// reports that failure with them, whatever its own lines said ([`Progress::restore_cause`]).
    /// Additive: written only when set, and a record without it loads as `None`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cause: Option<HookDetail>,
    /// The end of the standard error of the last step that did not succeed
    /// ([`crate::Ring::tail_lines`]), empty when it wrote none: what [`Record::finished_stderr`]
    /// gives with a verdict other than `Succeeded`. Additive: written only when not empty, and a
    /// record without it loads as empty.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub stderr_tail: Vec<String>,
    /// [`Progress::stderr_tail`] as it was when the update was sent to `rollback`: a `rollback`
    /// that succeeds reports the failure with it ([`Progress::restore_cause`]), whatever the
    /// `rollback` itself wrote. Additive: written only when not empty, and a record without it
    /// loads as empty.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub cause_stderr_tail: Vec<String>,
    /// When the running `rollback` first deferred: its window, `Bounds::rollback_defer_secs`
    /// long, in which it is run again at the hook's wait, begins then. `None` until it defers,
    /// and again once another `rollback` begins. Additive: written only when set, and a record
    /// without it loads as `None`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rollback_deferred: Option<Stamp>,
}

/// The deferrals of `verify` in one verify window ([`Progress::deferrals`]).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Deferrals {
    /// How many runs of `verify` deferred (exit `75`).
    pub count: u32,
    /// When the first of them ended.
    pub since: Stamp,
    /// The class the last of them gave (`release` when its line gave none).
    pub class: Class,
    /// The `reason` the last of them gave; `None` when it gave none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// The `detail` the last of them gave, as the hook wrote it; `None` when it gave none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// The run of `verify` the last of them was ([`Record::attempt`]): a run read again after a
    /// restart is not counted twice.
    pub attempt: u32,
}

impl Deferrals {
    /// The deferrals after one more, the run `attempt`, whose line is `report` and which ended at
    /// `now`: one more counted, the first's time kept, and the class, reason and detail of this
    /// one's line.
    pub fn after(
        before: Option<Deferrals>,
        report: &Report,
        now: Stamp,
        attempt: u32,
    ) -> Deferrals {
        let (count, since) = match before {
            Some(before) => (before.count.saturating_add(1), before.since),
            None => (1, now),
        };
        Deferrals {
            count,
            since,
            class: report.class,
            reason: report.reason.clone(),
            detail: report.detail.clone(),
            attempt,
        }
    }
}

/// The `detail` of a hook's last line, and the `reason` of the same line ([`Progress::detail`]).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HookDetail {
    /// The line's `reason`; `None` when it gave none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// The line's `detail`, as the hook wrote it.
    pub text: String,
}

impl Progress {
    /// The report of a step that exited with `code` and wrote `last_line` (`Report::read`), its
    /// `detail` kept ([`Progress::keep_detail`]) when the step did not succeed.
    pub fn read_line(&mut self, code: Option<i32>, last_line: Option<&str>) -> Report {
        let report = Report::read(last_line.unwrap_or(""));
        if code != Some(0) {
            self.keep_detail(&report);
        }
        report
    }

    /// Keeps the `detail` of a hook's line `report`, under its `reason`, in place of the one
    /// kept before; a line without a `detail` leaves the kept one as it is.
    pub fn keep_detail(&mut self, report: &Report) {
        if let Some(text) = &report.detail {
            self.detail = Some(HookDetail {
                reason: report.reason.clone(),
                text: text.clone(),
            });
        }
    }

    /// Keeps, as [`Progress::cause`], the reason and the detail of the failure that sends the
    /// update to `rollback` now: [`Progress::reason`] and, when it was kept under that reason,
    /// [`Progress::detail`]. A detail kept under another reason is not the failure's.
    pub fn keep_cause(&mut self) {
        let detail = self
            .detail
            .as_ref()
            .filter(|kept| kept.reason == self.reason);
        self.cause = Some(HookDetail {
            reason: self.reason.clone(),
            text: detail.map(|kept| kept.text.clone()).unwrap_or_default(),
        })
        .filter(|cause| !cause.text.is_empty());
        self.cause_stderr_tail = self.stderr_tail.clone();
    }

    /// The reason a `rollback` that succeeded reports the failure that sent the update to it
    /// with: that failure's ([`Progress::reason`]), and its detail ([`Progress::cause`]) made the
    /// one kept again, so that the lines of the `rollback` (a deferral of it with a text of its
    /// own) do not take its place.
    pub fn restore_cause(&mut self) -> Option<String> {
        if let Some(cause) = self.cause.take() {
            self.detail = Some(cause);
        }
        self.stderr_tail = std::mem::take(&mut self.cause_stderr_tail);
        self.reason.clone()
    }
}

/// The `activate` of the updater's own package that waits to be done ([`Progress::activate`]).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingActivate {
    /// The version whose package is to be installed: the binary that runs.
    pub version: String,
    /// What the `Succeeded` the `activate` ends with says of the promotion.
    pub verdict_promotion_pending: bool,
    /// The coordinator's id of the order the update ran for, when it came with one: kept as
    /// [`Progress::report_order_id`] when the `activate` ends. Written only when set.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub order_id: Option<String>,
}

/// How the `activate` of the updater's own package ended ([`RecordStore::settle_activate`]).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Activated {
    /// The package is installed: `Succeeded`, with `reason` (`drift_repaired` when the package
    /// was found at a version hostkeeper did not set).
    Succeeded { reason: Option<String> },
    /// The package could not be installed: `Failed` after the commit (the new binary runs), of
    /// `class`, with the installer's `reason` (`dpkg_error`, `installer_error`).
    Failed { class: Class, reason: String },
}

/// An update of the updater itself waiting for its new binary to start.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AwaitingRestart {
    /// The version the update switched to.
    pub version: String,
    /// What the `Succeeded` the new binary confirms says of the promotion.
    pub verdict_promotion_pending: bool,
    /// The coordinator's id of the order the update ran for, when it came with one: the
    /// settlement keeps it as [`Progress::report_order_id`], whichever binary settles it (the
    /// new one at its start, or the fallback's previous one), since the binary that ran the
    /// order exits before its verdict is sent. Additive: written only when set, and a record
    /// without it (every record of a daemon from before it existed) loads as `None`, its verdict
    /// then reported by no binary.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub order_id: Option<String>,
    /// The version the link `next` of the binary directory was pointed at before this wait was
    /// written: set on a hand-over (docs/design/two-programs.md, 4.3), where `current` is not
    /// moved before the new binary has run, and the binary `current` starts execs `next`
    /// ([`crate::handover`]). A wait without it was written the old way, `current` switched
    /// first, and is settled as before. Additive: written only when set, and a record without it
    /// loads as `None`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next: Option<String>,
    /// How many times a binary that is not the version waited for has exec'd `next` for this
    /// wait: the hand-over's start count, which ends at [`crate::handover::HAND_OVER_TRIES`].
    /// Additive: written only when set, and a record without it loads as `None`, read as no
    /// start yet.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub starts: Option<u32>,
}

/// How an update waiting for the restart ends ([`RecordStore::settle_awaiting_restart`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Settlement {
    /// The new binary runs: `Succeeded`.
    Confirmed,
    /// Another binary runs: `Failed` after the commit, of class release,
    /// [`REASON_SELF_UPDATE_FALLBACK`].
    FellBack,
    /// The new binary runs, and its own package is still to be installed
    /// ([`Progress::activate`]): the record stays unfinished, its verdict written by the
    /// `activate` ([`RecordStore::settle_activate`]).
    Activate,
}

/// The step record.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Record {
    pub schema: u32,
    pub service: String,
    pub target_version: String,
    pub artifact_digest: String,
    /// The sha256 of the artifact (tarball) the order names.
    pub tarball_digest: String,
    pub previous_digest: Option<String>,
    /// The number of this update on this host; the unit names carry it.
    pub generation: u64,
    /// The params file of this update: written once, the same path for every step, removed when
    /// the update ends or is abandoned.
    pub params: PathBuf,
    pub step: Step,
    pub attempt: u32,
    pub state: State,
    pub hook: HookSel,
    pub progress: Progress,
    /// The coordinator's try of the order this update runs for (`Order.try`), when the daemon was
    /// given one. Additive: a record written before the field existed loads with `None`, and a
    /// record without a try is written without the key, byte for byte as before.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub order_try: Option<u64>,
    /// A `force` of the service stopped this update (design section 5.6, step 4): the runner
    /// launches no further step of it and closes it `Failed`, `forced_over`. Additive: written
    /// only when set, and a record without it loads as `false`.
    #[serde(default, skip_serializing_if = "is_false")]
    pub forced: bool,
    /// The record is the journal of a `force` ([`ForceRecord`]), not of a hooked update.
    /// Additive: written only when set, and a record without it loads as `None`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub force: Option<ForceRecord>,
    /// The params file of this update carries `updater.after_force`
    /// ([`hostkeeper_hook::AFTER_FORCE_KEY`]) and the hook has not yet run a step of it to an
    /// exit: until it has, the next update carries the key too ([`Record::after_force_next`]).
    /// Additive: written only when set, and a record without it loads as `false`.
    #[serde(default, skip_serializing_if = "is_false")]
    pub after_force_untold: bool,
}

fn is_false(value: &bool) -> bool {
    !*value
}

impl Record {
    /// The deterministic name of the unit a step of this update runs in.
    pub fn unit(&self, step: Step) -> String {
        crate::systemd::unit_name(&self.service, step, self.generation)
    }

    /// The hook's `detail` of how the update ended: the kept [`Progress::detail`] when the record
    /// is finished with a verdict other than `Succeeded` and its line's `reason` is the record's
    /// (both none counts as the same), and `None` otherwise. A reason the updater gave of its own
    /// (`artifact_changed`, `forced_over`) is no line's, so a detail kept from a step before it
    /// is not given.
    pub fn finished_detail(&self) -> Option<&str> {
        let State::Finished { verdict, reason } = &self.state else {
            return None;
        };
        if matches!(verdict, Verdict::Succeeded { .. }) {
            return None;
        }
        let kept = self.progress.detail.as_ref()?;
        (kept.reason == *reason).then_some(kept.text.as_str())
    }

    /// The end of the standard error of the step that decided how the update ended
    /// ([`Progress::stderr_tail`]) when the record is finished with a verdict other than
    /// `Succeeded`, and nothing otherwise.
    pub fn finished_stderr(&self) -> &[String] {
        match &self.state {
            State::Finished { verdict, .. } if !matches!(verdict, Verdict::Succeeded { .. }) => {
                &self.progress.stderr_tail
            }
            _ => &[],
        }
    }

    /// Whether the update that follows this record carries `updater.after_force`: this record is
    /// the journal of a `force`, which stopped whatever update the hook's record holds, or of an
    /// update that carries the key and whose hook has not yet run a step of it to an exit.
    pub fn after_force_next(&self) -> bool {
        self.force.is_some() || self.after_force_untold
    }

    /// Closes the update as a `force` closes one it stopped: `forced` set, and `Failed` with the
    /// reason `forced_over`, in the phase it had reached (after the commit once a step committed),
    /// of class environment. Nothing of the update is undone.
    pub fn close_forced_over(&mut self) {
        self.forced = true;
        let phase = match self.progress.committed {
            true => Phase::AfterCommit,
            false => Phase::BeforeCommit,
        };
        self.state = State::Finished {
            verdict: Verdict::Failed {
                phase,
                class: Class::Environment,
            },
            reason: Some(REASON_FORCED_OVER.to_owned()),
        };
    }
}

/// What a state directory holds.
#[derive(Debug, PartialEq, Eq)]
pub enum Loaded {
    Absent,
    Current(Box<Record>),
    /// A record written by a newer binary: read, never changed.
    Newer {
        schema: u64,
    },
}

/// A place in the writing of a record, for a test that stops the updater there.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CrashPoint {
    /// Before the n-th write (counted from `1`) touched the disk.
    BeforeWrite(u64),
    /// After the n-th write was durable.
    AfterWrite(u64),
}

/// Why a record could not be read or written.
#[derive(Debug, thiserror::Error)]
pub enum RecordError {
    #[error("cannot use the state directory: {0}")]
    Io(#[from] io::Error),
    #[error("the step record is not readable: {0}")]
    Corrupt(String),
    /// A test gate stopped the updater here, as a crash would.
    #[error("stopped at {0:?}")]
    Crashed(CrashPoint),
}

/// A gate that answers `true` at the points where the updater is to die.
pub type CrashGate = Arc<dyn Fn(CrashPoint) -> bool + Send + Sync>;

/// A test's way to make the n-th write of the record (counted from `1`) fail with an I/O error
/// before it touches the disk, as a full disk would: `Some` for a write that fails.
pub type WriteFault = Arc<dyn Fn(u64) -> Option<io::Error> + Send + Sync>;

/// The record and the params file of one service's updates, in its state directory.
pub struct RecordStore {
    dir: PathBuf,
    gate: Option<CrashGate>,
    fault: Option<WriteFault>,
    writes: AtomicU64,
    /// Held from a read of the record to the write that follows it, wherever the record may be
    /// written by two parties: the runner and a `force` that flags it.
    lock: Arc<Mutex<()>>,
}

impl RecordStore {
    /// The store in `dir`, which exists.
    pub fn new(dir: &Path) -> RecordStore {
        RecordStore {
            dir: dir.to_path_buf(),
            gate: None,
            fault: None,
            writes: AtomicU64::new(0),
            lock: Arc::default(),
        }
    }

    /// The same store, its record lock `lock`: every store of one state directory is given the
    /// same lock, so that a `force` flagging the record ([`RecordStore::mark_forced`]) and the
    /// runner writing it take turns. A store made without one has a lock of its own.
    pub fn with_lock(mut self, lock: Arc<Mutex<()>>) -> RecordStore {
        self.lock = lock;
        self
    }

    /// The record lock, held until the guard is dropped.
    pub(crate) fn hold(&self) -> MutexGuard<'_, ()> {
        self.lock.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Under the record lock, closes the unfinished hooked update the record holds
    /// `Finished{Halt}` with `reason`, launching nothing: what an `abort` writes for an update
    /// whose runner is gone (it stopped `Unstopped`) or held in a step whose unit the abort could
    /// not stop (`unstoppable`). A record that is already finished is left as it is. Returns the
    /// record as it now stands; `None`, and nothing written, when it is absent, the journal of a
    /// force, or written by a newer daemon. The params file is left to the caller.
    pub fn close_halted(&self, reason: &str) -> Result<Option<Record>, RecordError> {
        let _held = self.hold();
        let mut rec = match self.load()? {
            Loaded::Current(rec) if rec.force.is_none() => rec,
            Loaded::Current(_) | Loaded::Absent | Loaded::Newer { .. } => return Ok(None),
        };
        if !matches!(rec.state, State::Finished { .. }) {
            rec.state = State::Finished {
                verdict: Verdict::Halt,
                reason: Some(reason.to_owned()),
            };
            self.save(&rec)?;
        }
        Ok(Some(*rec))
    }

    /// Step 4 of a `force` (design section 5.6): under the record lock, flags the unfinished
    /// hooked update the record holds `forced` and writes it, unless it already is. Returns that
    /// record; `None`, and nothing written, when the record is absent, finished, the journal of
    /// a force, or written by a newer daemon.
    pub fn mark_forced(&self) -> Result<Option<Record>, RecordError> {
        let _held = self.hold();
        let mut rec = match self.load()? {
            Loaded::Current(rec) => rec,
            Loaded::Absent | Loaded::Newer { .. } => return Ok(None),
        };
        let finished = matches!(rec.state, State::Finished { .. });
        if finished | rec.force.is_some() {
            return Ok(None);
        }
        if !rec.forced {
            rec.forced = true;
            self.save(&rec)?;
        }
        Ok(Some(*rec))
    }

    /// The same store, stopped wherever `gate` says: the seam of the crash-and-resume tests.
    pub fn with_crash_gate(mut self, gate: CrashGate) -> RecordStore {
        self.gate = Some(gate);
        self
    }

    /// The same store, its writes of the record failed wherever `fault` says: the seam of the
    /// tests of a record that cannot be written. It can only make a write fail.
    pub fn with_write_fault(mut self, fault: WriteFault) -> RecordStore {
        self.fault = Some(fault);
        self
    }

    /// The state directory the store keeps its files in.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// Under the record lock, when the record holds a verdict to report under `order_id` and
    /// `order_try` ([`Progress::report_order_id`]), marks it reported: the coordinator
    /// acknowledged it. `true` when it wrote; any other record, of another order or try, or
    /// none, is left as it is.
    pub fn verdict_acknowledged(
        &self,
        order_id: &str,
        order_try: u64,
    ) -> Result<bool, RecordError> {
        let _held = self.hold();
        let mut rec = match self.load()? {
            Loaded::Current(rec) => rec,
            Loaded::Absent | Loaded::Newer { .. } => return Ok(false),
        };
        let named = rec.progress.report_order_id.as_deref() == Some(order_id);
        if !(named & (rec.order_try == Some(order_try))) {
            return Ok(false);
        }
        rec.progress.report_order_id = None;
        self.save(&rec)?;
        Ok(true)
    }

    /// Under the record lock, closes the update the record holds as waiting for the restart
    /// ([`Progress::awaiting_restart`]) in one write, the field cleared and its order id kept as
    /// the one to report the verdict under ([`Progress::report_order_id`]): `Succeeded` for
    /// [`Settlement::Confirmed`], with the promotion the field kept, and `Failed` after the
    /// commit, of class release, [`REASON_SELF_UPDATE_FALLBACK`], for [`Settlement::FellBack`].
    /// For [`Settlement::Activate`] the record stays unfinished, the wait replaced by the
    /// `activate` still to be done ([`Progress::activate`], which keeps the order id), in the
    /// same one write.
    /// `false`, and nothing written, when the record is absent, newer, or waits for no restart.
    pub fn settle_awaiting_restart(&self, outcome: Settlement) -> Result<bool, RecordError> {
        let _held = self.hold();
        let mut rec = match self.load()? {
            Loaded::Current(rec) => rec,
            Loaded::Absent | Loaded::Newer { .. } => return Ok(false),
        };
        let Some(awaiting) = rec.progress.awaiting_restart.take() else {
            return Ok(false);
        };
        match outcome {
            Settlement::Activate => {
                rec.progress.activate = Some(PendingActivate {
                    version: awaiting.version,
                    verdict_promotion_pending: awaiting.verdict_promotion_pending,
                    order_id: awaiting.order_id,
                });
            }
            Settlement::Confirmed => {
                rec.progress.report_order_id = awaiting.order_id;
                rec.state = State::Finished {
                    verdict: Verdict::Succeeded {
                        promotion_pending: awaiting.verdict_promotion_pending,
                    },
                    reason: None,
                };
            }
            Settlement::FellBack => {
                rec.progress.report_order_id = awaiting.order_id;
                rec.state = State::Finished {
                    verdict: Verdict::Failed {
                        phase: Phase::AfterCommit,
                        class: Class::Release,
                    },
                    reason: Some(REASON_SELF_UPDATE_FALLBACK.to_owned()),
                };
            }
        }
        self.save(&rec)?;
        Ok(true)
    }

    /// Under the record lock, marks the unfinished update to `version`, which the binary that
    /// runs already is, as waiting for the `activate` of its own package ([`Progress::activate`]),
    /// with the promotion of `finished` and `order_id`: an update or an install of the version
    /// that runs, which needs no restart. A record that already waits for it is not written
    /// again. `false`, and nothing written, when the record holds no unfinished update to
    /// `version` (or is absent or newer).
    pub fn pend_activate(
        &self,
        version: &str,
        verdict_promotion_pending: bool,
        order_id: Option<&str>,
    ) -> Result<bool, RecordError> {
        let _held = self.hold();
        let mut rec = match self.load()? {
            Loaded::Current(rec) => rec,
            Loaded::Absent | Loaded::Newer { .. } => return Ok(false),
        };
        let unfinished = !matches!(rec.state, State::Finished { .. });
        if !(unfinished & (rec.target_version == version)) {
            return Ok(false);
        }
        let pending = PendingActivate {
            version: version.to_owned(),
            verdict_promotion_pending,
            order_id: order_id.map(str::to_owned),
        };
        if rec.progress.activate.as_ref() != Some(&pending) {
            rec.progress.awaiting_restart = None;
            rec.progress.activate = Some(pending);
            self.save(&rec)?;
        }
        Ok(true)
    }

    /// Under the record lock, closes the update whose own package's `activate` waited
    /// ([`Progress::activate`]) as `ended` says, in one write: the field cleared, its order id
    /// kept as the one to report the verdict under ([`Progress::report_order_id`]). `false`, and
    /// nothing written, when the record is absent, newer, or waits for no `activate`.
    pub fn settle_activate(&self, ended: Activated) -> Result<bool, RecordError> {
        let _held = self.hold();
        let mut rec = match self.load()? {
            Loaded::Current(rec) => rec,
            Loaded::Absent | Loaded::Newer { .. } => return Ok(false),
        };
        let Some(pending) = rec.progress.activate.take() else {
            return Ok(false);
        };
        rec.progress.report_order_id = pending.order_id;
        rec.state = match ended {
            Activated::Succeeded { reason } => State::Finished {
                verdict: Verdict::Succeeded {
                    promotion_pending: pending.verdict_promotion_pending,
                },
                reason,
            },
            Activated::Failed { class, reason } => State::Finished {
                verdict: Verdict::Failed {
                    phase: Phase::AfterCommit,
                    class,
                },
                reason: Some(reason),
            },
        };
        self.save(&rec)?;
        Ok(true)
    }

    /// Under the record lock, removes the record when it holds a `Deferred` verdict whose reason
    /// is one of [`REASONS_CLEARED_BY_SELF_UPDATE`]: the updater that deferred the order is gone,
    /// and the next order runs. Any other record, of any state, verdict or reason, is left as it
    /// is, and so is a newer one; no record is fine. `true` when it removed one.
    pub fn clear_updater_old(&self) -> Result<bool, RecordError> {
        let _held = self.hold();
        let rec = match self.load()? {
            Loaded::Current(rec) => rec,
            Loaded::Absent | Loaded::Newer { .. } => return Ok(false),
        };
        let cleared = match &rec.state {
            State::Finished {
                verdict: Verdict::Deferred { .. },
                reason: Some(reason),
            } => REASONS_CLEARED_BY_SELF_UPDATE.contains(&reason.as_str()),
            _ => false,
        };
        if cleared {
            fs::remove_file(self.dir.join(RECORD_FILE))?;
            File::open(&self.dir)?.sync_all()?;
        }
        Ok(cleared)
    }

    /// The params file the updater writes once per update.
    pub fn params_path(&self) -> PathBuf {
        self.dir.join(PARAMS_FILE)
    }

    /// Reads the record.
    pub fn load(&self) -> Result<Loaded, RecordError> {
        let bytes = match fs::read(self.dir.join(RECORD_FILE)) {
            Ok(bytes) => bytes,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Loaded::Absent),
            Err(e) => return Err(e.into()),
        };
        let value: serde_json::Value =
            serde_json::from_slice(&bytes).map_err(|e| RecordError::Corrupt(e.to_string()))?;
        let schema = value.get("schema").and_then(serde_json::Value::as_u64);
        if let Some(schema) = schema.filter(|schema| *schema > u64::from(SCHEMA)) {
            return Ok(Loaded::Newer { schema });
        }
        let record =
            serde_json::from_value(value).map_err(|e| RecordError::Corrupt(e.to_string()))?;
        Ok(Loaded::Current(Box::new(record)))
    }

    /// Writes the record, durably.
    pub fn save(&self, record: &Record) -> Result<(), RecordError> {
        let n = self.writes.fetch_add(1, Ordering::SeqCst) + 1;
        self.cross(CrashPoint::BeforeWrite(n))?;
        if let Some(error) = self.fault.as_ref().and_then(|fault| fault(n)) {
            return Err(RecordError::Io(error));
        }
        let bytes =
            serde_json::to_vec_pretty(record).map_err(|e| RecordError::Corrupt(e.to_string()))?;
        write_atomic(&self.dir, RECORD_FILE, &bytes)?;
        self.cross(CrashPoint::AfterWrite(n))
    }

    /// Refuses a state directory that is not the updater's alone: the params file and the record
    /// live there, so it must be owned by the running user and closed to group and others.
    pub fn check_private(&self) -> Result<(), RecordError> {
        use std::os::unix::fs::MetadataExt;
        let meta = fs::symlink_metadata(&self.dir)?;
        // One comparison: a directory, mine, and closed to group and others.
        let mine = meta.uid() == rustix::process::geteuid().as_raw();
        let private = (meta.is_dir(), mine, meta.mode() & 0o077 == 0);
        if private == (true, true, true) {
            return Ok(());
        }
        Err(RecordError::Io(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "the state directory is not a private directory of the updater",
        )))
    }

    /// Removes the params file; one that is not there is fine.
    pub fn remove_params(&self) -> Result<(), RecordError> {
        match fs::remove_file(self.params_path()) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e.into()),
            _ => Ok(()),
        }
    }

    /// Writes the params file, durably.
    pub fn save_params(&self, text: &str) -> Result<(), RecordError> {
        Ok(write_atomic(&self.dir, PARAMS_FILE, text.as_bytes())?)
    }

    fn cross(&self, point: CrashPoint) -> Result<(), RecordError> {
        match &self.gate {
            Some(gate) if gate(point) => Err(RecordError::Crashed(point)),
            _ => Ok(()),
        }
    }
}

/// Temporary file, fsync, rename, directory fsync.
pub(crate) fn write_atomic(dir: &Path, name: &str, bytes: &[u8]) -> io::Result<()> {
    let tmp = dir.join(format!("{name}.tmp"));
    let mut file = File::create(&tmp)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    fs::rename(&tmp, dir.join(name))?;
    File::open(dir)?.sync_all()
}
