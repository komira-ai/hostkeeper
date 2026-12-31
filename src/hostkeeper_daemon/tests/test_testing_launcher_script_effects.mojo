# =============================================================================
# test_testing_launcher_script_effects.mojo -- the effects an additive run of the scripted launcher has on the world, where a test
# misuses them, and the stops that end a parked launch.
# =============================================================================
#
# The port of the closure of `during_additive` and of the parked launches of crates/hostkeeper-daemon/src/testing.rs, as far as
# the tests of the daemon do not reach them: the advance of the clock by a run with no bound, the replacement of a params file or
# of a file that is not there, and a parked launch that a stop of another unit does not end. The Rust closures take what the test
# gives them; the Mojo effect is data (`Effect`), so each misuse has the text this module raises, which the tests assert.
#
# Deviations from the Rust: the effect is the struct `Effect` with a `kind`, and a launch is parked by `park_run` on a gate the test
# has already released, so that no thread is needed to end it.
# Not ported: none.
# =============================================================================

from libc.path_calls import FileKind
from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Step
from hostkeeper_steps._sys import lstat, write_private
from hostkeeper_steps.launcher import AdditiveCall, Bound, Invocation, LaunchError, StepCall

from hostkeeper_daemon.signal import Gate
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_launcher_script import Effect, Hold, LauncherState, Stoppable, park_run, run_effect
from hostkeeper_daemon_health.testing_scratch import Scratch


def _call(params: String, bound: Bound) -> AdditiveCall:
    """An additive run of `web`'s `boot` step, with the params file `params`."""
    return AdditiveCall("web", "boot", List[String](), params, "/hook", "updater-web-boot-1", bound)


def _failed(effect: Effect, call: AdditiveCall) -> Optional[LaunchError]:
    """The error the effect raises for `call`, none when it runs."""
    try:
        run_effect(effect, call)
    except error:
        return Optional[LaunchError](error^)
    return None


# Proves an effect that advances the clock moves it past the bound of a run of its service, and refuses a run with no bound, naming
# it, without moving the clock. Catches an advance by a bound that is not there.
def test_an_effect_that_advances_the_clock_needs_a_bound_to_advance_by() raises:
    var clock = TestClock.frozen()
    var effect = Effect(Effect.ADVANCE)
    effect.service = String("web")
    effect.clock = Optional[TestClock](clock.copy())
    var start = Int(clock.mono_secs())
    var refused = _failed(effect, _call("/params", Bound.unbounded()))
    assert_true(Bool(refused), "a run with no bound is refused")
    assert_equal(String(refused.value()), "the launcher failed: an uninstall is bounded, got Unbounded")
    assert_equal(Int(clock.mono_secs()), start)
    assert_true(not Bool(_failed(effect, _call("/params", Bound.seconds(5)))), "a run with a bound moves the clock")
    assert_equal(Int(clock.mono_secs()), start + 6)


# Proves an effect that replaces the params file with a directory does so for a file that is there, and is refused naming why for
# one that is not. Catches a replacement that goes on when the file is missing.
def test_an_effect_that_replaces_the_params_file_is_refused_when_there_is_none() raises:
    var dir = Scratch.new("launcher-script-replace-params")
    var effect = Effect(Effect.REPLACE_PARAMS)
    var missing = dir.join("no-params")
    var refused = _failed(effect, _call(missing, Bound.unbounded()))
    assert_true(Bool(refused), "a params file that is not there is refused")
    assert_true(
        String(refused.value()).startswith("the launcher failed: the params file could not be replaced: "),
        String(refused.value()),
    )
    var there = dir.join("params")
    write_private(there, String("x").as_bytes())
    assert_true(not Bool(_failed(effect, _call(there, Bound.unbounded()))), "a params file that is there is replaced")
    var found = lstat(there)
    assert_true(Bool(found) and found.value().kind == FileKind.DIRECTORY, "a directory is in its place")
    _ = dir.path


# Proves an effect that swaps a file for a directory is refused naming the path when the file is not there, and swaps it when it is.
# Catches a swap that goes on when the file is missing.
def test_an_effect_that_swaps_a_file_for_a_directory_is_refused_when_there_is_none() raises:
    var dir = Scratch.new("launcher-script-swap-file")
    var missing = dir.join("no-file")
    var effect = Effect(Effect.SWAP_FILE_FOR_DIR)
    effect.path = missing.copy()
    var refused = _failed(effect, _call("/params", Bound.unbounded()))
    assert_true(Bool(refused), "a file that is not there is refused")
    assert_true(
        String(refused.value()).startswith("the launcher failed: " + missing + " could not be replaced: "),
        String(refused.value()),
    )
    var there = dir.join("file")
    write_private(there, String("x").as_bytes())
    effect.path = there.copy()
    assert_true(not Bool(_failed(effect, _call("/params", Bound.unbounded()))), "a file that is there is swapped")
    var found = lstat(there)
    assert_true(Bool(found) and found.value().kind == FileKind.DIRECTORY, "a directory is in its place")
    _ = dir.path


# Proves a launch parked for a stop of its unit, once let go, leaves the other launches waiting for a stop of theirs where they
# were: its own entry is gone and the other unit's is kept. Catches a parked launch that forgets every other parked launch.
def test_a_parked_launch_that_is_let_go_keeps_the_other_launches_waiting_for_a_stop() raises:
    var state = ArcPointer[LauncherState](LauncherState())
    state[].stoppable.append(Stoppable("updater-api-prepare-1", Gate()))
    var gate = Gate()
    gate.release()
    var call = StepCall(
        "web",
        Invocation(Step.PREPARE, Optional[String](), Optional[String]()),
        List[String](),
        "/hook",
        "updater-web-prepare-1",
        Bound.unbounded(),
    )
    park_run(state, call, Hold("web:prepare", gate.copy(), True))
    assert_equal(len(state[].stoppable), 1)
    assert_equal(state[].stoppable[0].unit, "updater-api-prepare-1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
