# =============================================================================
# unwired.mojo -- a step launcher and a service manager that run nothing: each refuses.
# =============================================================================
#
# The port of `Unwired` and `UNWIRED` of crates/hostkeeper-daemon/src/cli.rs (lines 965 to 1006). No platform's adapters use it;
# the tests use it as a launcher that refuses every step.
#
# Deviations from the Rust:
#   * `run_additive` and `run_tool` are the Rust trait's defaults (`hostkeeper_steps.launcher.no_additive` and `no_tool`: they
#     start nothing and name the step or the program), which `Unwired` does not override in Rust either.
# =============================================================================

from hostkeeper_placed.unit_control import UnitControl, UnitControlError
from hostkeeper_steps.launcher import (
    AdditiveCall,
    LaunchError,
    StepCall,
    StepExit,
    StepLauncher,
    ToolCall,
    ToolExit,
    no_additive,
    no_tool,
)

comptime UNWIRED = "this build of hostkeeper has no step launcher or service manager"
"""What `Unwired` answers."""


struct Unwired(StepLauncher, UnitControl, Copyable, Movable):
    """A service manager and a step launcher that run nothing: each refuses."""

    def __init__(out self):
        pass

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        """Refuses to start the step."""
        raise LaunchError.no_start(String(UNWIRED))

    def stop(self, unit: String) raises LaunchError:
        """Refuses to stop the unit."""
        raise LaunchError.launcher(String(UNWIRED))

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        """Starts nothing and names the step (the trait's default)."""
        raise no_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        """Starts nothing and names the program (the trait's default)."""
        raise no_tool(call)

    def daemon_reload(self) raises UnitControlError:
        """Refuses `daemon-reload`."""
        raise UnitControlError(String("daemon-reload"), String(UNWIRED))

    def stop_unit(self, unit: String) raises UnitControlError:
        """Refuses `stop {unit}`."""
        raise UnitControlError("stop " + unit, String(UNWIRED))

    def start_unit(self, unit: String) raises UnitControlError:
        """Refuses `start {unit}`."""
        raise UnitControlError("start " + unit, String(UNWIRED))

    def is_active(self, unit: String) raises UnitControlError -> Bool:
        """Refuses `is-active {unit}`."""
        raise UnitControlError("is-active " + unit, String(UNWIRED))
