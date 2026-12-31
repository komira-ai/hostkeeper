# =============================================================================
# runner_window.mojo -- the verify window: how much of it is spent and left, the deferrals of `verify` in it, and how a
# window that ends with the hook still deferring is reported; and the window of a deferred `rollback`.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/runner/window.rs.
#
# A `verify` that defers (exit `75`) is run again after its wait until `verify_deadline_secs` after `cutover` succeeded. Each
# deferral is counted in the step record, with the class, the reason and the detail of its line, and written before the wait,
# so that the heartbeat shows what the host waits for while it waits. The window ends with the hook still deferring when a
# deferral leaves no time for another run, or when the last run is stopped by the window (its bound is what the window has
# left) or not started at all because nothing is left. Such a window is reported as `Failed` of the class of the last deferral,
# with its reason (`REASON_VERIFY_DEADLINE` when it gave none) and the detail `verify deferred N times over S seconds; last
# reason: R; last detail: D`: never the class `release` of a run the window cut off, which wrote no line.
#
# The rollback window: a `rollback` that defers is run again at the hook's wait, never less than a second, until it completes
# or `rollback_defer_secs` has passed since its first deferral; the last wait is cut to what is left of the window, so that the
# last run is at its end. A deferral after that is read as a failure. The window is measured as the verify window is
# (`Window.spent`): on the monotonic clock, through a restart of the updater, and from the first look after a boot.
#
# Deviations from the Rust: the methods Rust adds to `StepRunner` here are those of `Window`, the clock and the boot windows
# the runner has met (the `met` map of Rust, a list under a spin lock); `written_before_the_wait` writes the record and is
# the runner's (`runner_after`), not the window's.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_hook import Class, Next, Outcome, Phase, Step, StepReport, Verdict

from hostkeeper_steps.clock import Stamp, StepClock
from hostkeeper_steps.launcher import Bound
from hostkeeper_steps.order import DEFAULT_RETRY_SECS, REASON_VERIFY_DEADLINE, UpdateOrder
from hostkeeper_steps.order_util import wait_secs
from hostkeeper_steps.record import Deferrals, HookDetail, Progress, Record


struct Ended(Copyable, Movable):
    """A verify window that ended while `verify` was deferring: the deferrals, and the seconds the window ran."""

    var deferrals: Deferrals
    var spent_secs: UInt64

    def __init__(out self, var deferrals: Deferrals, spent_secs: UInt64):
        self.deferrals = deferrals^
        self.spent_secs = spent_secs

    def rollback(self, committed: Bool) -> Next:
        """`rollback`, then `Failed` of the class of the last deferral: in the phase `gate_release` or `gate_environment` by
        that class, `after_commit` once a step committed."""
        var class_ = self.deferrals.class_
        var phase = Phase.AFTER_COMMIT
        if not committed:
            if class_ == Class.RELEASE:
                phase = Phase.GATE_RELEASE
            else:
                phase = Phase.GATE_ENVIRONMENT
        return Next.rollback(Verdict.failed(phase, class_))

    def reason(self) -> String:
        """The reason the window's `Failed` is reported with: the last deferral's, or `REASON_VERIFY_DEADLINE`."""
        if self.deferrals.reason:
            return self.deferrals.reason.value().copy()
        return String(REASON_VERIFY_DEADLINE)

    def text(self) -> String:
        """The detail the window's `Failed` is reported with, in words: how many deferrals over how many seconds, and the last
        one's reason and detail (`none` for one it did not give)."""
        var times = String("times")
        if self.deferrals.count == 1:
            times = "time"
        var reason = String("none")
        if self.deferrals.reason:
            reason = self.deferrals.reason.value().copy()
        var detail = String("none")
        if self.deferrals.detail:
            detail = self.deferrals.detail.value().copy()
        return (
            "verify deferred "
            + String(self.deferrals.count)
            + " "
            + times
            + " over "
            + String(self.spent_secs)
            + " seconds; last reason: "
            + reason
            + "; last detail: "
            + detail
        )

    def keep(self, mut progress: Progress):
        """Makes the window's reason and detail the ones `progress` holds for the `rollback` that follows: the reason the verdict
        is reported with, and the detail kept under it."""
        var reason = self.reason()
        progress.reason = Optional[String](reason.copy())
        progress.detail = Optional[HookDetail](HookDetail(Optional[String](reason^), self.text()))


def verdict_reason(
    step: Step, outcome: Outcome, said: Optional[String], mut progress: Progress
) -> Optional[String]:
    """The reason a verdict reached after `step` ended as `outcome` is reported with, `said` the reason of that step's line: for
    a `rollback` that succeeded, the failure's that sent the update to it (`Progress.restore_cause`), or else its own; for any
    other step its own, or else the one `progress` holds."""
    if step == Step.ROLLBACK and outcome == Outcome.SUCCESS:
        var restored = progress.restore_cause()
        if restored:
            return restored^
        return said.copy()
    if said:
        return said.copy()
    return progress.reason.copy()


def rollback_wait(wait: UInt64, left: Optional[UInt64]) -> UInt64:
    """How long to wait before a deferred step runs again: the hook's `wait`, and for a `rollback` in its window (`left`, from
    `Window.rollback_left`) at least a second and at most what is left of the window."""
    if not left:
        return wait
    if wait < 1:
        return 1
    if wait > left.value():
        return left.value()
    return wait


struct _Met(Copyable, Movable):
    var known: Bool
    var boot: String
    var mono_secs: UInt64
    var first: UInt64

    def __init__(out self, known: Bool, boot: String, mono_secs: UInt64, first: UInt64):
        self.known = known
        self.boot = boot.copy()
        self.mono_secs = mono_secs
        self.first = first


struct _MetState(Movable):
    var lock: SpinMutex
    var seen: List[_Met]

    def __init__(out self):
        self.lock = SpinMutex()
        self.seen = List[_Met]()


struct Window[C: StepClock](Copyable, Movable):
    """The windows of the runner, measured on its clock: each window stamp of another or an unknown boot, and the second on the
    monotonic clock at which this runner first met it (`StepRunner.spent`)."""

    var _clock: Self.C
    var _met: ArcPointer[_MetState]

    def __init__(out self, var clock: Self.C):
        self._clock = clock^
        self._met = ArcPointer[_MetState](_MetState())

    def spent(self, began: Stamp) -> UInt64:
        """The seconds spent of the window begun at `began`: on the clock when it is of this boot (`Stamp.elapsed_secs`). One
        that may be of another boot, its boot id or the clock's being another or unknown, begins again when this runner first
        meets it, and from then is measured on the monotonic clock of this process (which no boot outlives): a boot id that
        stays unreadable restarts the window once, never at every read."""
        var elapsed = began.elapsed_secs(self._clock)
        if elapsed:
            return elapsed.value()
        var now = self._clock.mono_secs()
        var known = Bool(began.boot_id)
        var boot = String()
        if known:
            boot = began.boot_id.value().as_str()
        var first = now
        self._met[].lock.lock()
        var found = False
        for i in range(len(self._met[].seen)):
            ref seen = self._met[].seen[i]
            if seen.known == known and seen.boot == boot and seen.mono_secs == began.mono_secs:
                first = seen.first
                found = True
        if not found:
            self._met[].seen.append(_Met(known, boot, began.mono_secs, now))
        self._met[].lock.unlock()
        if now > first:
            return now - first
        return 0

    def rollback_left(self, order: UpdateOrder, mut rec: Record, outcome: Outcome) -> Optional[UInt64]:
        """The seconds left of the window of the `rollback` `rec` is at, after a run of it that ended as `outcome`: for a
        deferral, the window begun at its first deferral (now, for the first), none once nothing is left; none for any other
        step or ending."""
        if rec.step != Step.ROLLBACK or outcome != Outcome.DEFERRED:
            return None
        if not rec.progress.rollback_deferred:
            rec.progress.rollback_deferred = Optional[Stamp](Stamp.now(self._clock))
        var began = rec.progress.rollback_deferred.value().copy()
        var spent = self.spent(began)
        var left = UInt64(0)
        if order.bounds.rollback_defer_secs > spent:
            left = order.bounds.rollback_defer_secs - spent
        if left > 0:
            return Optional[UInt64](left)
        return None

    def bound(self, order: UpdateOrder, rec: Record) -> Optional[Bound]:
        """The bound of the step about to run: its own, and for `verify` before the update has succeeded no more than the time
        left of the verify window. None when nothing is left."""
        var own = order.bounds.bound(rec.step)
        if not own:
            return None
        if rec.progress.verify_started and rec.step == Step.VERIFY:
            var spent = self.spent(rec.progress.verify_started.value().copy())
            var left = UInt64(0)
            if order.bounds.verify_deadline_secs > spent:
                left = order.bounds.verify_deadline_secs - spent
            var secs = own.value().secs
            if left < secs:
                secs = left
            if secs == 0:
                return None
            return Optional[Bound](Bound(False, secs))
        return own^

    def verify_window_passed(self, order: UpdateOrder, rec: Record, report: StepReport) -> Bool:
        """Whether another run of `verify` after the wait would fall outside the verify window."""
        if not rec.progress.verify_started:
            return False
        var wait = wait_secs(report.retry_after_secs, DEFAULT_RETRY_SECS)
        var spent = self.spent(rec.progress.verify_started.value().copy())
        var total = spent + wait
        if total < spent:
            total = ~UInt64(0)
        return total >= order.bounds.verify_deadline_secs

    def window_ended(
        self,
        order: UpdateOrder,
        mut rec: Record,
        outcome: Outcome,
        code: Optional[Int],
        report: StepReport,
        passed: Bool,
    ) -> Optional[Ended]:
        """After a run of `verify` in the verify window ended as `outcome` (`code` its exit code, `report` its line): a deferral
        counted in `rec` (`Deferrals.after`; once per run, so a run read again after a restart is not counted twice), and the
        window, when it ended with the hook deferring: a deferral that leaves no time for another run (`passed`, as
        `verify_window_passed` says), or a run with no exit code (stopped by its bound, or not started) once the window is
        spent, after at least one deferral. None for any other step or ending: a `verify` that fails or halts of its own is
        reported as it says."""
        if rec.step != Step.VERIFY or not rec.progress.verify_started:
            return None
        var began = rec.progress.verify_started.value().copy()
        var attempt = rec.attempt
        var counted = False
        if rec.progress.deferrals:
            counted = rec.progress.deferrals.value().attempt == attempt
        if outcome == Outcome.DEFERRED and not counted:
            var before = rec.progress.deferrals.copy()
            var now = Stamp.now(self._clock)
            rec.progress.deferrals = Optional[Deferrals](Deferrals.after(before, report, now, attempt))
        var spent_secs = self.spent(began)
        var ended = False
        if outcome == Outcome.DEFERRED:
            ended = passed
        elif outcome == Outcome.FAILURE:
            ended = not code and spent_secs >= order.bounds.verify_deadline_secs
        if not ended or not rec.progress.deferrals:
            return None
        return Optional[Ended](Ended(rec.progress.deferrals.value().copy(), spent_secs))
