# =============================================================================
# runner_after.mojo -- the runner's machinery: what is written and read of the record under its lock, the switch around the
# steps, and what follows a step that ended.
# =============================================================================
#
# The part of crates/hostkeeper-steps/src/runner.rs that is not the walk of an update: `take_abort`, `flagged`, `write`,
# `interrupted`, `switch_for`, `confirm`, `after`, `move_to`, `report` and `watching`, with the port of the window methods of
# src/runner/window.rs that write the record (`written_before_the_wait`). `runner` holds the walk (`run`, `begin`, `advance`,
# `start`, `launch`) and the public type, `StepRunner`, which wraps a `Core`.
#
# After a step that ended (`Core.after`): a watcher that is under way is judged by `watching`, and never rolls back; any other
# step asks `hostkeeper_hook.next` what follows, with the deferrals of the verify window, the rollback window and a first
# install's decline decided here first. Every move is written to the record (`write`) under the record lock, where a `force`'s
# flag and an abort's ask are read, and the record is closed instead when either is there.
#
# Deviations from the Rust: `Core` is a struct that `StepRunner` holds, where Rust has the methods on `StepRunner`: Mojo
# cannot split a struct's methods across files, and `runner.rs` is longer than a file may be; the runner's four ports are
# type parameters (`StepLauncher`, `StepClock`, `SwitchPort`, `BuiltinPort`); a runner built with another port is made by
# copying every handle the core holds (`with_switch`, `with_builtin`), so that its copies share their state with it.
# =============================================================================

from hostkeeper_hook import (
    Context,
    NextKind,
    Next,
    Outcome,
    Phase,
    Step,
    StepReport,
    Verdict,
    VerdictKind,
    next as hook_next,
)

from hostkeeper_steps.clock import Stamp, StepClock
from hostkeeper_steps.deadman import Watch
from hostkeeper_steps.launcher import StepExit, StepLauncher
from hostkeeper_steps.order import (
    DEFAULT_RETRY_SECS,
    REASON_ABORTED,
    REASON_NO_PREVIOUS_RELEASE,
    WATCH_POLL_SECS,
    AbortHandle,
    CheckFault,
    RunError,
    UpdateOrder,
)
from hostkeeper_steps.order_util import wait_secs
from hostkeeper_steps.record import Loaded, Record, State
from hostkeeper_steps.record_store import RecordStore
from hostkeeper_steps.runner_window import Window, rollback_wait, verdict_reason
from hostkeeper_steps.switch import BuiltinPort, SwitchError, SwitchPort, Toward


def bump(attempt: UInt32) -> UInt32:
    """`attempt` and one more, never past the largest (`saturating_add(1)`)."""
    if attempt == 4294967295:
        return attempt
    return attempt + 1


struct Core[L: StepLauncher, C: StepClock, S: SwitchPort, B: BuiltinPort](Copyable, Movable):
    """What the runner holds and what it does to the record: see the module header."""

    var launcher: Self.L
    var clock: Self.C
    var store: RecordStore
    var watch: Watch
    var fault: Optional[CheckFault]
    var switch: Self.S
    var builtin: Self.B
    var held_success: Bool
    """`StepRunner.with_held_success`."""
    var asked: AbortHandle
    """The generation of the update an abort asked to end."""
    var window: Window[Self.C]

    def __init__(out self, var launcher: Self.L, var clock: Self.C, store: RecordStore, var switch: Self.S, var builtin: Self.B):
        self.window = Window(clock.copy())
        self.launcher = launcher^
        self.clock = clock^
        self.store = store.copy()
        self.watch = Watch()
        self.fault = None
        self.switch = switch^
        self.builtin = builtin^
        self.held_success = False
        self.asked = AbortHandle()

    def with_switch[S2: SwitchPort](self, var switch: S2) -> Core[Self.L, Self.C, S2, Self.B]:
        """The same core, `switch` its switch: what the core holds is shared."""
        var out = Core[Self.L, Self.C, S2, Self.B](
            self.launcher.copy(), self.clock.copy(), self.store.copy(), switch^, self.builtin.copy()
        )
        out.watch = self.watch.copy()
        out.fault = self.fault.copy()
        out.held_success = self.held_success
        out.asked = self.asked.copy()
        out.window = self.window.copy()
        return out^

    def with_builtin[B2: BuiltinPort](self, var builtin: B2) -> Core[Self.L, Self.C, Self.S, B2]:
        """The same core, `builtin` its built-in port: what the core holds is shared."""
        var out = Core[Self.L, Self.C, Self.S, B2](
            self.launcher.copy(), self.clock.copy(), self.store.copy(), self.switch.copy(), builtin^
        )
        out.watch = self.watch.copy()
        out.fault = self.fault.copy()
        out.held_success = self.held_success
        out.asked = self.asked.copy()
        out.window = self.window.copy()
        return out^

    def load(self) raises RunError -> Loaded:
        """The record, as `RecordStore.load` reads it."""
        var loaded: Loaded
        try:
            loaded = self.store.load()
        except e:
            raise RunError.from_record(e)
        return loaded^

    def save(self, rec: Record) raises RunError:
        """Writes the record durably."""
        try:
            self.store.save(rec)
        except e:
            raise RunError.from_record(e)

    def remove_params(self) raises RunError:
        """Removes the params file; one that is not there is fine."""
        try:
            self.store.remove_params()
        except e:
            raise RunError.from_record(e)

    def take_abort(self, mut rec: Record) raises RunError -> Bool:
        """Under the record lock the caller holds: when an abort asked to end `rec`'s update, closes `rec` `Halt`,
        `aborted_by_operator`, or, when the abort already closed the record on disk (it could not stop the step's unit,
        `RecordStore.close_halted`), makes `rec` that record, so that writing it changes nothing. True when `rec` is closed."""
        if not self.asked.take(rec.generation):
            return False
        var loaded = self.load()
        if (
            loaded.kind == Loaded.CURRENT
            and loaded.record.value().generation == rec.generation
            and loaded.record.value().state.is_finished()
        ):
            rec = loaded.record.take()
        else:
            rec.state = State.finished(Verdict.halt(), Optional[String](String(REASON_ABORTED)))
        return True

    def flagged(self, rec: Record) raises RunError -> Bool:
        """Whether the record on disk is this update's and a force flagged it `forced`. The caller holds the record lock."""
        var loaded = self.load()
        if loaded.kind != Loaded.CURRENT:
            return False
        ref disk = loaded.record.value()
        return disk.forced and not disk.force and disk.generation == rec.generation

    def write(self, mut rec: Record) raises RunError:
        """Writes `rec`, under the record lock; when a force flagged the update meanwhile, `rec` is closed `forced_over` first,
        so that the write never clears the flag, and when an abort asked to end it, `rec` is closed `Halt` first
        (`take_abort`)."""
        var held = self.store.hold()
        if self.flagged(rec):
            rec.close_forced_over()
        else:
            _ = self.take_abort(rec)
        var succeeded = rec.state.is_finished() and rec.state.verdict.kind == VerdictKind.SUCCEEDED
        # The updater's own update or install: its success is the new binary's to write.
        if not (self.held_success and succeeded):
            self.save(rec)
        _ = held^

    def interrupted(self, mut rec: Record) raises RunError -> Bool:
        """The one look at what interrupts an update, under the record lock: when a force flagged it, closes `rec`
        `forced_over`, and when an abort asked to end it, closes `rec` `Halt` (`take_abort`); either is written. True when
        `rec` is closed."""
        var held = self.store.hold()
        var closed = False
        if self.flagged(rec):
            rec.close_forced_over()
            closed = True
        else:
            closed = self.take_abort(rec)
        if closed:
            self.save(rec)
        _ = held^
        return closed

    def written_before_the_wait(self, mut rec: Record) raises RunError -> Bool:
        """Writes `rec`, a `verify` or a `rollback` that deferred, before its wait, so that the deferral is on disk for the
        heartbeat while the host waits, and the start of a `rollback`'s window outlives an updater that dies in the wait.
        True when the write closed the update (a force flagged it, or an abort asked to end it): nothing more is done of
        it."""
        self.write(rec)
        return rec.state.is_finished()

    def switch_for(self, order: UpdateOrder, step: Step) raises RunError -> Optional[StepExit]:
        """The switch before `step`, if the step has one. The exit the switch ended the step with (`SwitchError.ENDED`)."""
        var toward = Toward.TARGET
        if step == Step.ROLLBACK:
            # A first install's package is removed after its hook's `rollback` has run (`remove_after`), not before.
            if not order.previous:
                return None
            toward = Toward.BACK
        elif step != Step.CUTOVER:
            return None
        try:
            self.switch.call(toward, order)
        except e:
            if e.kind == SwitchError.FAILED:
                raise RunError.switch(e.text)
            return Optional[StepExit](e.exit.copy())
        return None

    def confirm(self, order: UpdateOrder) raises RunError:
        """The confirming call of the switch. A step cannot end here: an `ENDED` is a failure with its text."""
        try:
            self.switch.call(Toward.CONFIRMED, order)
        except e:
            raise RunError.switch(String(e))

    def move_to(self, mut rec: Record, step: Step):
        """The update goes to `step`, pending, at its first attempt."""
        rec.step = step
        rec.attempt = 1
        rec.state = State.pending()

    def report(self, mut rec: Record, var verdict: Verdict, var reason: Optional[String]):
        """The update is over, or (a pending promotion) the watcher begins."""
        if verdict.kind == VerdictKind.SUCCEEDED and verdict.promotion_pending:
            rec.progress.watching = Optional[Stamp](Stamp.now(self.clock))
            # The verify window is over: the watcher is bounded by the promotion ceiling.
            rec.progress.verify_started = None
            rec.progress.retry = 0
            self.move_to(rec, Step.VERIFY)
        else:
            rec.state = State.finished(verdict^, reason^)

    def watching(self, order: UpdateOrder, mut rec: Record, outcome: Outcome, report: StepReport):
        """The post-success watcher: `verify` again until it exits `0` without the flag. It is outside the table of the contract
        and never runs `rollback`: the commit has happened."""
        var over = False
        if rec.progress.watching:
            var began = rec.progress.watching.value().copy()
            over = self.window.spent(began) >= order.bounds.promotion_ceiling_secs
        var verdict = Verdict.failed(Phase.AFTER_COMMIT, report.class_)
        if outcome == Outcome.SUCCESS and not report.promotion_pending:
            verdict = Verdict.succeeded(False)
        elif outcome == Outcome.SUCCESS and not over:
            self.clock.sleep_secs(wait_secs(report.retry_after_secs, WATCH_POLL_SECS))
            rec.attempt = bump(rec.attempt)
            rec.state = State.pending()
            return
        elif outcome == Outcome.HALT:
            verdict = Verdict.halt()
        rec.state = State.finished(verdict^, report.reason.copy())

    def after(
        self, order: UpdateOrder, mut rec: Record, code: Optional[Int], last_line: Optional[String]
    ) raises RunError:
        """Decides from a step that ended what comes next."""
        var step = rec.step
        var report = rec.progress.read_line(code, last_line)
        var outcome = Outcome.from_exit(code)
        if rec.progress.watching:
            self.watching(order, rec, outcome, report)
            self.write(rec)
            return
        var rollback_left = self.window.rollback_left(order, rec, outcome)
        var ctx = Context()
        ctx.committed = rec.progress.committed
        ctx.promotion_pending = rec.progress.promotion_pending
        ctx.then = rec.progress.then.copy()
        ctx.verify_deadline_passed = self.window.verify_window_passed(order, rec, report)
        if step == Step.ROLLBACK:
            ctx.retries_left = Bool(rollback_left)
        elif step == Step.CLEANUP:
            ctx.retries_left = rec.progress.retry < order.bounds.cleanup_retries
        ctx.observe(step, report)
        rec.progress.committed = ctx.committed
        rec.progress.promotion_pending = ctx.promotion_pending
        var passed = ctx.verify_deadline_passed
        var ended = self.window.window_ended(order, rec, outcome, code, report, passed)
        # A first install has no release to go back to: a `rollback` that fails saying so declines the install, which ends
        # `Failed` rather than in a halt (C3).
        var declined = False
        if step == Step.ROLLBACK and not order.previous and outcome == Outcome.FAILURE and report.reason:
            declined = report.reason.value() == REASON_NO_PREVIOUS_RELEASE
        var then = Next.report(Verdict.halt())
        if declined:
            var phase = Phase.BEFORE_COMMIT
            if ctx.committed:
                phase = Phase.AFTER_COMMIT
            then = Next.report(Verdict.failed(phase, report.class_))
        elif ended:
            then = ended.value().rollback(ctx.committed)
        else:
            then = hook_next(step, outcome, report, ctx)
        if then.kind == NextKind.RUN:
            if step == Step.CUTOVER:
                rec.progress.verify_started = Optional[Stamp](Stamp.now(self.clock))
            rec.progress.retry = 0
            self.move_to(rec, then.step)
        elif then.kind == NextKind.AGAIN:
            var again = then.step
            var written = again == Step.VERIFY or again == Step.ROLLBACK
            if written and self.written_before_the_wait(rec):
                return
            var wait = wait_secs(then.after_secs, DEFAULT_RETRY_SECS)
            self.clock.sleep_secs(rollback_wait(wait, rollback_left))
            if again != Step.VERIFY:
                rec.progress.retry += 1
            rec.attempt = bump(rec.attempt)
            rec.state = State.pending()
        elif then.kind == NextKind.ROLLBACK:
            rec.progress.then = Optional[Verdict](then.verdict.copy())
            rec.progress.reason = report.reason.copy()
            if ended:
                ended.value().keep(rec.progress)
            rec.progress.keep_cause()
            rec.progress.retry = 0
            rec.progress.rollback_deferred = None
            self.move_to(rec, Step.ROLLBACK)
        else:
            var verdict = then.verdict.copy()
            # A `cleanup` succeeded: the switch is confirmed before the verdict is written or the watcher begins. On an
            # error the record on disk is still `cleanup` done.
            if verdict.kind == VerdictKind.SUCCEEDED:
                self.confirm(order)
            var reason = verdict_reason(step, outcome, report.reason.copy(), rec.progress)
            self.report(rec, verdict^, reason^)
        self.write(rec)
