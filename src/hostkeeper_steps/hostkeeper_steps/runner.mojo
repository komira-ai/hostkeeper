# =============================================================================
# runner.mojo -- the step runner: one update of one service, from `prepare` to its verdict, through a `StepLauncher`, with
# every move written to the step record first.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/runner.rs (the public type and the walk of an update; the record machinery and what
# follows a step are in `runner_after`, the windows in `runner_window`, the order and its errors in `order`, the ports in
# `switch`).
#
# The runner runs inside the daemon, the one root process of the host (docs/design/hostkeeper-design.md, 6.2). It asks
# `hostkeeper_hook.next` what follows each step, it runs nothing that is not in a staged release it has checked against the
# digest the updater verified, and a crash at any point leaves a record that `StepRunner.run()` picks up: a step found `running`
# has its unit stopped by name and is run again, a step found `done` is not.
#
# The daemon's own moves around the hook's steps, `current` and `previous` switched to the target immediately before `cutover`
# and back immediately before an update's `rollback` (design section 5.2, steps 5 and 6; a first install's package is removed
# after its hook's `rollback` is recorded done), come in through the runner's `SwitchPort`: the runner calls it around those
# steps, resumed ones included, so the switch must be idempotent. A third call, `Toward.CONFIRMED`, comes once a `cleanup` has
# succeeded and before the verdict is written (and before the post-success watcher begins): if it fails the runner stops with
# the record still at `cleanup` done, so the next run calls it again. A `force` of the service may flag the record `forced`
# while an update runs (design section 5.6, steps 4 to 6). The runner reads the flag on disk, under the record lock, before it
# launches any step (a resumed one included) and in every write after a step returns: once it is set, the update is closed
# `Failed`, `forced_over` (`Record.close_forced_over`), its params file is removed, and nothing more is launched, `rollback`
# and `cleanup` included. An `abort` (`StepRunner.abort`) is read at the same places, from memory: the update is closed `Halt`,
# `aborted_by_operator`, with nothing more launched either.
#
# Deviations from the Rust:
#
#   * The runner is generic over its four ports: the launcher, the clock, the switch and the built-in port (`StepRunner[L, C,
#     S, B]`), where Rust boxes trait objects and holds the switch and the built-in port in an `Option`; `step_runner` makes the
#     runner with neither (`NoSwitch`, `NoBuiltin`), `with_switch` and `with_builtin` give it one. A launcher and a clock are
#     handles: the runner and the dead-man hold the same ones.
#   * The runner's `Watch` and its ask for an abort are handles the runner makes (`watch()`, `abort_handle()`), and a test
#     whose hook sits inside the launcher (which the runner holds) hands the runner its own instead (`with_watch`,
#     `with_abort`): the hook holds what it needs of the runner, never the runner.
#   * `UpdateOrder.previous_hook`, `hook_of` and `PreviousHook` are as in `order` and `order_util`; `Finished` is `record`'s.
#   * The errors the runner raises are one struct, `RunError` (see `order`); every Rust `?` on a record or launcher error is the
#     conversion `RunError.from_record` or `from_launch`.
# =============================================================================

from hostkeeper_config import MAX_UNIT_NAME, is_service_name
from hostkeeper_hook import (
    AFTER_FORCE_KEY,
    ARTIFACT_DIGEST_KEY,
    PREVIOUS_RELEASE_KEY,
    PREVIOUS_VERSION_KEY,
    STAGED_RELEASE_KEY,
    TARGET_VERSION_KEY,
    Scalar,
    Step,
    Verdict,
    VerdictKind,
)

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.artifact import ArtifactError
from hostkeeper_steps.ceiling import read as ceiling_read
from hostkeeper_steps.clock import Stamp, StepClock
from hostkeeper_steps.deadman import Watch
from hostkeeper_steps.launcher import Invocation, LaunchError, StepCall, StepExit, StepLauncher
from hostkeeper_steps.order import (
    REASON_ARTIFACT_CHANGED,
    REASON_HALT_CLEARED,
    UPDATER_PROTOCOL,
    AbortHandle,
    CheckFault,
    RunError,
    UpdateOrder,
)
from hostkeeper_steps.order_util import hook_of, longest_step_unit, path_str, same_update
from hostkeeper_steps.record import (
    REASON_UPDATER_OLD,
    SCHEMA,
    Finished,
    HookSel,
    Loaded,
    Progress,
    Record,
    State,
)
from hostkeeper_steps.record_store import RecordStore
from hostkeeper_steps.runner_after import Core, bump
from hostkeeper_steps.switch import BuiltinPort, NoBuiltin, NoSwitch, SwitchPort, remove_after, remove_unstarted


struct Ran(Copyable, Movable):
    """How a launch of a step ended: with an exit, or with the hook not started."""

    comptime EXIT: Int = 0
    """The step ran to an end (or was ended by the switch, or not started for want of time): `exit`."""
    comptime NO_START: Int = 1
    """The hook could not be started."""
    var kind: Int
    var exit: StepExit

    def __init__(out self, kind: Int, var exit: StepExit):
        self.kind = kind
        self.exit = exit^

    @staticmethod
    def ended(var exit: StepExit) -> Self:
        """The step ended with `exit`."""
        return Self(Self.EXIT, exit^)

    @staticmethod
    def no_start() -> Self:
        """The hook did not start."""
        return Self(Self.NO_START, StepExit(None, None, List[String]()))


def _code32(code: Optional[Int]) -> Optional[Int32]:
    """An exit code as the `done` state keeps it."""
    if code:
        return Optional[Int32](Int32(code.value()))
    return None


def _code(code: Optional[Int32]) -> Optional[Int]:
    """The exit code a `done` state keeps."""
    if code:
        return Optional[Int](Int(code.value()))
    return None


def _same_try(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    if a and b:
        return a.value() == b.value()
    return not a and not b


def _is_sha256_hex(text: String) -> Bool:
    """Whether `text` is exactly 64 digits, lower-case hexadecimal."""
    var bytes = text.as_bytes()
    if len(bytes) != 64:
        return False
    for b in bytes:
        var digit = b >= 0x30 and b <= 0x39
        var letter = b >= 0x61 and b <= 0x66
        if not (digit or letter):
            return False
    return True


struct StepRunner[L: StepLauncher, C: StepClock, S: SwitchPort, B: BuiltinPort](Copyable, Movable):
    """Runs the updates of one service."""

    var core: Core[Self.L, Self.C, Self.S, Self.B]

    def __init__(
        out self, var launcher: Self.L, var clock: Self.C, store: RecordStore, var switch: Self.S, var builtin: Self.B
    ):
        self.core = Core[Self.L, Self.C, Self.S, Self.B](launcher^, clock^, store, switch^, builtin^)

    def __init__(out self, var core: Core[Self.L, Self.C, Self.S, Self.B]):
        self.core = core^

    def with_held_success(var self) -> Self:
        """The same runner, the `Succeeded` of an update or an install returned and never written: the record stays at the step
        that reached it (`done` at `cleanup`), unfinished, for the caller to finish. This is the updater's own update or
        install (design section 6.6), which only its new binary may record as succeeded, once it has run
        (`selfupdate.follow_on`, `selfupdate.settle`), or this one, when it already is the version ordered. A run of the same
        order again recomputes the same verdict from the record and launches nothing."""
        self.core.held_success = True
        return self^

    def with_switch[S2: SwitchPort](self, var switch: S2) -> StepRunner[Self.L, Self.C, S2, Self.B]:
        """The same runner, `switch` called before every run of `cutover` and of `rollback`."""
        return StepRunner[Self.L, Self.C, S2, Self.B](self.core.with_switch(switch^))

    def with_builtin[B2: BuiltinPort](self, var builtin: B2) -> StepRunner[Self.L, Self.C, Self.S, B2]:
        """The same runner, `builtin` run for each step of an order with `builtin_steps` in place of a command."""
        return StepRunner[Self.L, Self.C, Self.S, B2](self.core.with_builtin(builtin^))

    def with_check_fault(var self, fault: CheckFault) -> Self:
        """The same runner, its check of the staged release failed wherever `fault` says: the seam of the tests of a release that
        cannot be read for a moment."""
        self.core.fault = Optional[CheckFault](fault.copy())
        return self^

    def with_watch(var self, watch: Watch) -> Self:
        """The same runner, watching through `watch`: for a test whose hook holds the dead-man, made from that watch, before the
        runner exists."""
        self.core.watch = watch.copy()
        return self^

    def with_abort(var self, handle: AbortHandle) -> Self:
        """The same runner, its asks to abort read from `handle`: for a test whose hook asks, before the runner exists."""
        self.core.asked = handle.copy()
        return self^

    def watch(self) -> Watch:
        """What the dead-man watches: give it to `DeadMan`."""
        return self.core.watch.copy()

    def abort_handle(self) -> AbortHandle:
        """What `abort` asks through: a hook that sits inside the launcher asks with it, without holding the runner."""
        return self.core.asked.copy()

    def abort(self) raises RunError -> Optional[Record]:
        """Asks the runner to end the unfinished hooked update the record holds, at its next look: before it launches any step,
        and in the write that records how a step ended. It then launches nothing more (no `rollback`, no `cleanup`, no
        watcher) and closes the update `Finished{Halt}`, `aborted_by_operator`, through the record's durable write. The ask is
        made under the record lock, as a `force`'s flag is, so a write of the record either sees it or came before it, and it
        names the update's generation, so it never ends another update. The record as it stood; none, and nothing asked, when
        it is absent, finished, the journal of a force, or written by a newer daemon."""
        return self.core.asked.ask(self.core.store)

    def clear_halt(self) raises RunError -> Bool:
        """Clears a `halt`: the next order runs. False when the record holds no halt."""
        var loaded = self.core.load()
        if loaded.kind == Loaded.NEWER:
            raise RunError.record_newer(loaded.schema)
        if loaded.kind == Loaded.ABSENT:
            return False
        var rec = loaded.record.take()
        if not (rec.state.is_finished() and rec.state.verdict.kind == VerdictKind.HALT):
            return False
        rec.state = State.finished(Verdict.deferred(None), Optional[String](String(REASON_HALT_CLEARED)))
        self.core.save(rec)
        return True

    def last_result(self) raises RunError -> Optional[Finished]:
        """How the last update of this service ended, none when none has or one is under way."""
        var loaded = self.core.load()
        if loaded.kind == Loaded.NEWER:
            raise RunError.record_newer(loaded.schema)
        if loaded.kind == Loaded.CURRENT and loaded.record.value().state.is_finished():
            ref state = loaded.record.value().state
            return Optional[Finished](Finished(state.verdict.copy(), state.reason.copy()))
        return None

    def run(self, order: UpdateOrder) raises RunError -> Finished:
        """Runs the update to its verdict, or resumes the unfinished one the record holds.

        An order for a different update while one is unfinished is `RunError.BUSY`, except that a post-success watcher is
        stopped by a new order (3.2). A record that is finished starts the next generation: the verdict of a finished update
        is read with `last_result`."""
        return self.run_with(order, False)

    def run_until_watching(self, order: UpdateOrder) raises RunError -> Finished:
        """As `run`, but the post-success watcher is not run here: once the update has reached it (or at once, when the record
        is already in it) this returns `Succeeded { promotion_pending: true }` and leaves the record in the watcher, for a later
        `run` of the same order to watch. The daemon's start pass runs each unfinished update with it, so that a watcher, which
        may run for as long as the promotion ceiling, does not hold up the start (design section 6.5)."""
        return self.run_with(order, True)

    def run_with(self, order: UpdateOrder, handoff: Bool) raises RunError -> Finished:
        var staged = path_str(order.staged.dir())
        var previous = Optional[String]()
        if Bool(order.previous) and Bool(order.previous_version):
            previous = Optional[String](path_str(order.previous.value().dir()))
        elif Bool(order.previous) or Bool(order.previous_version):
            raise RunError.bad_order("the previous release or version alone")
        if not is_service_name(order.service):
            raise RunError.bad_order("the service name")
        if longest_step_unit(order.service) > MAX_UNIT_NAME:
            raise RunError.unit_name_too_long(order.service)
        if not _is_sha256_hex(order.artifact_digest):
            raise RunError.bad_order("the artifact digest")
        if order.min_updater_protocol and order.min_updater_protocol.value() > UPDATER_PROTOCOL:
            return Finished(Verdict.deferred(None), Optional[String](String(REASON_UPDATER_OLD)))
        try:
            self.core.store.check_private()
        except e:
            raise RunError.from_record(e)
        var after_force = False
        var generation = UInt64(1)
        var loaded = self.core.load()
        if loaded.kind == Loaded.NEWER:
            raise RunError.record_newer(loaded.schema)
        if loaded.kind == Loaded.CURRENT:
            var rec = loaded.record.take()
            # A verdict stands: the same order again (the same update, and the same try of it) is answered with it and runs
            # nothing, and a halt holds the service for every order until `clear_halt`. A `Deferred` is run again, because
            # the order comes back after its wait; so is an update the coordinator orders again with another try, a new order
            # of the same package.
            if rec.state.is_finished():
                var verdict = rec.state.verdict.copy()
                var ended = verdict.kind == VerdictKind.SUCCEEDED or verdict.kind == VerdictKind.FAILED
                var again = same_update(rec, order) and _same_try(rec.order_try, order.order_try)
                if verdict.kind == VerdictKind.HALT or (ended and again):
                    # The updater may have died between the verdict and the removal.
                    self.core.remove_params()
                    return Finished(verdict^, rec.state.reason.copy())
            var unfinished = not rec.state.is_finished()
            if unfinished and same_update(rec, order):
                return self.advance(order, rec^, handoff)
            if unfinished and not rec.progress.watching:
                raise RunError.busy(rec.service, rec.target_version)
            # A watcher that is stopped by a new order may have a `verify` still alive.
            if rec.state.kind == State.RUNNING:
                try:
                    self.core.launcher.stop(rec.unit(rec.step))
                except e:
                    raise RunError.from_launch(e)
            after_force = rec.after_force_next()
            generation = rec.generation + 1
        var fresh = self.begin(order, generation, after_force, staged, previous)
        return self.advance(order, fresh^, handoff)

    def begin(
        self, order: UpdateOrder, generation: UInt64, after_force: Bool, staged: String, previous: Optional[String]
    ) raises RunError -> Record:
        """Writes the params file and the first record of an update; `after_force` puts `updater.after_force` in the params
        file."""
        var params = order.declared_params.copy().with_promotion_ceiling_secs(order.bounds.promotion_ceiling_secs)
        params.insert(STAGED_RELEASE_KEY, Scalar.text(staged.copy()))
        params.insert(TARGET_VERSION_KEY, Scalar.text(order.target_version.copy()))
        params.insert(ARTIFACT_DIGEST_KEY, Scalar.text("sha256:" + order.artifact_digest))
        if previous:
            params.insert(PREVIOUS_RELEASE_KEY, Scalar.text(previous.value().copy()))
        if order.previous_version:
            params.insert(PREVIOUS_VERSION_KEY, Scalar.text(order.previous_version.value().copy()))
        if after_force:
            params.insert(AFTER_FORCE_KEY, Scalar.boolean(True))
        try:
            self.core.store.save_params(params.to_toml())
        except e:
            raise RunError.from_record(e)
        var previous_digest = Optional[String]()
        if order.previous:
            previous_digest = Optional[String](order.previous.value().digest())
        var rec = Record(
            SCHEMA,
            order.service,
            order.target_version,
            order.staged.digest(),
            order.artifact_digest,
            previous_digest^,
            generation,
            self.core.store.params_path(),
            Step.PREPARE,
            1,
            State.pending(),
            HookSel.NEW,
            Progress(),
        )
        rec.order_try = order.order_try
        rec.after_force_untold = after_force
        self.core.save(rec)
        return rec^

    def advance(self, order: UpdateOrder, var rec: Record, handoff: Bool) raises RunError -> Finished:
        while True:
            var finished = rec.state.is_finished()
            # A force flagged the update, or an abort asked to end it: it ends here, before anything else is launched.
            if not finished and self.core.interrupted(rec):
                continue
            # The watcher is left to a later run (`run_until_watching`).
            if handoff and Bool(rec.progress.watching) and not finished:
                return Finished(Verdict.succeeded(True), None)
            if rec.state.kind == State.FINISHED:
                self.core.remove_params()
                return Finished(rec.state.verdict.copy(), rec.state.reason.copy())
            elif rec.state.kind == State.RUNNING:
                # The updater died with the step's unit possibly alive: stop it by name and wait for it to end before the step
                # is started again (3.5).
                try:
                    self.core.launcher.stop(rec.unit(rec.step))
                except e:
                    raise RunError.from_launch(e)
                rec.attempt = bump(rec.attempt)
                rec.state = State.pending()
                self.core.write(rec)
            elif rec.state.kind == State.PENDING:
                self.start(order, rec)
            else:
                # Removed only once `rollback` is recorded done: a crash never reruns it after.
                var done = StepExit(_code(rec.state.code), rec.state.last_line.copy(), List[String]())
                var ended: StepExit
                try:
                    ended = remove_after(self.core.switch, order, rec.step, done^)
                except e:
                    raise RunError.switch(e.text)
                self.core.after(order, rec, ended.code, ended.last_line.copy())

    def start(self, order: UpdateOrder, mut rec: Record) raises RunError:
        """Checks the release, records the step as running, runs it, records how it ended."""
        var release = order.staged.copy()
        if rec.hook == HookSel.PREVIOUS and order.previous:
            release = order.previous.value().copy()
        var executable = String()
        var failure = Optional[ArtifactError]()
        var injected = Optional[IoError]()
        if self.core.fault:
            injected = self.core.fault.value().check(rec.step)
        if injected:
            failure = Optional[ArtifactError](ArtifactError.from_io(injected.value()))
        elif order.builtin_steps:
            # Built-in steps exec nothing: the tree is checked without a hook, and the executable passed on is empty.
            try:
                release.check_tree()
            except e:
                failure = Optional[ArtifactError](e.copy())
        else:
            try:
                executable = release.check(hook_of(order, rec.hook).binary)
            except e:
                failure = Optional[ArtifactError](e.copy())
        var ran = Ran.no_start()
        if not failure:
            var launched = self.launch(order, rec, executable)
            # A force flagged the update before its step was launched: it is closed.
            if not launched:
                return
            ran = launched.take()
        else:
            var kind = failure.value().kind
            if kind == ArtifactError.IO:
                # The tree could not be read (out of descriptors, an I/O error): that passes, and it says nothing about the
                # tree. Nothing runs, nothing is written: the step is still pending, and the next run checks again.
                raise RunError.unreadable(failure.value())
            if kind != ArtifactError.BAD_HOOK_PATH and kind != ArtifactError.HOOK_MISSING:
                # The tree is not what was verified: nothing from it runs.
                rec.state = State.finished(Verdict.halt(), Optional[String](String(REASON_ARTIFACT_CHANGED)))
                self.core.write(rec)
                return
            # The hook cannot be started: a failed step, and for `rollback` the one case to go to the previous release's hook
            # (3.3).
        if ran.kind == Ran.EXIT:
            # A failed or deferred step leaves its standard error; a success keeps the last.
            if not ran.exit.code or ran.exit.code.value() != 0:
                rec.progress.stderr_tail = ran.exit.stderr_tail.copy()
            rec.state = State.done(_code32(ran.exit.code), ran.exit.last_line.copy())
        else:
            var ended = Optional[StepExit]()
            try:
                ended = remove_unstarted(self.core.switch, order, rec.step)
            except e:
                raise RunError.switch(e.text)
            if ended:
                rec.state = State.done(_code32(ended.value().code), ended.value().last_line.copy())
            elif rec.step == Step.ROLLBACK and rec.hook == HookSel.NEW and Bool(order.previous):
                rec.hook = HookSel.PREVIOUS
                rec.state = State.pending()
            else:
                rec.state = State.done(None, None)
        self.core.write(rec)

    def launch(self, order: UpdateOrder, mut rec: Record, executable: String) raises RunError -> Optional[Ran]:
        """Launches the step `rec` is at. None, and nothing launched, when the write of the record as `running` found it flagged
        by a force: the record is closed instead."""
        # `current` and the links are switched before the step starts; a failed switch leaves it pending, and nothing of it
        # runs. A switch that ended the step gives its exit: nothing is recorded running or launched.
        var switched = self.core.switch_for(order, rec.step)
        if switched:
            return Optional[Ran](Ran.ended(switched.take()))
        var started = Stamp.now(self.core.clock)
        # Nothing is left of the bound (the verify window has passed): the step is not started, and ends as a failure. No step
        # is launched unbounded (`Bounds.bound`).
        var found = self.core.window.bound(order, rec)
        if not found:
            return Optional[Ran](Ran.ended(StepExit(None, None, List[String]())))
        var bound = found.value()
        var deadline_secs = started.mono_secs + bound.secs
        if deadline_secs < started.mono_secs:
            deadline_secs = ~UInt64(0)
        # Recorded `running` before the launch, so that a crash is resumed by stopping the unit by name.
        rec.state = State.running(started, deadline_secs, False)
        self.core.write(rec)
        # A force flagged the update, or an abort asked to end it: the write closed it.
        if rec.state.is_finished():
            return None
        var unit = rec.unit(rec.step)
        var artifact = Optional[String]()
        if rec.step == Step.PREPARE:
            artifact = Optional[String](order.staged.dir())
        self.core.watch.arm(unit, deadline_secs)
        var result = StepExit(None, None, List[String]())
        var failure = Optional[LaunchError]()
        if order.builtin_steps:
            result = self.core.builtin.run(rec.step, order, bound)
        else:
            var hook = hook_of(order, rec.hook)
            var call = StepCall(
                order.service,
                Invocation(rec.step, artifact^, Optional[String](rec.params.copy())),
                hook.args,
                executable,
                unit,
                bound,
            )
            try:
                result = self.core.launcher.run(call)
            except e:
                failure = Optional[LaunchError](e.copy())
        var stop_error = self.core.watch.disarm()
        # An aborted step's report is not read, whoever stopped it: the write of its end closes the update.
        if self.core.asked.aborting(rec.generation):
            return Optional[Ran](Ran.ended(StepExit(None, None, List[String]())))
        # A step the dead-man could not stop at its bound ran past it: what it reports is not read. It stays `running` in the
        # record, and the next run stops its unit by name first.
        if stop_error:
            raise RunError.unstopped(unit, stop_error.value())
        var reached = self.core.clock.mono_secs() >= deadline_secs
        if failure:
            if failure.value().kind == LaunchError.NO_START:
                return Optional[Ran](Ran.no_start())
            raise RunError.from_launch(failure.value())
        # A hook that ran to its own exit has read the params file: the step's end, written next, no longer carries
        # `updater.after_force` to the next update.
        if result.code:
            rec.after_force_untold = False
        return Optional[Ran](Ran.ended(ceiling_read(order.bounds.prepare_secs, rec.step, result^, reached)))


def step_runner[L: StepLauncher, C: StepClock](
    var launcher: L, var clock: C, store: RecordStore
) -> StepRunner[L, C, NoSwitch, NoBuiltin]:
    """A runner of the launcher and the clock with no switch and no built-in port: `StepRunner::new`."""
    return StepRunner[L, C, NoSwitch, NoBuiltin](launcher^, clock^, store, NoSwitch(), NoBuiltin())
