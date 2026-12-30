# =============================================================================
# test_testing_launcher_tools.mojo -- the apt hook of the scripted launcher where a tool run is not answered by the fake of apt (no
# host, an unknown tool, a tool killed), the marks it puts in the log, and the reader of a params file's text.
# =============================================================================
#
# The port of nothing: crates/hostkeeper-daemon/tests/support_apt/mod.rs (`bridge`) is the Rust these paths come from, and the
# Rust has no test of its own for them. The tests assert what the hook and `params_value` do.
#
# Deviations: the Rust `bridge` answers a tool it does not know with a panic; the Mojo hook answers `LaunchError.no_start` (the
# `ToolAnswer.failing` of its header). A tool killed has no exit code (`ToolOutput()`).
# Not ported: nothing; there is no Rust test to port.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.fakes_apt import Answer, FakeHost
from hostkeeper_install.repository_tools import ToolOutput
from hostkeeper_placed.fakes import Event
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.launcher import LaunchError, ToolCall, ToolEnv, ToolNetwork

from hostkeeper_daemon.testing_launcher import AptHook, PlacedLog, ScriptedLauncher, params_value
from hostkeeper_daemon_health.testing_scratch import Scratch


def _call(program: String, args: List[String]) -> ToolCall:
    return ToolCall("web", "updater-web-tool-1", program, args, 5, ToolNetwork.OFFLINE, None, None, List[ToolEnv]())


def _args(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(word)
    return out^


# Proves a hook with no host answers no tool run (the launcher then runs none), and that a hook told to mark its runs puts
# `<program> <first argument>` in the log for the program's base name, whether the program is a path (`/usr/bin/dpkg --purge`) or
# a bare name (`systemctl daemon-reload`), and a bare mark of the program when there is no argument. Catches a hook that answers
# without a host, or marks the program's whole path.
def test_a_hook_without_a_host_answers_nothing_and_marks_each_run_by_base_name() raises:
    var hook = AptHook.new()
    var log = PlacedLog.new()
    hook.mark_tools(log)
    var bare = _call("systemctl", _args("daemon-reload"))
    var bare_args = bare.args.copy()
    assert_false(Bool(hook.on_tool(bare_args, bare)))
    var path = _call("/usr/bin/dpkg", _args("--purge", "web"))
    var path_args = path.args.copy()
    assert_false(Bool(hook.on_tool(path_args, path)))
    var none = _call("/usr/bin/apt-mark", List[String]())
    var none_args = none.args.copy()
    assert_false(Bool(hook.on_tool(none_args, none)))
    var lines = log.lines()
    assert_equal(len(lines), 3)
    assert_equal(lines[0], String(Event.mark("systemctl daemon-reload")))
    assert_equal(lines[1], String(Event.mark("dpkg --purge")))
    assert_equal(lines[2], String(Event.mark("apt-mark ")))
    var launcher = ScriptedLauncher[AptHook].new(hook.copy())
    var refused = String()
    try:
        _ = launcher.run_tool(_call("/usr/bin/dpkg", _args("--purge", "web")))
    except e:
        refused = String(e)
    assert_equal(refused, String(LaunchError.no_start("the scripted launcher runs no tool: /usr/bin/dpkg")))


# Proves a tool run of a program that is none of the host's tools is a launch failure naming the program, and the fake of apt is not
# asked; and that a tool the fake scripts as killed (no exit code) is an exit with no code and no output. Catches an unknown
# program run as some tool, or a killed tool given an exit code.
def test_an_unknown_tool_does_not_start_and_a_killed_tool_has_no_exit_code() raises:
    var scratch = Scratch.new("testing_launcher_tools_killed")
    var host = FakeHost(scratch.join("installer.lock"), Notes())
    var hook = AptHook.new()
    hook.bridge(host)
    var launcher = ScriptedLauncher[AptHook].new(hook.copy())
    var refused = String()
    try:
        _ = launcher.run_tool(_call("/opt/not-a-tool", _args("x")))
    except e:
        refused = String(e)
    assert_equal(refused, String(LaunchError.no_start("no tool /opt/not-a-tool")))
    assert_equal(len(host.calls()), 0)

    host.answer("systemctl daemon-reload", 0, Answer.output(ToolOutput()))
    var killed = launcher.run_tool(_call("/usr/bin/systemctl", _args("daemon-reload")))
    assert_false(Bool(killed.code), String(killed))
    assert_equal(len(killed.stdout), 0)
    assert_equal(len(killed.stderr), 0)
    assert_equal(len(host.calls_of("systemctl daemon-reload")), 1)
    _ = scratch^


# Proves `params_value` reads the string of a key from a params file's text with its escapes: `\n`, `\t`, `\r`, an escaped
# backslash and an escaped quote (which does not end the string), and from the line of that key only. Catches an escape taken as
# its letter, or a quote that ends the value early.
def test_params_value_reads_the_escapes_of_a_string() raises:
    var text = String('other = 1\n"k" = "a\\nb\\tc\\rd\\\\e\\"f"\n"z" = "last"\n')
    var found = params_value(text, "k")
    assert_true(found == Optional[String]('a\nb\tc\rd\\e"f'), msg="the value was not read")
    assert_true(params_value(text, "z") == Optional[String]("last"))


# Proves `params_value` answers nothing for a key the text does not hold, for a string that is never closed, and for a string that
# ends in a lone backslash. Catches a value read from an unterminated string, or a key found in another key's line.
def test_params_value_is_none_for_a_missing_key_and_an_unclosed_string() raises:
    assert_false(Bool(params_value('"k" = "v"\n', "other")))
    assert_false(Bool(params_value('"k" = "abc\n', "k")))
    assert_false(Bool(params_value('"k" = "ab\\', "k")))
    assert_false(Bool(params_value("", "k")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
