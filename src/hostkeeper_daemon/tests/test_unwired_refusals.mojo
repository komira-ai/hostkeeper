# =============================================================================
# test_unwired_refusals.mojo -- the launcher and service manager that run nothing: each call is refused with the text `UNWIRED`,
# or, for the two steps the Rust leaves to the trait's defaults, the default's text naming the step or the program.
# =============================================================================
#
# The port of `Unwired` and `UNWIRED` of crates/hostkeeper-daemon/src/cli.rs (lines 965 to 1006). The Rust has no test of it: the
# tests that use it as a launcher (a start with no step launcher) are ported in test_startup.mojo and reach `run`, `stop` and the
# tool run; these tests assert what each method of it answers, one by one, with the text by exact equality.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Step
from hostkeeper_placed.unit_control import UnitControl, UnitControlError
from hostkeeper_steps.launcher import (
    AdditiveCall,
    Bound,
    Invocation,
    LaunchError,
    StepCall,
    StepLauncher,
    ToolCall,
    ToolEnv,
    ToolNetwork,
)

from hostkeeper_daemon.unwired import UNWIRED, Unwired


def _step_call() -> StepCall:
    return StepCall(
        "web",
        Invocation(Step.PREPARE, Optional[String](), Optional[String]()),
        List[String](),
        "/no/such/hook",
        "updater-web-prepare-1",
        Bound.unbounded(),
    )


def _additive_call() -> AdditiveCall:
    return AdditiveCall(
        "web",
        "uninstall",
        List[String](),
        "/no/such/params",
        "/no/such/hook",
        "updater-web-uninstall-1",
        Bound.unbounded(),
    )


def _tool_call() -> ToolCall:
    return ToolCall(
        "web",
        "updater-web-tool-1",
        "/usr/bin/no-such-tool",
        List[String](),
        UInt64(5),
        ToolNetwork.OFFLINE,
        Optional[List[String]](),
        Optional[String](),
        List[ToolEnv](),
    )


# Proves the launcher refuses a step it was asked to run, and a unit it was asked to stop, with `UNWIRED`: the first does not start
# the hook (`NO_START`), the second is a failure of the launcher (`LAUNCHER`). Catches a launcher that runs, or one that answers a
# stop with success.
def test_a_step_and_a_stop_are_refused_with_the_text() raises:
    var unwired = Unwired()
    var started = Optional[LaunchError]()
    try:
        _ = unwired.run(_step_call())
    except e:
        started = Optional[LaunchError](e.copy())
    assert_true(Bool(started), "the step was run")
    assert_equal(started.value().kind, LaunchError.NO_START)
    assert_equal(started.value().message, String(UNWIRED))

    var stopped = Optional[LaunchError]()
    try:
        unwired.stop("updater-web-prepare-1")
    except e:
        stopped = Optional[LaunchError](e.copy())
    assert_true(Bool(stopped), "the unit was stopped")
    assert_equal(stopped.value().kind, LaunchError.LAUNCHER)
    assert_equal(stopped.value().message, String(UNWIRED))


# Proves an additive step and a tool are not run either, and that the refusal is the trait's default (`no_additive`, `no_tool`),
# which names the step and the service, or the program and the service. Catches an additive step or a tool that runs, and a refusal
# that does not say which step or program it was.
def test_an_additive_step_and_a_tool_are_refused_naming_them() raises:
    var unwired = Unwired()
    var additive = Optional[LaunchError]()
    try:
        _ = unwired.run_additive(_additive_call())
    except e:
        additive = Optional[LaunchError](e.copy())
    assert_true(Bool(additive), "the additive step was run")
    assert_equal(additive.value().kind, LaunchError.NO_START)
    assert_equal(
        additive.value().message,
        "this launcher runs no additive step, so `uninstall` of web did not start",
    )

    var tool = Optional[LaunchError]()
    try:
        _ = unwired.run_tool(_tool_call())
    except e:
        tool = Optional[LaunchError](e.copy())
    assert_true(Bool(tool), "the tool was run")
    assert_equal(tool.value().kind, LaunchError.NO_START)
    assert_equal(
        tool.value().message,
        "this launcher runs no tool, so /usr/bin/no-such-tool for web did not start",
    )


def _refused[U: UnitControl](units: U, call: String) raises -> UnitControlError:
    """The refusal of the call `call` (`daemon-reload`, `stop`, `start` or `is-active`, of the unit `web.service`)."""
    try:
        if call == "daemon-reload":
            units.daemon_reload()
        elif call == "stop":
            units.stop_unit("web.service")
        elif call == "start":
            units.start_unit("web.service")
        else:
            _ = units.is_active("web.service")
    except e:
        return e.copy()
    raise Error(call + " was not refused")


# Proves each call of the service manager is refused with `UNWIRED`, and names the call it refused (the action of the error):
# `daemon-reload`, `stop web.service`, `start web.service`, `is-active web.service`. Catches a manager that reports a unit as
# stopped, started or active though it does nothing.
def test_every_call_of_the_service_manager_is_refused_naming_the_call() raises:
    var units = Unwired()
    var calls: List[String] = ["daemon-reload", "stop", "start", "is-active"]
    var actions: List[String] = ["daemon-reload", "stop web.service", "start web.service", "is-active web.service"]
    for i in range(len(calls)):
        var refused = _refused(units, calls[i])
        assert_equal(refused.action, actions[i])
        assert_equal(refused.why, String(UNWIRED))
        assert_equal(String(refused), actions[i] + " failed: " + String(UNWIRED))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
