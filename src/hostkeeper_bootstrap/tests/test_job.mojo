# =============================================================================
# test_job.mojo -- the check of the daemon's launchd job on a Mac that has hostkeeper: a job that is not loaded is enabled and loaded,
# and every failure of `launchctl` is an error of the attempt that the retry loop handles.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/tests/bootstrap/job.rs (all nine tests, under the same names). A loaded job being left alone is
# proved in test_run.mojo. The scripted `launchctl` is `FakeTools`; the pauses are `Pauses`, which return at once.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_bootstrap.run import Outcome, Paths, RunError
from hostkeeper_bootstrap.testing import Answer, World, bytes_of, exists, paths_in, write_mode
from hostkeeper_install.tools import Tool, ToolOutput
from hostkeeper_launchd.launchctl import EXIT_NOT_LOADED, NOT_LOADED_TEXT
from hostkeeper_steps._sys import join, unlink
from hostkeeper_steps.fakes import scratch

comptime JOB = "system/dev.hostkeeper.hostkeeper"


def _words(args: String) -> List[String]:
    var out = List[String]()
    for word in args.split(" "):
        out.append(String(word))
    return out^


def _print_call() -> List[String]:
    return _words("print " + JOB)


def _enable_call() -> List[String]:
    return _words("enable " + JOB)


def _bootstrap_call(paths: Paths) -> List[String]:
    var out = List[String]()
    out.append("bootstrap")
    out.append("system")
    out.append(paths.daemon_plist.copy())
    return out^


def _installed_mac(name: String, settings: String) raises -> Paths:
    """A Mac that has hostkeeper's binary and the marker of a finished install."""
    var dir = scratch(test_tmpdir(), "bootstrap_job_" + name)
    var paths = paths_in(dir, settings)
    write_mode(paths.binary, "x", 0o755)
    write_mode(join(paths.staging_dir, "installed"), "", 0o600)
    return paths^


def _not_loaded() -> Answer:
    """What `launchctl print` ends with for a job launchd does not hold."""
    return Answer.exits(EXIT_NOT_LOADED, NOT_LOADED_TEXT + ": system/dev.hostkeeper.hostkeeper")


def _answers(first: Answer) -> List[Answer]:
    var out = List[Answer]()
    out.append(first.copy())
    return out^


def _same(got: List[List[String]], want: List[List[String]]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True


def _calls(a: List[String], b: List[String], c: List[String]) -> List[List[String]]:
    var out = List[List[String]]()
    out.append(a.copy())
    out.append(b.copy())
    out.append(c.copy())
    return out^


def _no_wait() -> String:
    return "[bounds]\nwait_secs = 0\n"


# Proves a Mac that has hostkeeper whose job launchd does not hold (exit 113) gets the job enabled and then loaded from the daemon's plist, in
# that order, runs no other tool, fetches nothing, writes nothing and ends with the outcome that says so. Catches a bootstrap that reports
# "nothing to do" for an installed Mac whose job is not loaded.
def test_an_installed_mac_whose_job_is_not_loaded_has_it_enabled_and_loaded() raises:
    var paths = _installed_mac("not_loaded", "")
    var world = World()
    world.tools.print_answers(_answers(_not_loaded()))
    var outcome = world.run(paths)
    assert_true(outcome.kind == Outcome.LOADED)
    assert_true(_same(world.tools.launchctl_calls(), _calls(_print_call(), _enable_call(), _bootstrap_call(paths))))
    var ran = world.tools.ran()
    assert_equal(len(ran), 3)
    for tool in ran:
        assert_true(tool == Tool.LAUNCHCTL)
    assert_equal(len(world.repo.asked()), 0)
    assert_false(exists(paths.config_dir))
    assert_equal(len(world.pauses.secs()), 0)
    assert_equal(String(outcome), "hostkeeper is installed and its job was not loaded: enabled and loaded it")
    assert_equal(world.log.lines()[0], "dev.hostkeeper.hostkeeper is not loaded; enabling and loading it")


# Proves the other readings of "not loaded": exit code 1 with the text `launchctl` writes for a label the domain does not hold, on standard
# error or on standard output, is not loaded too. Catches a job that is not loaded being taken as loaded for its exit code.
def test_a_print_that_says_the_service_is_not_found_is_not_loaded() raises:
    var on_stderr = Answer.exits(1, "Bad request.\n" + NOT_LOADED_TEXT + " in domain for system")
    var on_stdout = Answer.ok(ToolOutput(Optional[Int](1), bytes_of(String(NOT_LOADED_TEXT) + "\n"), List[UInt8]()))
    var answers = List[Answer]()
    answers.append(on_stderr^)
    answers.append(on_stdout^)
    for n in range(2):
        var paths = _installed_mac("text_" + String(n), "")
        var world = World()
        world.tools.print_answers(_answers(answers[n]))
        assert_true(world.run(paths).kind == Outcome.LOADED)
        assert_true(_same(world.tools.launchctl_calls(), _calls(_print_call(), _enable_call(), _bootstrap_call(paths))))


# Proves a host certificate alone (no binary, no marker) is checked the same way: a Mac that enrolled before and has no job loaded gets the
# job enabled and loaded. Catches a Mac with a certificate being left with no daemon running.
def test_a_mac_with_a_host_certificate_and_no_job_has_the_job_loaded() raises:
    var dir = scratch(test_tmpdir(), "bootstrap_job_pki")
    var paths = paths_in(dir, "")
    write_mode(paths.pki_current, "x", 0o755)
    var world = World()
    world.tools.print_answers(_answers(_not_loaded()))
    assert_true(world.run(paths).kind == Outcome.LOADED)
    assert_true(_same(world.tools.launchctl_calls(), _calls(_print_call(), _enable_call(), _bootstrap_call(paths))))


# Proves a Mac whose settings are gone still has its job checked and loaded (the check needs no farm values; the default bounds apply).
# Catches the job check waiting on settings it does not use.
def test_the_job_is_checked_and_loaded_without_settings() raises:
    var paths = _installed_mac("no_settings", "")
    unlink(paths.sources.fallback)
    var world = World()
    world.tools.print_answers(_answers(_not_loaded()))
    assert_true(world.run(paths).kind == Outcome.LOADED)
    assert_equal(len(world.tools.launchctl_calls()), 3)


# Proves a bootstrap that fails is not an error when a second `print` shows the job loaded (launchd loaded it meanwhile): the run ends with
# success after print, enable, bootstrap and a second print, and does not pause or retry. Catches a race with launchd's own load reported as a
# failure.
def test_a_failed_bootstrap_of_a_job_that_is_loaded_by_then_is_success() raises:
    var paths = _installed_mac("raced", "")
    var world = World()
    var prints = List[Answer]()
    prints.append(_not_loaded())
    prints.append(Answer.ok(ToolOutput.success(String())))
    world.tools.print_answers(prints^)
    world.tools.set_bootstrap(Answer.exits(5, "Bootstrap failed: 5: Input/output error"))
    assert_true(world.run(paths).kind == Outcome.LOADED)
    var calls = world.tools.launchctl_calls()
    assert_equal(len(calls), 4)
    assert_equal(calls[0], _print_call())
    assert_equal(calls[1], _enable_call())
    assert_equal(calls[2], _bootstrap_call(paths))
    assert_equal(calls[3], _print_call())
    assert_equal(len(world.pauses.secs()), 0)


# Proves a bootstrap that fails with the job still not loaded is an error of the attempt that names launchctl and what it said, and is retried
# after a pause: with a wait of 60 seconds in 30-second pauses there are three attempts, each print, enable, bootstrap, print, and the run
# gives up with the last error. Catches a failed load that is not retried, or retried without bound.
def test_a_failed_bootstrap_of_a_job_that_is_still_not_loaded_is_retried_then_gives_up() raises:
    var paths = _installed_mac("still_not", "[bounds]\nwait_secs = 60\nretry_secs = 30\n")
    var world = World()
    var prints = List[Answer]()
    for _ in range(6):
        prints.append(_not_loaded())
    world.tools.print_answers(prints^)
    world.tools.set_bootstrap(Answer.exits(5, "Bootstrap failed: 5: Input/output error\n"))
    var gave_up = world.gave_up(paths)
    assert_equal(gave_up.attempts, 3)
    var pauses = world.pauses.secs()
    assert_equal(len(pauses), 2)
    assert_equal(pauses[0], UInt64(30))
    assert_equal(pauses[1], UInt64(30))
    assert_equal(
        String(gave_up),
        "gave up after 3 attempt(s); the last failed: launchctl bootstrap exited Some(5): Bootstrap failed: 5: Input/output error",
    )
    assert_equal(gave_up.last.kind, RunError.LAUNCHCTL)
    assert_equal(gave_up.last.verb, "bootstrap")
    assert_equal(len(world.tools.launchctl_calls()), 12)


# Proves an `enable` that exits non-zero is an error of the attempt, and no bootstrap is run. Catches a bootstrap of a job that is still
# marked disabled.
def test_a_failed_enable_is_an_error_and_no_bootstrap_runs() raises:
    var paths = _installed_mac("enable_fails", _no_wait())
    var world = World()
    world.tools.print_answers(_answers(_not_loaded()))
    world.tools.set_enable(Answer.exits(1, "enable: not permitted\n"))
    var gave_up = world.gave_up(paths)
    assert_equal(
        String(gave_up),
        "gave up after 1 attempt(s); the last failed: launchctl enable exited Some(1): enable: not permitted",
    )
    var calls = world.tools.launchctl_calls()
    assert_equal(len(calls), 2)
    assert_equal(calls[0], _print_call())
    assert_equal(calls[1], _enable_call())


# Proves a `print` that ends with a code that is neither 0 nor the not-loaded reading (or with a signal, no code) is an error of the attempt,
# and nothing is enabled or loaded. Catches an unreadable answer being taken as "not loaded" and acted on.
def test_a_print_that_fails_in_another_way_is_an_error_and_nothing_is_changed() raises:
    var answers = List[Answer]()
    var shown = List[String]()
    answers.append(Answer.exits(64, "Usage: launchctl print\n"))
    shown.append("Some(64): Usage: launchctl print")
    answers.append(Answer.ok(ToolOutput(Optional[Int](), List[UInt8](), bytes_of("killed\n"))))
    shown.append("None: killed")
    for n in range(2):
        var paths = _installed_mac("print_fails_" + String(n), _no_wait())
        var world = World()
        world.tools.print_answers(_answers(answers[n]))
        var gave_up = world.gave_up(paths)
        assert_equal(
            String(gave_up),
            "gave up after 1 attempt(s); the last failed: launchctl print exited " + shown[n],
        )
        var calls = world.tools.launchctl_calls()
        assert_equal(len(calls), 1)
        assert_equal(calls[0], _print_call())


# Proves a `launchctl` that cannot be started is an error that names launchctl, not pkgutil, whichever command it is: the first `print`, the
# `enable`, the `bootstrap` and the `print` after a failed bootstrap each fail to start. Catches a spawn failure blamed on another tool.
def test_a_launchctl_that_cannot_be_started_is_an_error_naming_launchctl() raises:
    var steps = _words("print enable bootstrap second-print")
    for step in steps:
        var paths = _installed_mac("spawn_" + step, _no_wait())
        var world = World()
        if step == "print":
            world.tools.print_answers(_answers(Answer.cannot_start()))
        elif step == "enable":
            world.tools.print_answers(_answers(_not_loaded()))
            world.tools.set_enable(Answer.cannot_start())
        elif step == "bootstrap":
            world.tools.print_answers(_answers(_not_loaded()))
            world.tools.set_bootstrap(Answer.cannot_start())
        else:
            var prints = List[Answer]()
            prints.append(_not_loaded())
            prints.append(Answer.cannot_start())
            world.tools.print_answers(prints^)
            world.tools.set_bootstrap(Answer.exits(5, "no"))
        var gave_up = world.gave_up(paths)
        assert_equal(gave_up.last.kind, RunError.TOOL)
        assert_equal(gave_up.last.tool, "launchctl")
        assert_true("launchctl could not be run: cannot run launchctl" in String(gave_up))


# Proves each launchctl call is given the tool timeout of the settings as its deadline. Catches a bound of the settings that does not reach
# the tool.
def test_launchctl_is_given_the_tool_timeout() raises:
    var paths = _installed_mac("deadline", "[bounds]\ntool_timeout_secs = 7\n")
    var world = World()
    world.tools.print_answers(_answers(_not_loaded()))
    _ = world.run(paths)
    for call in world.tools.calls():
        assert_equal(call.deadline_secs, UInt64(7))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
