# =============================================================================
# test_testing_launcher_hooks.mojo -- the scripted launcher where a hook answers nothing or an additive step, and the stops a test
# makes fail for one service while others keep their scripts.
# =============================================================================
#
# The Rust has no test of its `ScriptedLauncher` (crates/hostkeeper-daemon/src/testing.rs) beyond testing.rs's
# a_stop_the_script_does_not_fail_works, which test_testing_doubles.mojo ports; these tests are written for the Mojo double's own
# paths: the hook that answers nothing (`NoHook`) leaves a step and an additive step to the script, a hook that answers an additive
# step gives its exit code and last line, and `allow_stops` and `fail_stops_times` keep the scripts of the services they do not name.
#
# Deviations: the hook of the additive test is a struct of this file (the Rust closure `answer_steps` is a `LauncherHook` here).
# Not ported: nothing; there is no Rust test to port.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step
from hostkeeper_steps.launcher import AdditiveCall, Bound, Invocation, StepCall, StepExit, ToolCall

from hostkeeper_daemon.testing_launcher import LauncherHook, NoHook, ScriptedLauncher, StepReply, ToolAnswer


# A hook that answers every additive step with `kind` and `text`, and nothing else.
struct _Says(LauncherHook, Copyable, Movable):
    var kind: Int
    var text: String

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    def on_tool(self, argv: List[String], mut ctx: ToolCall) -> Optional[ToolAnswer]:
        return None

    def on_step(self, call: StepCall) -> Optional[StepExit]:
        return None

    def on_additive(self, service: String, step: Step) -> Optional[StepReply]:
        return Optional[StepReply](StepReply(self.kind, self.text))


def _step_call(service: String, step: Step) -> StepCall:
    return StepCall(
        service,
        Invocation(step, None, None),
        List[String](),
        "/rel/hook",
        "updater-" + service + "-" + String(step.name()) + "-1",
        Bound.unbounded(),
    )


def _additive_call(service: String) -> AdditiveCall:
    return AdditiveCall(
        service,
        "uninstall",
        List[String](),
        "/no/such/params.toml",
        "/rel/hook",
        "updater-" + service + "-uninstall-1",
        Bound.unbounded(),
    )


def _stop_failed(launcher: ScriptedLauncher[NoHook], unit: String) -> Bool:
    try:
        launcher.stop(unit)
    except:
        return True
    return False


# Proves a hook that answers nothing leaves a step to the script: a step with a scripted code 3 exits 3, one with none exits 0, an
# additive step with a scripted code 4 and last line exits 4 with that line, and every run is noted. Catches a `NoHook` that answers
# for the script, or a launcher that does not fall back to the script when its hook is silent.
def test_a_hook_that_answers_nothing_leaves_every_run_to_the_script() raises:
    var launcher = ScriptedLauncher[NoHook].new(NoHook())
    launcher.exits("web", Step.CUTOVER, 3)
    launcher.additive_line("web", Step.UNINSTALL, 4, "scripted line")
    var plain = launcher.run(_step_call("web", Step.PREPARE))
    assert_true(plain.code == Optional[Int](0), String(plain))
    assert_false(Bool(plain.last_line))
    var scripted = launcher.run(_step_call("web", Step.CUTOVER))
    assert_true(scripted.code == Optional[Int](3), String(scripted))
    var additive = launcher.run_additive(_additive_call("web"))
    assert_true(additive.code == Optional[Int](4), String(additive))
    assert_true(additive.last_line == Optional[String]("scripted line"), String(additive))
    var after = launcher.run_additive(_additive_call("web"))
    assert_true(after.code == Optional[Int](0), String(after))
    assert_equal(len(launcher.runs()), 2)
    assert_equal(launcher.runs()[1], "web:cutover")
    assert_equal(len(launcher.additive_runs()), 2)
    assert_equal(launcher.additive_runs()[0], "web:uninstall")


# Proves a hook that answers an additive step wins over the script: its code and its last line are the step's, and an answer with
# an empty text leaves the step with no last line even when the script holds one. Catches an answer of a hook whose code or line is
# dropped, or an empty text taken as a last line.
def test_a_hook_that_answers_an_additive_step_gives_its_code_and_line() raises:
    var saying = ScriptedLauncher[_Says].new(_Says(7, "the hook said so"))
    saying.additive_line("web", Step.UNINSTALL, 1, "scripted line")
    var said = saying.run_additive(_additive_call("web"))
    assert_true(said.code == Optional[Int](7), String(said))
    assert_true(said.last_line == Optional[String]("the hook said so"), String(said))

    var silent = ScriptedLauncher[_Says].new(_Says(2, String()))
    silent.additive_line("web", Step.UNINSTALL, 1, "scripted line")
    var empty = silent.run_additive(_additive_call("web"))
    assert_true(empty.code == Optional[Int](2), String(empty))
    assert_false(Bool(empty.last_line), String(empty))


# Proves `allow_stops` of one service leaves the other services' stops as they were: with `web` and `api` failing always and `db`
# and `cache` failing once, allowing `web` makes only its stops work, `api` still fails, and `db` and `cache` each fail once and
# then work (the second `fail_stops_times` keeps the first's count). Catches an `allow_stops` or `fail_stops_times` that forgets the
# scripts of other services.
def test_allowing_one_services_stops_keeps_the_scripts_of_the_others() raises:
    var launcher = ScriptedLauncher[NoHook].new(NoHook())
    launcher.fail_stops("web")
    launcher.fail_stops("api")
    launcher.fail_stops_times("db", 1)
    launcher.fail_stops_times("cache", 1)
    assert_true(_stop_failed(launcher, "updater-web-prepare-1"))
    launcher.allow_stops("web")
    assert_false(_stop_failed(launcher, "updater-web-prepare-1"))
    assert_true(_stop_failed(launcher, "updater-api-prepare-1"))
    assert_true(_stop_failed(launcher, "updater-db-prepare-1"))
    assert_false(_stop_failed(launcher, "updater-db-prepare-1"))
    assert_true(_stop_failed(launcher, "updater-cache-prepare-1"))
    assert_false(_stop_failed(launcher, "updater-cache-prepare-1"))
    assert_equal(len(launcher.stops()), 7)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
