# =============================================================================
# test_launcher.mojo -- the port a step is run through, and the values it takes
# and gives.
# =============================================================================
#
# New in the Mojo port: the Rust crate has no test file of the launcher's types;
# its tests meet them through the runner, the fake launcher and the systemd
# launcher (`systemd*.rs`, `spawn.rs`, `tool_run.rs`, which are not ported in this
# step). Held here: the texts of the launcher's defaults (`run_additive` and
# `run_tool` of the Rust trait), the equality of a step's and a tool's end, the
# bound of a step, and the texts of a launch error.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.launcher import (
    AdditiveCall,
    Bound,
    Invocation,
    LaunchError,
    StepCall,
    StepExit,
    StepLauncher,
    ToolCall,
    ToolEnv,
    ToolExit,
    ToolNetwork,
    builtin_exit,
    no_additive,
    no_tool,
)


struct _Plain(StepLauncher, Copyable, Movable):
    """A launcher that runs steps and stops units and keeps the defaults for the rest."""

    def __init__(out self):
        pass

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        return builtin_exit()

    def stop(self, unit: String) raises LaunchError:
        pass

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        raise no_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        raise no_tool(call)


def _step_call() raises -> StepCall:
    return StepCall("web", Invocation(Step.PREPARE, Optional[String]("/rel"), Optional[String]("/p.toml")), List[String](), "/rel/hook", "updater-web-prepare-1", Bound.seconds(60))


def _pair(a: UInt8, b: UInt8) -> List[UInt8]:
    var out: List[UInt8] = [a, b]
    return out^


def _additive() raises -> AdditiveCall:
    return AdditiveCall("web", "drain", ["update-hook"], "/state/web/params.toml", "/rel/hook", "updater-web-drain-1", Bound.unbounded())


def _tool() -> ToolCall:
    return ToolCall(
        "web",
        "updater-web-install-1",
        "/usr/bin/dpkg",
        ["-i", "/rel/web.deb"],
        600,
        ToolNetwork.OFFLINE,
        None,
        None,
        List[ToolEnv](),
    )


# Proves a bound is a number of seconds of at least one, or none: zero seconds is
# refused as the Rust `NonZeroU64` has no zero, two bounds are equal when they are
# the same seconds or both none, and a bound writes as Rust's `Debug` does.
# Catches a bound of no time, and an unbounded step that equals a bounded one.
def test_a_bound_is_one_second_or_more_or_none() raises:
    var five = Bound.seconds(5)
    assert_false(five.is_unbounded)
    assert_equal(five.secs, UInt64(5))
    assert_true(five == Bound.seconds(5))
    assert_true(five != Bound.seconds(6))
    assert_true(five != Bound.unbounded())
    assert_true(Bound.unbounded() == Bound.unbounded())
    assert_true(Bound.unbounded().is_unbounded)
    assert_equal(String(five), "Secs(5)")
    assert_equal(String(Bound.unbounded()), "Unbounded")
    var refused = String()
    try:
        _ = Bound.seconds(0)
    except e:
        refused = String(e)
    assert_equal(refused, "a bound of at least one second")


# Proves how a step ended is compared as a whole: the code, the last line and the
# lines of standard error each count, none against some counts, and the built-in
# exit is exit 0 with nothing written. Catches an equality that ignores a part of
# the end of a step.
def test_the_end_of_a_step_is_equal_when_every_part_is() raises:
    var tail: List[String] = ["why"]
    var base = StepExit(Optional[Int](1), Optional[String]("line"), tail.copy())
    assert_true(base == StepExit(Optional[Int](1), Optional[String]("line"), tail.copy()))
    assert_true(base != StepExit(Optional[Int](2), Optional[String]("line"), tail.copy()))
    assert_true(base != StepExit(None, Optional[String]("line"), tail.copy()))
    assert_true(base != StepExit(Optional[Int](1), Optional[String]("other"), tail.copy()))
    assert_true(base != StepExit(Optional[Int](1), None, tail.copy()))
    assert_true(base != StepExit(Optional[Int](1), Optional[String]("line"), List[String]()))
    var other_tail: List[String] = ["else"]
    assert_true(base != StepExit(Optional[Int](1), Optional[String]("line"), other_tail^))
    var longer: List[String] = ["why", "more"]
    assert_true(base != StepExit(Optional[Int](1), Optional[String]("line"), longer^))
    assert_true(StepExit(None, None, List[String]()) == StepExit(None, None, List[String]()))
    assert_true(builtin_exit() == StepExit(Optional[Int](0), None, List[String]()))
    assert_equal(
        String(base),
        'StepExit { code: Some(1), last_line: Some("line"), stderr_tail: ["why"] }',
    )
    assert_equal(
        String(StepExit(None, None, List[String]())),
        "StepExit { code: None, last_line: None, stderr_tail: [] }",
    )
    var two: List[String] = ["a", "b"]
    assert_equal(
        String(StepExit(Optional[Int](75), None, two^)),
        'StepExit { code: Some(75), last_line: None, stderr_tail: ["a", "b"] }',
    )


# Proves how a tool ended is compared as a whole: the code, both streams and the
# cut each count. Catches an equality that ignores a stream or the cut.
def test_the_end_of_a_tool_is_equal_when_every_part_is() raises:
    var out: List[UInt8] = [UInt8(1), UInt8(2)]
    var err: List[UInt8] = [UInt8(3)]
    var base = ToolExit(Optional[Int](0), out.copy(), err.copy(), False)
    assert_true(base == ToolExit(Optional[Int](0), out.copy(), err.copy(), False))
    assert_true(base != ToolExit(Optional[Int](1), out.copy(), err.copy(), False))
    assert_true(base != ToolExit(None, out.copy(), err.copy(), False))
    assert_true(base != ToolExit(Optional[Int](0), err.copy(), err.copy(), False))
    assert_true(base != ToolExit(Optional[Int](0), _pair(1, 9), err.copy(), False))
    assert_true(base != ToolExit(Optional[Int](0), out.copy(), out.copy(), False))
    assert_true(base != ToolExit(Optional[Int](0), out.copy(), err.copy(), True))
    assert_equal(String(base), "ToolExit { code: Some(0), stdout: 2 bytes, stderr: 1 bytes, cut: False }")
    assert_equal(
        String(ToolExit(None, List[UInt8](), List[UInt8](), True)),
        "ToolExit { code: None, stdout: 0 bytes, stderr: 0 bytes, cut: True }",
    )


# Proves a launch error writes the Rust texts: the hook did not start, the launcher
# failed, and an `io::Error` as itself (the Rust `transparent`); two errors are equal
# when they are the same kind with the same text. Catches a changed message and an
# `io::Error` that is wrapped in words.
def test_a_launch_error_writes_the_rust_text() raises:
    assert_equal(String(LaunchError.no_start("no such file")), "the hook did not start: no such file")
    assert_equal(String(LaunchError.launcher("the updater died")), "the launcher failed: the updater died")
    var io = LaunchError.from_io(IoError.os(2))
    assert_equal(String(io), "No such file or directory (os error 2)")
    assert_equal(io.kind, LaunchError.IO)
    assert_equal(LaunchError.no_start("x").kind, LaunchError.NO_START)
    assert_equal(LaunchError.launcher("x").kind, LaunchError.LAUNCHER)
    assert_true(LaunchError.no_start("x") == LaunchError.no_start("x"))
    assert_true(LaunchError.no_start("x") != LaunchError.launcher("x"))
    assert_true(LaunchError.no_start("x") != LaunchError.no_start("y"))


# Proves the defaults of a launcher that runs no additive step and no tool: nothing
# starts, the error is `NoStart` and names the step and the service, or the program
# and the service, in the Rust words, through the trait as well as the function.
# Catches a default that runs something, or names the wrong thing.
def test_a_launcher_that_runs_no_additive_step_and_no_tool_says_so() raises:
    assert_equal(
        String(no_additive(_additive())),
        "the hook did not start: this launcher runs no additive step, so `drain` of web did not start",
    )
    assert_equal(
        String(no_tool(_tool())),
        "the hook did not start: this launcher runs no tool, so /usr/bin/dpkg for web did not start",
    )
    var launcher = _Plain()
    var step = String()
    try:
        _ = launcher.run_additive(_additive())
    except e:
        step = String(e)
    assert_equal(step, "the hook did not start: this launcher runs no additive step, so `drain` of web did not start")
    var tool = String()
    try:
        _ = launcher.run_tool(_tool())
    except e:
        tool = String(e)
    assert_equal(tool, "the hook did not start: this launcher runs no tool, so /usr/bin/dpkg for web did not start")
    launcher.stop("updater-web-drain-1")
    assert_true(launcher.copy().run(_step_call()) == builtin_exit())


# Proves an invocation is compared and written by its step, its artifact and its
# params file, and a tool's network and environment compare by their values. Catches
# an invocation equal to another that differs in an argument.
def test_an_invocation_and_a_tool_compare_by_their_parts() raises:
    var base = Invocation(Step.PREPARE, Optional[String]("/rel"), Optional[String]("/p.toml"))
    assert_true(base == Invocation(Step.PREPARE, Optional[String]("/rel"), Optional[String]("/p.toml")))
    assert_true(base != Invocation(Step.CUTOVER, Optional[String]("/rel"), Optional[String]("/p.toml")))
    assert_true(base != Invocation(Step.PREPARE, None, Optional[String]("/p.toml")))
    assert_true(base != Invocation(Step.PREPARE, Optional[String]("/rel"), None))
    assert_true(Invocation(Step.VERIFY, None, None) == Invocation(Step.VERIFY, None, None))
    assert_equal(String(base), 'Invocation { step: prepare, artifact: Some("/rel"), params: Some("/p.toml") }')
    assert_equal(String(Invocation(Step.VERIFY, None, None)), "Invocation { step: verify, artifact: None, params: None }")
    assert_true(ToolNetwork.OFFLINE == ToolNetwork.OFFLINE)
    assert_true(ToolNetwork.OFFLINE != ToolNetwork.FETCH)
    assert_equal(String(ToolNetwork.OFFLINE), "Offline")
    assert_equal(String(ToolNetwork.FETCH), "Fetch")
    assert_true(ToolEnv("LANG", "C") == ToolEnv("LANG", "C"))
    assert_true(ToolEnv("LANG", "C") != ToolEnv("LANG", "en"))
    assert_true(ToolEnv("LANG", "C") != ToolEnv("LC_ALL", "C"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
