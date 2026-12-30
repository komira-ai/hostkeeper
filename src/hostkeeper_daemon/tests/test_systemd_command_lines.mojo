# =============================================================================
# test_systemd_command_lines.mojo -- the command lines of the systemd step launcher: `command`, `additive_command`,
# `tool_command` and `stop_command`, the helpers under them and the `Program` handle.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-steps/tests/systemd.rs that read the line of a step
# (the_command_is_exactly_the_documented_line, the_hook_args_are_given_before_the_step, the_only_property_is_runtime_max_sec,
# a_bounded_step_sets_runtime_max_sec_to_its_timeout, an_unbounded_prepare_sets_runtime_max_sec_infinity,
# a_relative_executable_or_params_path_is_refused), of crates/hostkeeper-steps/tests/systemd_additive.rs (the line of an additive
# step and its refusals) and of crates/hostkeeper-steps/tests/systemd_stop.rs (the line of a stop). The tool lines have no test
# in the Rust crate's test files read here; the tests below assert what `tool_command` writes and what it refuses.
# Deviations: the Rust compares `Vec<OsString>`; here a line is compared as its arguments joined by `|`.
# Not ported: the launcher's behaviour over a `Spawner` (systemd_launcher) and the real spawner (systemd_spawn), which are other
# modules' tests.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step

from hostkeeper_daemon.systemd_command import (
    Program,
    additive_command,
    command,
    literal_dollars,
    runtime_max_sec,
    stop_command,
    tool_command,
    unit_line,
    valid_env_name,
)
from hostkeeper_steps.launcher import AdditiveCall, Bound, Invocation, StepCall, ToolCall, ToolEnv, ToolNetwork

comptime EXE = "/var/lib/releases/svc/abc/hook"
comptime PARAMS = "/var/lib/state/svc/params.toml"


# The arguments of a line joined by `|`, so that a whole line is compared at once.
def _joined(args: List[String]) -> String:
    var out = String()
    for i in range(len(args)):
        if i > 0:
            out += "|"
        out += args[i]
    return out^


def _step_call(
    step: Step, artifact: Optional[String], params: Optional[String], hook_args: List[String], executable: String, bound: Bound
) -> StepCall:
    return StepCall(
        "svc", Invocation(step, artifact.copy(), params.copy()), hook_args, executable, "updater-svc-" + step.name() + "-3", bound
    )


def _additive(hook_args: List[String], params: String, executable: String, bound: Bound) -> AdditiveCall:
    return AdditiveCall("svc", "uninstall", hook_args, params, executable, "updater-svc-uninstall-3", bound)


def _tool(
    program: String,
    args: List[String],
    timeout_secs: UInt64,
    network: ToolNetwork,
    writable: Optional[List[String]],
    working_dir: Optional[String],
    env: List[ToolEnv],
) -> ToolCall:
    return ToolCall("svc", "updater-tool-svc-1", program, args, timeout_secs, network, writable.copy(), working_dir.copy(), env)


def _strings(a: String, b: String = "", c: String = "") -> List[String]:
    var out = List[String]()
    out.append(a)
    if b != "":
        out.append(b)
    if c != "":
        out.append(c)
    return out^


def _no_strings() -> List[String]:
    return List[String]()


def _step_refusal(call: StepCall) raises -> String:
    try:
        _ = command(call)
    except e:
        return String(e)
    raise Error("the line of the step was made, a refusal was expected")


def _additive_refusal(call: AdditiveCall) raises -> String:
    try:
        _ = additive_command(call)
    except e:
        return String(e)
    raise Error("the line of the additive step was made, a refusal was expected")


def _tool_refusal(call: ToolCall) raises -> String:
    try:
        _ = tool_command(call)
    except e:
        return String(e)
    raise Error("the line of the tool was made, a refusal was expected")


def _offline(program: String, args: List[String]) -> ToolCall:
    return _tool(program, args, 0, ToolNetwork.OFFLINE, None, None, List[ToolEnv]())


def _confined(paths: List[String]) -> ToolCall:
    return _tool("/usr/bin/tool", _no_strings(), 5, ToolNetwork.OFFLINE, Optional[List[String]](paths.copy()), None, List[ToolEnv]())


def _with_env(name: String, value: String) -> ToolCall:
    var env = List[ToolEnv]()
    env.append(ToolEnv(name, value))
    return _tool("/usr/bin/tool", _no_strings(), 5, ToolNetwork.OFFLINE, None, None, env^)


# Proves the two programs of the launcher compare by kind (equal to themselves, different from each other, for both `==` and
# `!=`) and write as Rust's `Debug` does, `SystemdRun` and `Systemctl`. Catches a handle that confuses the two programs or
# names one by the other's text.
def test_the_programs_compare_by_kind_and_write_as_rust_debug() raises:
    assert_true(Program.SYSTEMD_RUN == Program(0))
    assert_false(Program.SYSTEMD_RUN == Program.SYSTEMCTL)
    assert_true(Program.SYSTEMD_RUN != Program.SYSTEMCTL)
    assert_false(Program.SYSTEMCTL != Program(1))
    assert_equal(String(Program.SYSTEMD_RUN), "SystemdRun")
    assert_equal(String(Program.SYSTEMCTL), "Systemctl")


# Proves `RuntimeMaxSec=` is the bound's seconds for a bounded step and `infinity` for an unbounded one, never `0`. Catches an
# unbounded step rendered as `0`, which systemd would read as an immediate end.
def test_the_runtime_max_sec_is_the_seconds_or_infinity() raises:
    assert_equal(runtime_max_sec(Bound.seconds(600)), "600")
    assert_equal(runtime_max_sec(Bound.seconds(1)), "1")
    assert_equal(runtime_max_sec(Bound.unbounded()), "infinity")


# Proves `unit_line` writes the fixed flags, the unit and `RuntimeMaxSec=`, then each property as `--property=<p>`, then each
# option as it is, then `--`, the executable and the rest, in that order. Catches a property or option written after the `--`,
# or in the other order.
def test_the_unit_line_orders_flags_properties_options_and_rest() raises:
    var properties = _strings("A=1", "B=2")
    var options = _strings("--opt-one", "--opt-two")
    var line = unit_line("u", Bound.seconds(7), properties, options, "/bin/x", _strings("r1", "r2"))
    assert_equal(
        _joined(line),
        "--system|--quiet|--wait|--collect|--pipe|--unit=u|--property=RuntimeMaxSec=7|--property=A=1|--property=B=2|--opt-one|--opt-two|--|/bin/x|r1|r2",
    )


# Proves a bounded `cutover` is exactly the documented line, and an unbounded `prepare` carries the staged release after its step
# name and `infinity` as its bound; a step with no params file has no `--params`. Catches a flag of the step's line added,
# dropped or moved.
def test_the_command_is_exactly_the_documented_line() raises:
    var cutover = _step_call(Step.CUTOVER, None, Optional[String](PARAMS), _no_strings(), EXE, Bound.seconds(600))
    assert_equal(
        _joined(command(cutover)),
        "--system|--quiet|--wait|--collect|--pipe|--unit=updater-svc-cutover-3|--property=RuntimeMaxSec=600|--|" + EXE + "|cutover|--params|" + PARAMS,
    )
    var prepare = _step_call(
        Step.PREPARE, Optional[String]("/var/lib/releases/svc/abc"), Optional[String](PARAMS), _no_strings(), EXE, Bound.unbounded()
    )
    assert_equal(
        _joined(command(prepare)),
        "--system|--quiet|--wait|--collect|--pipe|--unit=updater-svc-prepare-3|--property=RuntimeMaxSec=infinity|--|"
        + EXE
        + "|prepare|/var/lib/releases/svc/abc|--params|"
        + PARAMS,
    )
    var bare = _step_call(Step.CUTOVER, None, None, _no_strings(), EXE, Bound.seconds(5))
    assert_equal(
        _joined(command(bare)),
        "--system|--quiet|--wait|--collect|--pipe|--unit=updater-svc-cutover-3|--property=RuntimeMaxSec=5|--|" + EXE + "|cutover",
    )


# Proves the hook command's own arguments come between the executable and the step, before the staged release too. Catches the
# arguments given after the step, where the hook would read them as the step's.
def test_the_hook_args_are_given_before_the_step() raises:
    var call = _step_call(
        Step.PREPARE, Optional[String]("/rel"), Optional[String](PARAMS), _strings("update-hook", "--verbose"), EXE, Bound.seconds(9)
    )
    assert_equal(
        _joined(command(call)),
        "--system|--quiet|--wait|--collect|--pipe|--unit=updater-svc-prepare-3|--property=RuntimeMaxSec=9|--|"
        + EXE
        + "|update-hook|--verbose|prepare|/rel|--params|"
        + PARAMS,
    )


# Proves a relative hook executable and a relative params file are each refused, naming the path as Rust's `Debug` does, and the
# executable is judged first. Catches a unit started in the daemon's directory with a path that is not there.
def test_a_relative_executable_or_params_path_is_refused() raises:
    var relative_exe = _step_call(Step.CUTOVER, None, Optional[String](PARAMS), _no_strings(), "hook", Bound.seconds(5))
    assert_equal(_step_refusal(relative_exe), 'the launcher failed: the hook executable "hook" is not an absolute path')
    var empty_exe = _step_call(Step.CUTOVER, None, Optional[String](PARAMS), _no_strings(), "", Bound.seconds(5))
    assert_equal(_step_refusal(empty_exe), 'the launcher failed: the hook executable "" is not an absolute path')
    var relative_params = _step_call(Step.CUTOVER, None, Optional[String]("p.toml"), _no_strings(), EXE, Bound.seconds(5))
    assert_equal(_step_refusal(relative_params), 'the launcher failed: the params file "p.toml" is not an absolute path')
    var both = _step_call(Step.CUTOVER, None, Optional[String]("p.toml"), _no_strings(), "hook", Bound.seconds(5))
    assert_equal(_step_refusal(both), 'the launcher failed: the hook executable "hook" is not an absolute path')


# Proves an additive step is `<executable> <hook_args...> <step> --params <params>`, bounded by the call's seconds or `infinity`.
# Catches the step's name or `--params` dropped, or an unbounded run given a number.
def test_an_additive_command_is_the_hook_args_the_step_and_the_params() raises:
    var bounded = _additive(_strings("update-hook"), PARAMS, EXE, Bound.seconds(30))
    assert_equal(
        _joined(additive_command(bounded)),
        "--system|--quiet|--wait|--collect|--pipe|--unit=updater-svc-uninstall-3|--property=RuntimeMaxSec=30|--|"
        + EXE
        + "|update-hook|uninstall|--params|"
        + PARAMS,
    )
    var unbounded = _additive(_no_strings(), PARAMS, EXE, Bound.unbounded())
    assert_equal(
        _joined(additive_command(unbounded)),
        "--system|--quiet|--wait|--collect|--pipe|--unit=updater-svc-uninstall-3|--property=RuntimeMaxSec=infinity|--|"
        + EXE
        + "|uninstall|--params|"
        + PARAMS,
    )


# Proves an additive step with a relative executable or a relative params file is refused as a step is, the executable first.
# Catches the additive path skipping the absolute-path check.
def test_an_additive_command_refuses_relative_paths() raises:
    assert_equal(
        _additive_refusal(_additive(_no_strings(), PARAMS, "bin/hook", Bound.seconds(5))),
        'the launcher failed: the hook executable "bin/hook" is not an absolute path',
    )
    assert_equal(
        _additive_refusal(_additive(_no_strings(), "params.toml", EXE, Bound.seconds(5))),
        'the launcher failed: the params file "params.toml" is not an absolute path',
    )
    assert_equal(
        _additive_refusal(_additive(_no_strings(), "params.toml", "bin/hook", Bound.seconds(5))),
        'the launcher failed: the hook executable "bin/hook" is not an absolute path',
    )


# Proves each `$` of a tool argument is doubled and nothing else changes, so that systemd hands the tool the text it was called
# with. Catches `dpkg-query -f '${Version}'` reaching the tool with its variable substituted.
def test_each_dollar_of_an_argument_is_doubled() raises:
    assert_equal(literal_dollars("${Version}"), "$${Version}")
    assert_equal(literal_dollars("$A$$B"), "$$A$$$$B")
    assert_equal(literal_dollars("plain"), "plain")
    assert_equal(literal_dollars(""), "")


# Proves an offline tool with no timeout, no confinement, no working directory and no environment is the fixed flags,
# `PrivateNetwork=yes`, `RuntimeMaxSec=infinity` for the timeout 0, and the program with each `$` of its arguments doubled.
# Catches a timeout of 0 rendered as `0`, or a tool given the network by default.
def test_an_offline_unconfined_tool_has_a_private_network_and_no_bound() raises:
    var call = _offline("/usr/bin/dpkg-query", _strings("-f", "${Version}\n", "pkg"))
    assert_equal(
        _joined(tool_command(call)),
        "--system|--quiet|--wait|--collect|--pipe|--unit=updater-tool-svc-1|--property=RuntimeMaxSec=infinity|--property=PrivateNetwork=yes|--|/usr/bin/dpkg-query|-f|$${Version}\n|pkg",
    )


# Proves a confined tool has, in order after `RuntimeMaxSec=` and `PrivateNetwork=yes`, `ProtectSystem=strict`,
# `ProtectHome=read-only`, `PrivateTmp=yes` and one `ReadWritePaths=` per writable path; then `--working-directory=` and one
# `--setenv=` per pair in order; `Some([])` confines with no writable path. Catches the confinement properties out of order, a
# path dropped, or the working directory or an environment pair placed after the `--`.
def test_a_confined_tool_lists_its_properties_directory_and_environment_in_order() raises:
    var env = List[ToolEnv]()
    env.append(ToolEnv("LC_ALL", "C"))
    env.append(ToolEnv("_X9", "a b"))
    var call = _tool(
        "/usr/bin/apt-get",
        _strings("update"),
        120,
        ToolNetwork.OFFLINE,
        Optional[List[String]](_strings("/var/lib/apt", "/var/cache/apt")),
        Optional[String]("/var/lib/apt"),
        env^,
    )
    assert_equal(
        _joined(tool_command(call)),
        "--system|--quiet|--wait|--collect|--pipe|--unit=updater-tool-svc-1|--property=RuntimeMaxSec=120|--property=PrivateNetwork=yes"
        + "|--property=ProtectSystem=strict|--property=ProtectHome=read-only|--property=PrivateTmp=yes"
        + "|--property=ReadWritePaths=/var/lib/apt|--property=ReadWritePaths=/var/cache/apt"
        + "|--working-directory=/var/lib/apt|--setenv=LC_ALL=C|--setenv=_X9=a b|--|/usr/bin/apt-get|update",
    )
    assert_equal(
        _joined(tool_command(_confined(_no_strings()))),
        "--system|--quiet|--wait|--collect|--pipe|--unit=updater-tool-svc-1|--property=RuntimeMaxSec=5|--property=PrivateNetwork=yes"
        + "|--property=ProtectSystem=strict|--property=ProtectHome=read-only|--property=PrivateTmp=yes|--|/usr/bin/tool",
    )


# Proves a fetch confined to a writable list has no `PrivateNetwork=` property and is otherwise the confined line. Catches a
# fetch run offline, which could not reach its repository.
def test_a_confined_fetch_has_the_network() raises:
    var call = _tool(
        "/usr/bin/curl",
        _strings("-o", "out"),
        60,
        ToolNetwork.FETCH,
        Optional[List[String]](_strings("/var/cache/fetch")),
        None,
        List[ToolEnv](),
    )
    assert_equal(
        _joined(tool_command(call)),
        "--system|--quiet|--wait|--collect|--pipe|--unit=updater-tool-svc-1|--property=RuntimeMaxSec=60"
        + "|--property=ProtectSystem=strict|--property=ProtectHome=read-only|--property=PrivateTmp=yes"
        + "|--property=ReadWritePaths=/var/cache/fetch|--|/usr/bin/curl|-o|out",
    )


# Proves a relative program is refused naming it, and a fetch with no writable list is refused, the program first. Catches a
# tool started by a name the unit would look up on its own path, or a fetch that runs unconfined.
def test_a_relative_program_and_an_unconfined_fetch_are_refused() raises:
    assert_equal(
        _tool_refusal(_offline("tool", _no_strings())), 'the launcher failed: the tool "tool" is not an absolute path'
    )
    var fetch = _tool("/usr/bin/curl", _no_strings(), 5, ToolNetwork.FETCH, None, None, List[ToolEnv]())
    assert_equal(_tool_refusal(fetch), "the launcher failed: a tool that fetches must run confined, with a writable list")
    var relative_fetch = _tool("curl", _no_strings(), 5, ToolNetwork.FETCH, None, None, List[ToolEnv]())
    assert_equal(_tool_refusal(relative_fetch), 'the launcher failed: the tool "curl" is not an absolute path')


# Proves a relative writable path is refused naming it, and the check runs on every path of the list. Catches a relative path
# reaching `ReadWritePaths=`, where systemd would refuse the unit.
def test_a_relative_writable_path_is_refused() raises:
    assert_equal(
        _tool_refusal(_confined(_strings("/var/lib/ok", "var/lib/bad"))),
        'the launcher failed: the writable path "var/lib/bad" is not an absolute path',
    )
    assert_equal(
        _tool_refusal(_confined(_strings("", "/ok"))), 'the launcher failed: the writable path "" is not an absolute path'
    )


# Proves a writable path with a white space character in it is refused, for the space, the control spaces (tab through carriage
# return), NEL, no-break space, the Ogham space mark, the en and em quads through the hair space, the line and paragraph
# separators, the narrow no-break space, the medium mathematical space and the ideographic space, and that the text names the
# path. Catches `ReadWritePaths=` reading one path as two.
def test_a_writable_path_with_white_space_is_refused() raises:
    assert_equal(
        _tool_refusal(_confined(_strings("/a b"))), 'the launcher failed: the writable path "/a b" holds whitespace'
    )
    var codepoints = List[Int]()
    for cp in range(9, 14):
        codepoints.append(cp)
    codepoints.append(0x85)
    codepoints.append(0xA0)
    codepoints.append(0x1680)
    for cp in range(0x2000, 0x200B):
        codepoints.append(cp)
    codepoints.append(0x2028)
    codepoints.append(0x2029)
    codepoints.append(0x202F)
    codepoints.append(0x205F)
    codepoints.append(0x3000)
    for i in range(len(codepoints)):
        var path = "/a" + chr(codepoints[i]) + "b"
        var text = _tool_refusal(_confined(_strings(path)))
        assert_true("holds whitespace" in text, "code point " + String(codepoints[i]) + ": " + text)


# Proves characters next to the white space ranges are not white space: the byte before the control spaces, the one after,
# the zero-width space after the quads, a letter and a digit. Catches a range that is one too wide.
def test_a_writable_path_with_no_white_space_is_kept() raises:
    var paths = List[String]()
    paths.append("/a" + chr(8) + "b")
    paths.append("/a" + chr(14) + "b")
    paths.append("/a" + chr(0x200B) + "b")
    paths.append("/a" + chr(0x2027) + "b")
    paths.append("/a" + chr(0x2030) + "b")
    paths.append("/a" + chr(0x3001) + "b")
    paths.append("/a" + chr(0x84) + "b")
    paths.append("/a" + chr(0xA1) + "b")
    paths.append("/ab1")
    for i in range(len(paths)):
        var line = tool_command(_confined(_strings(paths[i])))
        assert_equal(line[len(line) - 3], "--property=ReadWritePaths=" + paths[i])


# Proves a relative working directory is refused naming it. Catches a tool started in a directory that is relative to the
# unit's own.
def test_a_relative_working_directory_is_refused() raises:
    var call = _tool("/usr/bin/tool", _no_strings(), 5, ToolNetwork.OFFLINE, None, Optional[String]("work"), List[ToolEnv]())
    assert_equal(_tool_refusal(call), 'the launcher failed: the working directory "work" is not an absolute path')


# Proves an environment name that is empty, lower case, starts with a digit or holds a character outside `[A-Z0-9_]` is refused
# naming it, and a value holding a NUL or a line feed is refused naming the variable; a value with a tab or a carriage return is
# kept. Catches a name or value that would split the `--setenv=` argument or the unit's environment.
def test_a_bad_environment_name_or_value_is_refused() raises:
    assert_equal(
        _tool_refusal(_with_env("", "v")), 'the launcher failed: the environment name "" is not [A-Z_][A-Z0-9_]*'
    )
    assert_equal(
        _tool_refusal(_with_env("path", "v")), 'the launcher failed: the environment name "path" is not [A-Z_][A-Z0-9_]*'
    )
    assert_equal(
        _tool_refusal(_with_env("1A", "v")), 'the launcher failed: the environment name "1A" is not [A-Z_][A-Z0-9_]*'
    )
    assert_equal(
        _tool_refusal(_with_env("A-B", "v")), 'the launcher failed: the environment name "A-B" is not [A-Z_][A-Z0-9_]*'
    )
    assert_equal(
        _tool_refusal(_with_env("MODE", "a" + chr(0) + "b")),
        "the launcher failed: the value of the environment variable MODE holds a NUL or a newline",
    )
    assert_equal(
        _tool_refusal(_with_env("MODE", "a\nb")),
        "the launcher failed: the value of the environment variable MODE holds a NUL or a newline",
    )
    var kept = tool_command(_with_env("MODE", "a\tb\rc"))
    assert_equal(kept[len(kept) - 3], "--setenv=MODE=a\tb\rc")


# Proves an environment name is `[A-Z_][A-Z0-9_]*`: upper case letters and underscores anywhere, digits after the first
# character, nothing else, and the empty name is not one. Catches a digit allowed first, or a lower case letter allowed.
def test_a_valid_environment_name_is_upper_case_digits_and_underscores() raises:
    assert_true(valid_env_name("A"))
    assert_true(valid_env_name("Z"))
    assert_true(valid_env_name("_"))
    assert_true(valid_env_name("_A9_"))
    assert_true(valid_env_name("LC_ALL"))
    assert_true(valid_env_name("A0"))
    assert_true(valid_env_name("A9"))
    assert_false(valid_env_name(""))
    assert_false(valid_env_name("a"))
    assert_false(valid_env_name("0A"))
    assert_false(valid_env_name("9"))
    assert_false(valid_env_name("A-B"))
    assert_false(valid_env_name("A B"))
    assert_false(valid_env_name("@"))
    assert_false(valid_env_name("["))
    assert_false(valid_env_name("A/"))
    assert_false(valid_env_name("A:"))


# Proves the stop line is `stop --system <unit>`. Catches a stop that names no scope or no unit.
def test_the_stop_command_names_the_system_and_the_unit() raises:
    assert_equal(_joined(stop_command("updater-svc-cutover-3")), "stop|--system|updater-svc-cutover-3")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
