# =============================================================================
# test_repo_tools.mojo -- the tools a repository installer runs, the run and its builders,
# the output of a tool and the pause between two tries.
# =============================================================================
#
# The port of the last six tests of crates/hostkeeper-install/tests/launcher.rs (the first six
# are in test_launcher.mojo): `every_tool_has_a_path_and_a_name`, `the_run_builders_set_their_own_part`,
# `an_output_succeeded_only_with_exit_code_0`, `the_text_is_stdout_then_stderr`,
# `the_last_line_prefers_an_e_line_then_stderr_then_stdout` and `the_sleep_pause_returns`. These
# are the types of `hostkeeper_install.repository_tools` (the Rust `repository::tools`), which
# are not those of `hostkeeper_install.tools` (the `macos-pkg` installer's tools): `Tool` is
# the apt tools, `ToolOutput` has the `cut` flag. `Tool` is a struct of `comptime` constants
# with `all()`, `path()` and `name()`; `Pause` is a trait, `Sleep` the host's pause.
#
# New in the Mojo port: the text of a `ToolError`, a `Tools` port with a script of its own (so
# that code generic over the port has a type to stand on), and the fields of a `LockWait`.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps.launcher import ToolEnv

from hostkeeper_install.repository_tools import (
    LockWait,
    Network,
    Pause,
    Run,
    Sleep,
    Tool,
    ToolError,
    ToolOutput,
    Tools,
)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _args(first: String, second: String = "") -> List[String]:
    var out = List[String]()
    out.append(first)
    if second != "":
        out.append(second)
    return out^


def _env(name: String, value: String) -> ToolEnv:
    return ToolEnv(name, value)


def _two(stdout: String, stderr: String) -> ToolOutput:
    return ToolOutput(Optional[Int](1), _bytes(stdout), _bytes(stderr), False)


# Proves the seven tools have their absolute path in `/usr/bin` and their short name, each once.
# Catches a tool run through the search path, a name swapped with another's, or a tool left out.
def test_every_tool_has_a_path_and_a_name() raises:
    var tools = List[Tool]()
    var names = List[String]()
    tools.append(Tool.APT_GET)
    names.append("apt-get")
    tools.append(Tool.APT_CACHE)
    names.append("apt-cache")
    tools.append(Tool.APT_MARK)
    names.append("apt-mark")
    tools.append(Tool.DPKG)
    names.append("dpkg")
    tools.append(Tool.DPKG_DEB)
    names.append("dpkg-deb")
    tools.append(Tool.DPKG_QUERY)
    names.append("dpkg-query")
    tools.append(Tool.SYSTEMCTL)
    names.append("systemctl")
    var all = Tool.all()
    assert_equal(len(all), len(tools))
    for i in range(len(tools)):
        var listed = False
        for t in all:
            if t == tools[i]:
                listed = True
        assert_true(listed, names[i])
        assert_equal(tools[i].name(), names[i])
        assert_equal(tools[i].path(), "/usr/bin/" + names[i])
    assert_true(Tool.DPKG != Tool.DPKG_DEB)


# Proves the run builders: an offline run is unconfined and fetches nothing, in no directory,
# with `LC_ALL=C`; each builder sets only its own part.
# Catches a builder that changes another part of the run, or a default that is not offline and
# unconfined.
def test_the_run_builders_set_their_own_part() raises:
    var base = Run.offline(Tool.DPKG, _args("--purge", "mdm"), 12)
    assert_true(base.tool == Tool.DPKG)
    assert_equal(len(base.args), 2)
    assert_equal(base.args[0], "--purge")
    assert_true(base.network == Network.OFFLINE)
    assert_false(Bool(base.writable))
    assert_false(Bool(base.working_dir))
    assert_equal(len(base.env), 1)
    assert_true(base.env[0] == _env("LC_ALL", "C"))
    assert_equal(base.bound_secs, UInt64(12))
    var fetching = base.fetching()
    assert_true(fetching.network == Network.FETCH)
    assert_true(fetching.args == base.args)
    assert_false(Bool(fetching.writable))
    var writes = List[String]()
    writes.append("/w")
    var writing = base.writing(writes)
    assert_equal(writing.writable.value()[0], "/w")
    assert_true(writing.network == Network.OFFLINE)
    var in_dir = base.in_dir("/d")
    assert_equal(in_dir.working_dir.value(), "/d")
    assert_false(Bool(in_dir.writable))
    var extra = base.with_env("A", "1").with_env("B", "2")
    assert_equal(len(extra.env), 3)
    assert_true(extra.env[0] == _env("LC_ALL", "C"))
    assert_true(extra.env[1] == _env("A", "1"))
    assert_true(extra.env[2] == _env("B", "2"))
    assert_equal(len(base.env), 1, "a builder leaves the run it was called on as it was")
    assert_true(base == Run.offline(Tool.DPKG, _args("--purge", "mdm"), 12))
    assert_true(base != fetching)
    assert_true(base != writing)
    assert_true(base != in_dir)
    assert_true(base != extra)


# Proves `ToolOutput.exit` has the code and stdout alone, and only an exit code of 0 succeeded.
# Catches a success that is any code, or a run killed with no code that counts as one.
def test_an_output_succeeded_only_with_exit_code_0() raises:
    var out = ToolOutput.exit(3, "text")
    assert_equal(out.code.value(), 3)
    assert_true(out.stdout == _bytes("text"))
    assert_equal(len(out.stderr), 0)
    assert_false(out.cut)
    assert_true(out == ToolOutput(Optional[Int](3), _bytes("text"), List[UInt8](), False))
    assert_true(ToolOutput.exit(0, "").succeeded())
    assert_false(ToolOutput.exit(1, "").succeeded())
    assert_false(ToolOutput.exit(-1, "").succeeded())
    assert_false(ToolOutput().succeeded())
    assert_false(Bool(ToolOutput().code))


# Proves `text` is standard output, a newline, then standard error, lossily decoded.
# Catches the streams in the other order, and a byte that is not UTF-8 that raises.
def test_the_text_is_stdout_then_stderr() raises:
    assert_equal(_two("a\n", "b\n").text(), "a\n\nb\n")
    assert_equal(ToolOutput().text(), "\n")
    var out = List[UInt8]()
    out.append(UInt8(ord("x")))
    out.append(0xFF)
    var err = List[UInt8]()
    err.append(0xFE)
    err.append(UInt8(ord("y")))
    var binary = ToolOutput(Optional[Int](), out^, err^, False)
    assert_equal(binary.text(), "x" + chr(0xFFFD) + "\n" + chr(0xFFFD) + "y")


# Proves the line a failure quotes: an `E:` line wins over any other (the last one of a
# stream), else the last non-blank line of standard error, else of standard output, else
# nothing; lines are trimmed.
# Catches a report that quotes a warning over apt's error, a blank last line, or an `E:` that
# is not at the start of its line.
def test_the_last_line_prefers_an_e_line_then_stderr_then_stdout() raises:
    assert_equal(_two("", "x\nE: first\nE: second\nW: later\n").last_line(), "E: second")
    assert_equal(_two("E: in stdout\n", "W: only a warning\n").last_line(), "E: in stdout")
    assert_equal(_two("out line\n", "W: err line\n\n  \n").last_line(), "W: err line")
    assert_equal(_two("first\nlast out\n\n", "").last_line(), "last out")
    assert_equal(_two("  E: padded  \n", "").last_line(), "E: padded")
    assert_equal(_two("x E: not at the start\n", "").last_line(), "x E: not at the start")
    assert_equal(_two("\n  \n", "\n").last_line(), "")
    assert_equal(ToolOutput().last_line(), "")


# Proves the host's pause takes seconds and returns, here for none.
# Catches a pause that does not return.
def test_the_sleep_pause_returns() raises:
    var pause = Sleep()
    pause.pause(0)
    _paused(Sleep())


def _paused[P: Pause](pause: P):
    pause.pause(0)


# New in the Mojo port. Proves the words of a `ToolError` are the text it was given, a wait for
# the package manager's lock keeps what it was told, and a `Tools` port of a script of its own
# answers what code generic over the port asks of it. Catches an error that rewords its text.
def test_a_tool_error_is_its_text_and_a_lock_wait_keeps_its_fields() raises:
    assert_equal(String(ToolError("the pipe broke")), "the pipe broke")
    assert_true(ToolError("a") == ToolError("a"))
    assert_true(ToolError("a") != ToolError("b"))
    var wait = LockWait(Tool.APT_MARK, 4, 60, "E: held by 4321")
    assert_true(wait.tool == Tool.APT_MARK)
    assert_equal(wait.waited_secs, UInt64(4))
    assert_equal(wait.bound_secs, UInt64(60))
    assert_equal(wait.holder, "E: held by 4321")
    var seen = _ask(_Scripted(False), Tool.DPKG)
    assert_equal(seen, "/usr/bin/dpkg")
    assert_equal(_ask(_Scripted(True), Tool.DPKG), "scripted: dpkg")


struct _Scripted(Tools, Copyable, Movable):
    var fail: Bool

    def __init__(out self, fail: Bool):
        self.fail = fail

    def run(self, run: Run) raises ToolError -> ToolOutput:
        if self.fail:
            raise ToolError("scripted: " + run.tool.name())
        return ToolOutput.exit(0, run.tool.path())


def _ask[T: Tools](tools: T, tool: Tool) -> String:
    try:
        var out = tools.run(Run.offline(tool, List[String](), 1))
        return out.last_line()
    except e:
        return String(e)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
