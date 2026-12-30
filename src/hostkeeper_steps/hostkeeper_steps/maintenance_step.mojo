# =============================================================================
# maintenance_step.mojo -- one `drain` or `resume` of one service, as a maintenance run runs it, and how its end is read.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/maintenance/step.rs (docs/design/maintenance-updates.md, sections 5.2 to 5.4).
# `run_maintenance_step` runs the step the service's manifest names in `[hook] drain` or `[hook] resume` through the launcher of the
# host as an additive step (`StepLauncher.run_additive`): `<executable> <hook_args...> <word> --params <params>`, in the unit the
# caller names, bounded by the call's `Bound`, and reads how it ended:
#   exit 0 -> SUCCEEDED; exit 75 -> DEFERRED; a drain bounded by a deadline that ended at or past it with no code or exit 1 (the
#   launcher's end of a step at its bound) -> DEFERRED; any other code, or no code (76, the halt, included) -> FAILED.
# A drain is unbounded unless the run names a deadline, and then it is bounded by exactly that deadline; a resume is bounded by
# `RESUME_BOUND_SECS` unless the caller gives another. Nothing here runs rollback or any other step; a `LaunchError` is answered as
# it is (the unit may still run: the caller stops it by name before it runs anything else for the service). What is kept of the
# hook's output is what the launcher keeps; a last line longer than `LAST_LINE_MAX` is not kept.
#
# Deviations from the Rust:
#   * `RESUME_BOUND_SECS` is a `UInt64` (Rust `NonZeroU64`); `default_bound` builds `Bound(False, RESUME_BOUND_SECS)`, which cannot fail;
#   * `MaintenanceCall` owns its strings (the package's calls do: Rust borrows them);
#   * the exit codes 0, 1 and 75 are komira's `Outcome.SUCCESS/FAILURE/DEFERRED.code()` (there are no `EXIT_*` constants);
#   * the launcher and the clock are type parameters (`StepLauncher`, `StepClock`), not `dyn`;
#   * `MaintenanceStep` keeps the Rust name although komira's `hostkeeper_hook.MaintenanceStep` exists: import that as `HookMaintenanceStep`;
#   * the standard error tail is always dropped (`stderr_tail` is empty), as in the Rust.
# =============================================================================

from hostkeeper_hook import Outcome as ExitOutcome
from hostkeeper_hook import Step

from hostkeeper_steps.capture import LAST_LINE_MAX
from hostkeeper_steps.clock import StepClock
from hostkeeper_steps.launcher import AdditiveCall, Bound, LaunchError, StepExit, StepLauncher

comptime RESUME_BOUND_SECS: UInt64 = 600
"""The bound of a `resume` when the caller gives none: ten minutes."""


struct MaintenanceStep(Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which of the two maintenance steps of a service's hook runs."""

    comptime DRAIN: Int = 0
    """Takes the service out of service; returns once it has no work."""
    comptime RESUME: Int = 1
    """Puts the service back in service."""
    var ordinal: Int

    def __init__(out self, ordinal: Int):
        self.ordinal = ordinal

    @staticmethod
    def drain() -> Self:
        return Self(Self.DRAIN)

    @staticmethod
    def resume() -> Self:
        return Self(Self.RESUME)

    def step(self) -> Step:
        """The step of the hook contract: `Step.DRAIN` or `Step.RESUME`."""
        if self.ordinal == Self.DRAIN:
            return Step.DRAIN
        return Step.RESUME

    def default_bound(self) -> Bound:
        """No bound for a drain, so that no work is cut, and `RESUME_BOUND_SECS` for a resume."""
        if self.ordinal == Self.DRAIN:
            return Bound.unbounded()
        return Bound(False, RESUME_BOUND_SECS)

    def __eq__(self, other: Self) -> Bool:
        return self.ordinal == other.ordinal

    def __ne__(self, other: Self) -> Bool:
        return self.ordinal != other.ordinal

    def write_to(self, mut writer: Some[Writer]):
        """`Drain` or `Resume` (the Rust Debug)."""
        if self.ordinal == Self.DRAIN:
            writer.write("Drain")
        else:
            writer.write("Resume")


struct MaintenanceCall(Copyable, Movable):
    """One run of a service's `drain` or `resume`."""

    var service: String
    """The service the step belongs to."""
    var step: MaintenanceStep
    """Which step runs."""
    var word: String
    """The word the step is run by: what the manifest names in `[hook] drain` or `[hook] resume`."""
    var hook_args: List[String]
    """The arguments of the manifest's hook command after its program, given before the word."""
    var params: String
    """The params file of the run."""
    var executable: String
    """The hook executable, a file of the installed release the caller checked just before."""
    var unit: String
    """The name of the step's unit."""
    var bound: Bound
    """`MaintenanceStep.default_bound` unless the run names another (a drain's deadline: `Bound.seconds` of exactly its seconds)."""

    def __init__(
        out self,
        service: String,
        step: MaintenanceStep,
        word: String,
        var hook_args: List[String],
        params: String,
        executable: String,
        unit: String,
        bound: Bound,
    ):
        self.service = service.copy()
        self.step = step
        self.word = word.copy()
        self.hook_args = hook_args^
        self.params = params.copy()
        self.executable = executable.copy()
        self.unit = unit.copy()
        self.bound = bound


struct MaintenanceOutcome(Equatable, ImplicitlyCopyable, Movable, Writable):
    """How a `drain` or a `resume` ended, as the maintenance run reads it."""

    comptime SUCCEEDED: Int = 0
    """Exit 0."""
    comptime DEFERRED: Int = 1
    """Exit 75, or a drain whose deadline passed: nothing irreversible happened."""
    comptime FAILED: Int = 2
    """Any other end."""
    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    @staticmethod
    def succeeded() -> Self:
        return Self(Self.SUCCEEDED)

    @staticmethod
    def deferred() -> Self:
        return Self(Self.DEFERRED)

    @staticmethod
    def failed() -> Self:
        return Self(Self.FAILED)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """`Succeeded`, `Deferred`, `Failed`."""
        if self.kind == Self.SUCCEEDED:
            writer.write("Succeeded")
        elif self.kind == Self.DEFERRED:
            writer.write("Deferred")
        else:
            writer.write("Failed")


struct MaintenanceExit(Copyable, Equatable, Movable, Writable):
    """How a `drain` or a `resume` ended."""

    var outcome: MaintenanceOutcome
    """The outcome the run reads."""
    var exit: StepExit
    """The exit the launcher reported, its last line dropped when longer than `LAST_LINE_MAX` and `stderr_tail` empty."""
    var deadline_passed: Bool
    """A drain bounded by a deadline ended with no code or exit 1 once at least that many seconds had passed on the clock."""

    def __init__(out self, outcome: MaintenanceOutcome, var exit: StepExit, deadline_passed: Bool):
        self.outcome = outcome
        self.exit = exit^
        self.deadline_passed = deadline_passed

    def __eq__(self, other: Self) -> Bool:
        return (
            self.outcome == other.outcome
            and self.exit == other.exit
            and self.deadline_passed == other.deadline_passed
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MaintenanceExit { outcome: ", self.outcome, ", exit: ", self.exit, ", deadline_passed: ", self.deadline_passed, " }"
        )


def run_maintenance_step[
    L: StepLauncher, C: StepClock
](launcher: L, clock: C, call: MaintenanceCall) raises LaunchError -> MaintenanceExit:
    """Runs one `drain` or `resume` through `launcher`, waits for it to end, reads `clock.mono_secs()` before and after
    (saturating at 0)."""
    var started = clock.mono_secs()
    var ran = launcher.run_additive(
        AdditiveCall(call.service, call.word, call.hook_args, call.params, call.executable, call.unit, call.bound)
    )
    var now = clock.mono_secs()
    var spent = now - started if now > started else UInt64(0)
    var last_line = Optional[String]()
    if ran.last_line and ran.last_line.value().byte_length() <= LAST_LINE_MAX:
        last_line = ran.last_line.copy()
    var exit = StepExit(ran.code.copy(), last_line^, List[String]())
    return _read_exit(call.step, call.bound, spent, exit^)


def _read_exit(step: MaintenanceStep, bound: Bound, spent: UInt64, var exit: StepExit) -> MaintenanceExit:
    """The outcome of a step that ran for `spent` seconds under `bound` and ended with `exit`."""
    var deadline_passed = False
    # Only the ends the launcher gives a step it ended at its bound: no code, or `systemd-run`'s 1. A halt (76) or another code
    # is the hook's own, and fails.
    if step == MaintenanceStep.drain() and not bound.is_unbounded:
        var at_bound = not exit.code or exit.code.value() == ExitOutcome.FAILURE.code()
        deadline_passed = at_bound and spent >= bound.secs
    var outcome = MaintenanceOutcome.failed()
    if exit.code and exit.code.value() == ExitOutcome.SUCCESS.code():
        outcome = MaintenanceOutcome.succeeded()
    elif exit.code and exit.code.value() == ExitOutcome.DEFERRED.code():
        outcome = MaintenanceOutcome.deferred()
    elif deadline_passed:
        outcome = MaintenanceOutcome.deferred()
    return MaintenanceExit(outcome, exit^, deadline_passed)
