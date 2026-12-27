# =============================================================================
# switch.mojo -- the ports the daemon gives the runner: its switch around the hook's steps and the code of the built-in steps.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/switch.rs. The runner calls them (`StepRunner.with_switch`, `with_builtin`); this
# module holds their types, and the two moves that follow a first install's `rollback`: the removal of its package after the
# hook ran (`remove_after`), and when the hook could not start (`remove_unstarted`).
#
# Deviations from the Rust:
#
#   * `Switch` and `Builtin` are traits (`SwitchPort`, `BuiltinPort`) where Rust has `Arc<dyn Fn>`; the runner is generic over
#     them, and `NoSwitch` and `NoBuiltin` are the runner with none (`NoSwitch` switches nothing; `NoBuiltin` ends every step
#     as a hook that exits 0 and prints nothing, `BUILTIN_EXIT`). A runner with `NoSwitch` calls it where Rust skips the call:
#     the moves are the same, as it never fails and never ends a step.
#   * `SwitchError` is one struct, a `kind` (`FAILED`, `ENDED`) with the text or the exit; `From<String>` is `failed`.
#   * `remove_after` and `remove_unstarted` raise `SwitchError` (its `FAILED` kind) where Rust has `Err(String)`.
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_hook import Outcome, Step, StepReport

from hostkeeper_steps.launcher import Bound, StepExit, builtin_exit
from hostkeeper_steps.order import REASON_NO_PREVIOUS_RELEASE, UpdateOrder


@fieldwise_init
struct Toward(Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which way the daemon switches a service around a step of the hook."""

    var _value: Int

    comptime TARGET = Toward(0)
    """To the target, immediately before `cutover`."""
    comptime BACK = Toward(1)
    """Back, immediately before `rollback`."""
    comptime CONFIRMED = Toward(2)
    """After a `cleanup` that succeeded, before the verdict is written: the daemon's switch does nothing here, as no installer
    places anything for it to commit. It is called again by a run that finds the `cleanup` done, so a switch that does
    something must be idempotent."""

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Target`, `Back` or `Confirmed`."""
        if self._value == 0:
            writer.write("Target")
        elif self._value == 1:
            writer.write("Back")
        else:
            writer.write("Confirmed")


struct SwitchError(Copyable, Equatable, Movable, Writable):
    """Why a switch did not return."""

    comptime FAILED: Int = 0
    """The switch could not be done: nothing of the step ran and it stays pending; the runner stops with `RunError.switch`."""
    comptime ENDED: Int = 1
    """The switch's installer half ran and failed: the step ends with `exit`, as if its hook had exited so, and the hook is not
    run. Not for `Toward.CONFIRMED`, where it is read as `FAILED` with this text."""
    var kind: Int
    """Which: `FAILED` or `ENDED`."""
    var text: String
    """`FAILED`: why."""
    var exit: StepExit
    """`ENDED`: the exit the step ends with."""

    def __init__(out self, kind: Int, text: String, ended: StepExit):
        self.kind = kind
        self.text = text.copy()
        self.exit = ended.copy()

    @staticmethod
    def failed(why: String) -> Self:
        """The switch could not be done, for the reason `why` (the Rust `From<String>`)."""
        return Self(Self.FAILED, why, StepExit(None, None, List[String]()))

    @staticmethod
    def ended(exit: StepExit) -> Self:
        """The switch ended the step with `exit`."""
        return Self(Self.ENDED, String(), exit)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text and self.exit == other.exit

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FAILED:
            writer.write(self.text)
            return
        var code = String("None")
        if self.exit.code:
            code = "Some(" + String(self.exit.code.value()) + ")"
        var line = String("None")
        if self.exit.last_line:
            line = "Some(" + debug_str(self.exit.last_line.value()) + ")"
        writer.write("the step ended in the switch: exit ", code, ", last line ", line)


trait SwitchPort(Copyable, Deinitable, Movable):
    """The daemon's switch of `current` and `previous` around the hook's steps: called with `TARGET` (a `Toward`) before each run of
    `cutover`, `Toward.BACK` before each run of `rollback` and `Toward.CONFIRMED` after a `cleanup` that succeeded, with the
    order. `SwitchError.failed` says why it could not switch: the step does not run (for `CONFIRMED`, the verdict is not
    written), and the runner stops with `RunError.switch`. `SwitchError.ended` is the step's own end: the hook is not run and
    the exit is read as the hook's. A switch must be idempotent: it is called again on resume."""

    def call(self, toward: Toward, order: UpdateOrder) raises SwitchError:
        ...


trait BuiltinPort(Copyable, Deinitable, Movable):
    """The code of a built-in step (`UpdateOrder.builtin_steps`): called with the step, the order and the step's bound instead
    of launching a command, and it gives the exit a hook would."""

    def run(self, step: Step, order: UpdateOrder, bound: Bound) -> StepExit:
        ...


struct NoSwitch(SwitchPort, Copyable, Movable):
    """The runner's switch when it has none: it switches nothing."""

    def __init__(out self):
        pass

    def call(self, toward: Toward, order: UpdateOrder) raises SwitchError:
        pass


struct NoBuiltin(BuiltinPort, Copyable, Movable):
    """The runner's built-in port when it has none: every step ends as a hook that exits 0 and prints nothing."""

    def __init__(out self):
        pass

    def run(self, step: Step, order: UpdateOrder, bound: Bound) -> StepExit:
        return builtin_exit()


def remove_after[S: SwitchPort](
    switch: S, order: UpdateOrder, step: Step, var ended: StepExit
) raises SwitchError -> StepExit:
    """The removal of a first install's package, after a run of `step` ended with `ended`. Only the hook's `rollback` of a first
    install is followed by it (any other step, and an update, pass through): the switch's `BACK`, made after the hook so that
    the hook ran while the package and its units were still on the host. It is made when the hook succeeded or declined the
    install (`no_previous_release`); a hook that failed or deferred leaves the package in place, for its retry or for whoever
    looks at the halt. A removal that ended the step (a package manager that stayed busy) gives its exit in place of the
    hook's; one that failed is raised, the step still pending and run again (the hook's `rollback` is idempotent, as is the
    removal)."""
    if step != Step.ROLLBACK or Bool(order.previous):
        return ended^
    var line = String()
    if ended.last_line:
        line = ended.last_line.value().copy()
    var report = StepReport.read(line)
    var declined = False
    if report.reason:
        declined = report.reason.value() == REASON_NO_PREVIOUS_RELEASE
    var outcome = Outcome.from_exit(ended.code)
    if not (outcome == Outcome.SUCCESS or (outcome == Outcome.FAILURE and declined)):
        return ended^
    try:
        switch.call(Toward.BACK, order)
    except e:
        if e.kind == SwitchError.ENDED:
            return e.exit.copy()
        raise e^
    return ended^


def remove_unstarted[S: SwitchPort](switch: S, order: UpdateOrder, step: Step) raises SwitchError -> Optional[StepExit]:
    """The removal of a first install's package when the hook's `rollback` could not be started: there is nothing to stop, so
    the switch's `BACK` is made at once. The exit a removal that ended the step gave; none when it was made, or when this is
    not a first install's `rollback`. A failed removal is raised, the step still pending."""
    if step != Step.ROLLBACK or Bool(order.previous):
        return None
    try:
        switch.call(Toward.BACK, order)
    except e:
        if e.kind == SwitchError.ENDED:
            return Optional[StepExit](e.exit.copy())
        raise e^
    return None
