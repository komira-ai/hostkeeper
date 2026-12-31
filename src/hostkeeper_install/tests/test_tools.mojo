# =============================================================================
# test_tools.mojo -- the tools an installer runs by absolute path, and the helpers
# that read a tool's output.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/tools_tests.rs (all four tests, under the
# same names; `each_tool_has_its_absolute_path`, `a_stream_may_be_cut_only_from_the_runners_cap`
# and the three `the_last_line_*`). The Rust `ToolOutput` and `ToolError` are aliases of
# `hostkeeper-launchd`'s `LaunchctlOutput` and `LaunchctlError`; there is no such package in
# Mojo, so `tools` holds both as structs (and `OUTPUT_MAX`, `launchctl.rs`'s cap).
#
# New in the Mojo port: the text of each `ToolError` (the two words of `launchctl.rs`), the
# output `ToolOutput.success`, a last line of standard output that is not UTF-8 (read lossy),
# and the `Tools` port with a script of its own, so that a caller of it has a type to stand
# on. The macOS `HostTools` is in `host_tools.mojo`, tested in `test_macos_host_tools.mojo`.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.tools import (
    OUTPUT_MAX,
    Tool,
    ToolError,
    ToolOutput,
    Tools,
    last_line,
    may_be_cut,
)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _filled(n: Int) -> List[UInt8]:
    """`n` bytes of `x`."""
    var out = List[UInt8]()
    for _ in range(n):
        out.append(UInt8(ord("x")))
    return out^


def _output(stdout: String, stderr: String) -> ToolOutput:
    return ToolOutput(Optional[Int](1), _bytes(stdout), _bytes(stderr))


# Proves each tool names the absolute path it is run by, in the order pkgutil,
# installer, lsbom, launchctl. Catches a tool run through the search path, or two
# tools swapped.
def test_each_tool_has_its_absolute_path() raises:
    var all = Tool.all()
    assert_equal(len(all), 4)
    assert_equal(all[0].path(), "/usr/sbin/pkgutil")
    assert_equal(all[1].path(), "/usr/sbin/installer")
    assert_equal(all[2].path(), "/usr/bin/lsbom")
    assert_equal(all[3].path(), "/bin/launchctl")
    assert_true(Tool.PKGUTIL == all[0])
    assert_true(Tool.LAUNCHCTL == all[3])
    assert_true(Tool.PKGUTIL != Tool.INSTALLER)


# Proves a stream may be cut at the runner's cap exactly from OUTPUT_MAX bytes: none at
# zero bytes or at one less, some at the cap. Catches a cut test that is off by one at
# the cap.
def test_a_stream_may_be_cut_only_from_the_runners_cap() raises:
    assert_equal(OUTPUT_MAX, 64 * 1024)
    var none = List[UInt8]()
    assert_false(may_be_cut(Span(none)))
    var below = _filled(OUTPUT_MAX - 1)
    assert_false(may_be_cut(Span(below)))
    var at = _filled(OUTPUT_MAX)
    assert_true(may_be_cut(Span(at)))
    var over = _filled(OUTPUT_MAX + 1)
    assert_true(may_be_cut(Span(over)))


# Proves the last line is the last line of standard error that holds anything,
# trimmed, even when standard output has text. Catches a report that quotes standard
# output over standard error, or a trailing blank line.
def test_the_last_line_is_the_last_non_empty_line_of_standard_error() raises:
    var out = _output("from stdout\n", "first\n  second  \n\n")
    assert_equal(last_line(out), "second")


# Proves a standard error that is blank falls back to the last line of standard
# output. Catches a fallback that is never taken.
def test_the_last_line_falls_back_to_standard_output_when_standard_error_is_blank() raises:
    var out = _output("one\ntwo\n\n", " \n\n")
    assert_equal(last_line(out), "two")


# Proves two blank streams, and a successful output with nothing on it, give the
# empty text. Catches a panic or a stray text on an output that printed nothing.
def test_the_last_line_is_empty_when_both_streams_are_blank() raises:
    assert_equal(last_line(_output("", "\n")), "")
    assert_equal(last_line(ToolOutput.success("")), "")


# New in the Mojo port. Proves `success` is exit code 0 with the given standard output and
# an empty standard error, and a signal's end is no code. Catches a success that carries a
# code other than 0.
def test_success_is_code_zero_with_the_given_standard_output() raises:
    var ok = ToolOutput.success("listed\n")
    assert_equal(ok.code.value(), 0)
    assert_equal(len(ok.stdout), 7)
    assert_equal(len(ok.stderr), 0)
    var killed = ToolOutput(Optional[Int](), List[UInt8](), List[UInt8]())
    assert_false(Bool(killed.code))


# New in the Mojo port. Proves bytes that are not UTF-8 are read lossy: the line is the
# valid text around the replacement character, not an error. Catches a last line that
# raises on the output of a tool that printed a byte of another encoding.
def test_a_last_line_that_is_not_utf8_is_read_lossy() raises:
    var raw = List[UInt8]()
    raw.extend("bad ".as_bytes())
    raw.append(UInt8(0xFF))
    raw.extend(" byte\n".as_bytes())
    var out = ToolOutput(Optional[Int](1), List[UInt8](), raw^)
    assert_equal(last_line(out), "bad " + chr(0xFFFD) + " byte")


# New in the Mojo port. Proves the two ways a tool does not run to its end say so in the
# words of launchctl.rs: a start that failed names the arguments and the system's reason,
# a deadline names the arguments and says the tool was killed. Catches a report that loses
# the arguments or the reason.
def test_a_tool_error_says_what_happened() raises:
    var spawn = ToolError.spawn("list system", "no such file")
    assert_equal(String(spawn), "cannot run launchctl list system: no such file")
    var late = ToolError.timed_out("print system/x")
    assert_equal(String(late), "launchctl print system/x did not finish within its deadline and was killed")
    assert_true(spawn.kind == ToolError.SPAWN)
    assert_true(late.kind == ToolError.TIMED_OUT)
    assert_true(spawn != late)


struct _Scripted(Tools, Copyable, Movable):
    """A `Tools` port that answers every run with the same output, or the same error."""

    var fail: Bool

    def __init__(out self, fail: Bool):
        self.fail = fail

    def run(self, tool: Tool, args: List[String], deadline_secs: UInt64) raises ToolError -> ToolOutput:
        if self.fail:
            raise ToolError.timed_out(tool.path())
        return ToolOutput.success(tool.path())


def _run_one[T: Tools](tools: T, tool: Tool) raises ToolError -> ToolOutput:
    return tools.run(tool, List[String](), 30)


# New in the Mojo port. Proves a function generic over the `Tools` port gets the output
# or the error of whatever port it is given, as the installers' steps will. Catches a
# port whose method cannot raise the tool's error.
def test_a_function_generic_over_the_tools_port_sees_its_output_and_its_error() raises:
    var ok = _run_one(_Scripted(False), Tool.LSBOM)
    assert_equal(last_line(ok), "/usr/bin/lsbom")
    var failed = False
    try:
        _ = _run_one(_Scripted(True), Tool.INSTALLER)
    except e:
        failed = e.kind == ToolError.TIMED_OUT
    assert_true(failed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
