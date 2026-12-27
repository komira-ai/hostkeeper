# =============================================================================
# resume.mojo -- the resume table of the daemon's start: what becomes of an
# update the step record holds unfinished, after the daemon died and after the
# host rebooted.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/resume.rs (docs/design/hostkeeper-
# design.md, section 6.5):
#
#   | Record | Daemon died, host did not reboot | Host rebooted (boot id changed) |
#   |---|---|---|
#   | `prepare` pending or running | stop the unit by name, run `prepare` again | run `rollback`, then report Deferred `rebooted` |
#   | `cutover` pending or running, nothing committed | stop the unit, run `cutover` again | run `rollback` before any unit starts, then Failed `before_commit` |
#   | `cutover` or later, a step has committed | run the step again | restart of the new release; continue with the next step |
#   | `verify` running | run `verify` again | nothing committed: `rollback`, Failed `gate_release`; committed: continue `verify` with a fresh window |
#   | `rollback` or `cleanup` running | run it again | run it again |
#   | `done` | recompute the next step | recompute the next step |
#
# `resume_action` is the table, a pure function of the record and whether the host
# rebooted. `resume` rewrites a record for its action, so that the runner then does what
# the cell says: the runner already stops the unit of a step found `running` and runs it
# again, and decides what follows a step found `done`; a cell it does not do by itself is
# written into the record here (a step cut off by the reboot is read as killed, or moved
# to the step the cell names). The caller writes a changed record before anything runs.
#
# Deviations from the Rust: `ResumeAction` is a struct with a `kind` and the data of the
# two kinds that have some (`reason`, `phase`); `resume` returns a `Resumed` (the action
# and whether the record changed) where Rust returns a pair.
# =============================================================================

from hostkeeper_hook import Phase, Step, Verdict

from hostkeeper_steps.clock import Stamp, StepClock
from hostkeeper_steps.record import HookSel, Record, State

comptime REASON_REBOOTED = "rebooted"
"""The reason of the `Deferred` an update reports when a reboot cut off its `prepare`."""


struct ResumeAction(Copyable, Equatable, Movable, Writable):
    """What the start pass does with an update the step record holds: one cell of the table."""

    comptime STOP_UNIT_AND_RERUN: Int = 0
    """Stop the unit of the step by name, then run the step again."""
    comptime ROLLBACK_THEN_DEFERRED: Int = 1
    """Run `rollback`, then report `Deferred` with `reason`."""
    comptime ROLLBACK_THEN_FAILED: Int = 2
    """Run `rollback`, then report `Failed` in `phase`."""
    comptime RESTART_NEW_RELEASE_CONTINUE_NEXT: Int = 3
    """The reboot restarted the new release, so the step it cut off is over: continue with the next step, `verify`, its window
    begun now."""
    comptime CONTINUE_VERIFY_FRESH_WINDOW: Int = 4
    """Run `verify` again, its window begun now."""
    comptime RERUN_STEP: Int = 5
    """Run the step: it had not started, or its unit ended with the host."""
    comptime RECOMPUTE_NEXT: Int = 6
    """The step ended: what follows is decided from how it ended."""
    comptime NOTHING_FINISHED: Int = 7
    """The update is over: there is nothing to resume."""
    comptime WATCHER_RESTART: Int = 8
    """The post-success watcher runs again (section 6.4); after a reboot its ceiling begins now."""
    var kind: Int
    """Which cell."""
    var reason: String
    """`ROLLBACK_THEN_DEFERRED`: the reason of the verdict."""
    var phase: Phase
    """`ROLLBACK_THEN_FAILED`: the phase of the verdict."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.reason = String()
        self.phase = Phase.BEFORE_COMMIT

    @staticmethod
    def rollback_then_deferred(reason: String) -> Self:
        """Run `rollback`, then report `Deferred` for `reason`."""
        var action = Self(Self.ROLLBACK_THEN_DEFERRED)
        action.reason = reason.copy()
        return action^

    @staticmethod
    def rollback_then_failed(phase: Phase) -> Self:
        """Run `rollback`, then report `Failed` in `phase`."""
        var action = Self(Self.ROLLBACK_THEN_FAILED)
        action.phase = phase
        return action^

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.ROLLBACK_THEN_DEFERRED:
            return self.reason == other.reason
        if self.kind == Self.ROLLBACK_THEN_FAILED:
            return self.phase == other.phase
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self.kind == Self.STOP_UNIT_AND_RERUN:
            writer.write("StopUnitAndRerun")
        elif self.kind == Self.ROLLBACK_THEN_DEFERRED:
            writer.write('RollbackThenDeferred { reason: "', self.reason, '" }')
        elif self.kind == Self.ROLLBACK_THEN_FAILED:
            writer.write("RollbackThenFailed { phase: ", _phase_debug(self.phase), " }")
        elif self.kind == Self.RESTART_NEW_RELEASE_CONTINUE_NEXT:
            writer.write("RestartNewReleaseContinueNext")
        elif self.kind == Self.CONTINUE_VERIFY_FRESH_WINDOW:
            writer.write("ContinueVerifyFreshWindow")
        elif self.kind == Self.RERUN_STEP:
            writer.write("RerunStep")
        elif self.kind == Self.RECOMPUTE_NEXT:
            writer.write("RecomputeNext")
        elif self.kind == Self.NOTHING_FINISHED:
            writer.write("NothingFinished")
        else:
            writer.write("WatcherRestart")


def _phase_debug(phase: Phase) -> String:
    """The variant name of `phase`, as Rust's `Debug` writes it."""
    if phase == Phase.BEFORE_COMMIT:
        return "BeforeCommit"
    if phase == Phase.GATE_RELEASE:
        return "GateRelease"
    if phase == Phase.GATE_ENVIRONMENT:
        return "GateEnvironment"
    if phase == Phase.AFTER_COMMIT:
        return "AfterCommit"
    return "Halt"


struct Resumed(Copyable, Movable):
    """What `resume` did: the cell, and whether the record changed."""

    var action: ResumeAction
    """The cell of the table."""
    var changed: Bool
    """Whether the record was rewritten: a changed record must be written before anything of the update runs."""

    def __init__(out self, var action: ResumeAction, changed: Bool):
        self.action = action^
        self.changed = changed


def resume_action(rec: Record, rebooted: Bool) -> ResumeAction:
    """The cell of the table for `rec`: `rebooted` is whether the host booted since the step was cut off."""
    var watching = Bool(rec.progress.watching)
    var awaiting = Bool(rec.progress.awaiting_restart) or Bool(rec.progress.activate)
    # Not a row of the table: the update has its verdict.
    if rec.state.kind == State.FINISHED:
        return ResumeAction(ResumeAction.NOTHING_FINISHED)
    # Not a row of the table either: an update of the updater itself waiting for its new binary, or for its own package's
    # `activate` after the new binary confirmed, has run every step, and is settled before the start pass, never resumed
    # (selfupdate settle, design section 6.6; docs/design/packages-native.md, section 10.4).
    if awaiting:
        return ResumeAction(ResumeAction.NOTHING_FINISHED)
    # Not a row of the table either: the post-success watcher is outside it, and it never runs `rollback` (section 6.4).
    if watching:
        return ResumeAction(ResumeAction.WATCHER_RESTART)
    # | `done` | recompute the next step | recompute the next step |
    if rec.state.kind == State.DONE:
        return ResumeAction(ResumeAction.RECOMPUTE_NEXT)
    # In the column "daemon died", a step found `running` has its unit stopped by name before it runs again; one found
    # `pending` never started a unit.
    var again = ResumeAction(ResumeAction.RERUN_STEP)
    if rec.state.kind == State.RUNNING:
        again = ResumeAction(ResumeAction.STOP_UNIT_AND_RERUN)
    var committed = rec.progress.committed
    if rec.step == Step.PREPARE:
        # `prepare` is the first step: nothing can have committed before it.
        if rebooted:
            return ResumeAction.rollback_then_deferred(String(REASON_REBOOTED))
        return again^
    if rec.step == Step.CUTOVER:
        if not rebooted:
            return again^
        if committed:
            return ResumeAction(ResumeAction.RESTART_NEW_RELEASE_CONTINUE_NEXT)
        return ResumeAction.rollback_then_failed(Phase.BEFORE_COMMIT)
    if rec.step == Step.VERIFY:
        # A `verify` pending between two runs is read the same: before the commit a reboot is an abort, section 8.3.
        if not rebooted:
            return again^
        if committed:
            return ResumeAction(ResumeAction.CONTINUE_VERIFY_FRESH_WINDOW)
        return ResumeAction.rollback_then_failed(Phase.GATE_RELEASE)
    # `rollback` and `cleanup` running: run it again; after a reboot its unit ended with the host, so nothing is left to stop.
    # `uninstall`, `drain` and `resume` are no steps of an update and no record of one holds them; were one to, each is read
    # as these two are.
    if not rebooted:
        return again^
    return ResumeAction(ResumeAction.RERUN_STEP)


def _read_as_killed(mut rec: Record):
    """The step ended with no exit code and no last line, as a step killed by the reboot."""
    rec.state = State.done(Optional[Int32](), Optional[String]())


def _move_to_rollback(mut rec: Record):
    """`rollback` from the new release is the next step, its window not yet begun."""
    rec.step = Step.ROLLBACK
    rec.attempt = 1
    rec.state = State.pending()
    rec.hook = HookSel.NEW
    rec.progress.retry = 0
    rec.progress.rollback_deferred = None


def _restart(mut rec: Record):
    """A step whose unit ended with the host runs again as its next attempt (a count that has reached its largest value stays
    there); a pending one is left."""
    if rec.state.kind == State.RUNNING:
        if rec.attempt != UInt32(4294967295):
            rec.attempt += 1
        rec.state = State.pending()


def _restamp(mut stamp: Optional[Stamp], now: Stamp):
    """A stamp of another boot, or of an unknown one, becomes `now`."""
    if Bool(stamp) and not stamp.value().same_boot(now):
        stamp = Optional[Stamp](now.copy())


def resume[C: StepClock](mut rec: Record, rebooted: Bool, clock: C) -> Resumed:
    """Reads the record of an unfinished update at the daemon's start and rewrites it for its cell of the table. `rebooted` is
    whether the host booted since the last start pass that ended; a step the record holds as running that started in this boot
    was not cut off by the boot (a start after it ran the step and was itself stopped before it ended), and is read as after a
    death of the daemon. A window or a ceiling begun in another boot begins now: the time that passed before the boot is
    unknown, and a stamp of another boot never runs out in this one (`Stamp.elapsed_secs`).

    Returns the cell's action and whether the record changed: a changed record must be written before anything of the update
    runs. A finished record is never changed."""
    var now = Stamp.now(clock)
    var started_now = rec.state.kind == State.RUNNING and rec.state.started.same_boot(now)
    var action = resume_action(rec, rebooted and not started_now)
    if action.kind == ResumeAction.NOTHING_FINISHED:
        return Resumed(action^, False)
    var before = rec.copy()
    _restamp(rec.progress.verify_started, now)
    _restamp(rec.progress.watching, now)
    _restamp(rec.progress.rollback_deferred, now)
    if action.kind == ResumeAction.ROLLBACK_THEN_DEFERRED:
        _move_to_rollback(rec)
        rec.progress.then = Optional[Verdict](Verdict.deferred(Optional[UInt64]()))
        rec.progress.reason = Optional[String](action.reason.copy())
    elif action.kind == ResumeAction.ROLLBACK_THEN_FAILED:
        # The runner reads a step that ended with no exit code as killed: after `cutover` and before the commit that is
        # `rollback`, then `Failed(before_commit)`, and after `verify` it is `rollback`, then `Failed(gate_release)`.
        _read_as_killed(rec)
    elif action.kind == ResumeAction.RESTART_NEW_RELEASE_CONTINUE_NEXT:
        rec.step = Step.VERIFY
        rec.attempt = 1
        rec.state = State.pending()
        rec.progress.retry = 0
        rec.progress.verify_started = Optional[Stamp](now^)
        rec.progress.deferrals = None
    elif action.kind == ResumeAction.CONTINUE_VERIFY_FRESH_WINDOW:
        # A fresh window counts its own deferrals: the count and the seconds of its end are of the one window.
        rec.progress.verify_started = Optional[Stamp](now^)
        rec.progress.deferrals = None
        _restart(rec)
    elif action.kind == ResumeAction.RERUN_STEP:
        _restart(rec)
    return Resumed(action^, not (rec == before))
