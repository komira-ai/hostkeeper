# =============================================================================
# test_hook_log.mojo -- the hook's log: what the host's step launcher kept of a hook's standard error, as lines of the daemon's log
# under the step's unit.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/hook_log.rs: `every_line_of_the_hooks_standard_error_is_logged_under_its_unit`,
# `the_hook_log_is_written_one_line_each` and `a_cut_log_says_so_and_an_empty_one_logs_nothing`. Each line is compared byte for byte
# as the Rust test compares it. The writer the Rust test passes as `&mut dyn Write` is a `LogOut` here: a recording writer and a
# writer that refuses every write.
#
# Not ported, with the reason: `child_writes_the_hook_log_to_standard_error` (the ignored child of the next test) and
# `the_hosts_step_log_writes_to_the_daemons_standard_error`. Both run the test binary again and read the child's standard error,
# which needs a `dup2` of the process's descriptor 2 (no FFI in this repository, SPEC S7 R15). The real writer is run by the
# hostkeeper binary's own test (`test_hostkeeper_binary.mojo`).
#
# New in the Mojo port: `the_hosts_step_log_is_the_stderr_log` runs `StderrLog.log` once, so the writer the host's launcher is
# given (`StderrOut`, over `_sys.write_stderr`) is executed; its bytes go to the test's own standard error and are asserted nowhere,
# the bytes the log writes are the ones `write_hook_log` is asserted on above.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.hook_log import DROPPED, LogOut, StderrLog, hook_log_lines, write_hook_log
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.capture import Ring
from hostkeeper_steps.step_log import Captured

comptime UNIT = "updater-web-cutover-7"


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    return List[UInt8](text.as_bytes())


def _ring(bytes: List[UInt8]) -> Ring:
    """A ring that holds `bytes`."""
    var ring = Ring()
    ring.push(Span(bytes))
    return ring^


def _captured(var stderr: Ring) -> Captured:
    """A hook that exited 0 with some standard output that is never logged, and `stderr` as its standard error."""
    var stdout = Ring()
    var out = _bytes('not logged\n{"phase":"done"}\n')
    stdout.push(Span(out))
    return Captured(Optional[Int](0), stdout^, stderr^)


def _line(text: String) -> String:
    """A line of the daemon's log under the unit."""
    return "hostkeeper daemon: " + UNIT + ": " + text


struct _Recording(LogOut, Movable):
    """A writer that keeps every text it is given, in order."""

    var texts: List[String]

    def __init__(out self):
        self.texts = List[String]()

    def write_all(mut self, text: String) raises IoError:
        self.texts.append(text.copy())

    def joined(self) -> String:
        var out = String()
        for i in range(len(self.texts)):
            out += self.texts[i]
        return out^


struct _Refuses(LogOut, Movable):
    """A writer that refuses every write."""

    def __init__(out self):
        pass

    def write_all(mut self, text: String) raises IoError:
        raise IoError.other("refused")


# Proves each line of standard error that is not blank is one line of the daemon's log, in order, under the unit: a carriage return
# before the line feed is dropped, a line of white space is skipped, a byte that is not UTF-8 is the replacement character, and a
# last line with no line feed is kept. Catches a log that keeps blank lines, keeps a carriage return, loses a line without a final
# line feed, refuses bytes that are not UTF-8, or logs standard output.
def test_every_line_of_the_hooks_standard_error_is_logged_under_its_unit() raises:
    var bytes = _bytes("stopping web\r\n\n   \t\r\nbad byte ")
    bytes.append(UInt8(0xFF))
    bytes.extend(_bytes(" here\nno line feed at the end"))
    var logged = hook_log_lines(UNIT, _captured(_ring(bytes^)))
    var want = List[String]()
    want.append(_line("stopping web"))
    want.append(_line("bad byte " + chr(0xFFFD) + " here"))
    want.append(_line("no line feed at the end"))
    assert_equal(len(logged), len(want))
    for i in range(len(want)):
        assert_equal(logged[i], want[i])


# Proves the bytes written are the log lines, each ended by a line feed, in order, one write each; nothing for a hook that wrote
# nothing; and a refused write is the writer's own error, unchanged. Catches a writer that drops lines, joins them, or leaves the
# last one without its line feed, and one that hides the writer's error.
def test_the_hook_log_is_written_one_line_each() raises:
    var out = _Recording()
    write_hook_log(out, UNIT, _captured(_ring(_bytes("one\r\n\ntwo"))))
    assert_equal(out.joined(), _line("one") + "\n" + _line("two") + "\n")
    assert_equal(len(out.texts), 2)
    assert_equal(out.texts[0], _line("one") + "\n")
    assert_equal(out.texts[1], _line("two") + "\n")

    var nothing = _Recording()
    write_hook_log(nothing, UNIT, _captured(Ring()))
    assert_equal(len(nothing.texts), 0)

    var refuses = _Refuses()
    var refused = String()
    var raised = False
    try:
        write_hook_log(refuses, UNIT, _captured(_ring(_bytes("x\n"))))
    except e:
        raised = True
        refused = String(e)
    assert_true(raised)
    assert_equal(refused, "refused")


# Proves a ring that dropped its beginning is logged after the line that says so, and that nothing, or only blank lines, logs
# nothing, whether bytes were dropped or not. Catches a log that says nothing of the bytes the launcher dropped, or that logs
# something for a hook that wrote nothing.
def test_a_cut_log_says_so_and_an_empty_one_logs_nothing() raises:
    var cut = Ring(10)
    var text = _bytes("dropped part\nkept line\n")
    cut.push(Span(text))
    assert_true(cut.cut())
    var logged = hook_log_lines(UNIT, _captured(cut^))
    assert_equal(len(logged), 2)
    assert_equal(logged[0], _line(DROPPED))
    assert_equal(logged[1], _line("kept line"))

    assert_equal(len(hook_log_lines(UNIT, _captured(Ring()))), 0)
    assert_equal(len(hook_log_lines(UNIT, _captured(_ring(_bytes("\n \n"))))), 0)
    var blank_and_cut = Ring(3)
    var lost = _bytes("lost\n \n")
    blank_and_cut.push(Span(lost))
    assert_true(blank_and_cut.cut())
    assert_equal(len(hook_log_lines(UNIT, _captured(blank_and_cut^))), 0)


# Proves the log the host's launcher is given writes without raising and logs the lines of the standard error that is not blank:
# `StderrLog.log` is the writer of `write_hook_log` over the daemon's standard error, and a write that fails is dropped, since the
# step it logs for must not be affected. The bytes go to this test's own standard error. Catches a host log that cannot be called
# on a launcher's step, or that raises into the launcher.
def test_the_hosts_step_log_is_the_stderr_log() raises:
    var captured = _captured(_ring(_bytes("to the journal\n\nand on\n")))
    var lines = hook_log_lines(UNIT, captured)
    assert_equal(len(lines), 2)
    assert_equal(lines[0], _line("to the journal"))
    assert_equal(lines[1], _line("and on"))
    StderrLog().log(UNIT, captured)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
