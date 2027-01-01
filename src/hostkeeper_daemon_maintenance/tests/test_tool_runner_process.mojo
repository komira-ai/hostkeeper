# =============================================================================
# test_tool_runner_process.mojo -- `ProcessToolRunner` run on host programs: an exit code, a program that does not exist, the cut of
# a tool's output, a tool ended by a signal, a tool killed at its deadline, and `run_capped`, which refuses a standard output that
# reached its bound.
# =============================================================================
#
# New in the Mojo port: the Rust process runner of the launchctl seam (crates/hostkeeper-launchd) is exercised on a Mac, so no
# Rust test is ported here. These tests run true and false (in /bin; a Mac keeps them in /usr/bin) and /bin/sh (scripts written into the scratch directory) through
# komira's `supervisor.run_with_timeout`, which `ProcessToolRunner` calls; no live service is touched.
#
# Deviations from the Rust: none to port. A deadline of 0 is judged at the first look, so the tool that never ends by itself is
# always judged timed out whatever the speed of the host; the cases that must end by themselves are given 60 seconds, and no test
# asserts how long anything took.
#
# Not ported: the check that the killed process group is gone (it would need the group's id, which the runner does not return).
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_steps._sys import chmod, join, remove_tree, write_atomic
from hostkeeper_steps.fakes import scratch as make_scratch

from hostkeeper_daemon_maintenance.tool_runner import OUTPUT_MAX, ProcessToolRunner, ToolFailure

comptime _SECS: UInt64 = 60
"""The deadline of a run that must end by itself."""


struct Scratch(Movable):
    """A directory `name` below the test's temporary directory, empty at `new` and removed with what is below it when dropped (the
    DM package cannot import the daemon's `testing_scratch`)."""

    var path: String

    def __init__(out self, var path: String):
        self.path = path^

    @staticmethod
    def new(name: String) raises -> Self:
        return Self(make_scratch(test_tmpdir(), name))

    def join(self, name: String) -> String:
        return join(self.path, name)

    def __deinit__(deinit self):
        try:
            remove_tree(self.path)
        except:
            pass


def _script(scratch: Scratch, name: String, body: String) raises -> String:
    """A script `name` of the scratch directory running `body` under /bin/sh, mode 0700."""
    write_atomic(scratch.path, name, ("#!/bin/sh\n" + body + "\n").as_bytes())
    var path = scratch.join(name)
    chmod(path, 448)
    return path


def _program(linux: String, macos: String) -> String:
    """The path of a stock program on this platform: a Mac keeps `true` and `false` in `/usr/bin`, Linux in `/bin`."""
    comptime if CompilationTarget.is_macos():
        return macos
    else:
        return linux


# Proves a program that exits 0 ends with code 0 and wrote nothing. Catches a run that reports a failure or output for a success.
def test_a_program_that_exits_zero_ends_with_code_zero_and_no_output() raises:
    var out = ProcessToolRunner().run(_program("/bin/true", "/usr/bin/true"), List[String](), _SECS)
    assert_true(out.code)
    assert_equal(out.code.value(), 0)
    assert_equal(len(out.stdout), 0)
    assert_equal(len(out.stderr), 0)


# Proves a program that exits 1 ends with code 1, not with a failure of the runner. Catches a nonzero exit read as a spawn failure.
def test_a_program_that_exits_one_ends_with_code_one() raises:
    var out = ProcessToolRunner().run(_program("/bin/false", "/usr/bin/false"), List[String](), _SECS)
    assert_true(out.code)
    assert_equal(out.code.value(), 1)


# Proves a program that does not exist is a spawn failure whose text names the system's reason, `No such file or directory (os
# error 2)`, and not a timeout. Catches a missing program that reads as an exit code or as a deadline.
def test_a_program_that_does_not_exist_is_a_spawn_failure() raises:
    var scratch = Scratch.new("tool_runner_process_missing")
    var path = scratch.join("no-such-program")
    var kind = -1
    var why = String()
    try:
        _ = ProcessToolRunner().run(path, List[String](), _SECS)
    except f:
        kind = f.kind
        why = f.why.copy()
    assert_equal(kind, ToolFailure.SPAWN)
    assert_equal(why, "No such file or directory (os error 2)")
    _ = scratch^


# Proves the arguments reach the program and its output comes back byte for byte: `echo` of two words writes them and a newline
# to standard output, and a word written to standard error comes back apart from it. Catches arguments dropped and streams mixed.
def test_the_arguments_and_the_two_streams_come_back_apart() raises:
    var scratch = Scratch.new("tool_runner_process_streams")
    var path = _script(scratch, "say", 'echo "$1 $2"\necho oops >&2')
    var args = List[String]()
    args.append("one")
    args.append("two")
    var out = ProcessToolRunner().run(path, args, _SECS)
    assert_equal(out.code.value(), 0)
    assert_equal(out.stdout_text(), "one two\n")
    assert_equal(out.stderr_text(), "oops\n")
    _ = scratch^


# Proves a tool that writes more than OUTPUT_MAX bytes to each stream has each kept to exactly OUTPUT_MAX bytes, and ends with its
# own code. Catches an output kept whole (unbounded memory) or cut short of the limit.
def test_output_past_the_limit_is_kept_to_exactly_the_limit() raises:
    var scratch = Scratch.new("tool_runner_process_cap")
    var more = String(OUTPUT_MAX + 5000)
    var path = _script(scratch, "loud", "head -c " + more + " /dev/zero\nhead -c " + more + " /dev/zero >&2\nexit 3")
    var out = ProcessToolRunner().run(path, List[String](), _SECS)
    assert_equal(out.code.value(), 3)
    assert_equal(len(out.stdout), OUTPUT_MAX)
    assert_equal(len(out.stderr), OUTPUT_MAX)
    _ = scratch^


# Proves a tool that kills itself with SIGKILL ends with no exit code (and is not a failure of the runner). Catches a signal read
# as exit code 0 or as a negative code.
def test_a_tool_ended_by_a_signal_has_no_exit_code() raises:
    var scratch = Scratch.new("tool_runner_process_signal")
    var path = _script(scratch, "die", "kill -9 $$")
    var out = ProcessToolRunner().run(path, List[String](), _SECS)
    assert_false(out.code)
    _ = scratch^


# Proves a tool that never ends by itself, run with a deadline of 0 seconds, is the failure `TIMED_OUT` with no reason text of its
# own, and the run returns (the tool is killed). Catches a deadline that is not enforced, which would block for an hour.
def test_a_tool_that_never_ends_is_killed_at_its_deadline() raises:
    var scratch = Scratch.new("tool_runner_process_deadline")
    var path = _script(scratch, "forever", "exec /bin/sleep 3600")
    var kind = -1
    var why = String("unset")
    try:
        _ = ProcessToolRunner().run(path, List[String](), 0)
    except f:
        kind = f.kind
        why = f.why.copy()
    assert_equal(kind, ToolFailure.TIMED_OUT)
    assert_equal(why, "")
    _ = scratch^


# Proves `run_capped` returns the whole output of a tool that wrote less than the bound it was given, byte for byte, with the tool's
# own code. Catches a capped run that cuts or refuses an output under the bound.
def test_a_capped_run_returns_an_output_under_its_bound_whole() raises:
    var scratch = Scratch.new("tool_runner_process_capped_under")
    var path = _script(scratch, "small", "head -c 99 /dev/zero | tr '\\000' 'x'\nexit 4")
    var out = ProcessToolRunner().run_capped(path, List[String](), _SECS, 100)
    assert_equal(out.code.value(), 4)
    assert_equal(len(out.stdout), 99)
    assert_equal(out.stdout_text(), String("x") * 99)
    _ = scratch^


# Proves `run_capped` refuses, with a spawn failure naming the bound, a tool whose standard output reached the bound (it may have
# been cut), where `run` would return the cut output. Catches a listing parsed from half an output.
def test_a_capped_run_refuses_an_output_that_reached_its_bound() raises:
    var scratch = Scratch.new("tool_runner_process_capped_over")
    var path = _script(scratch, "big", "head -c 500 /dev/zero | tr '\\000' 'x'")
    var kind = -1
    var why = String()
    try:
        _ = ProcessToolRunner().run_capped(path, List[String](), _SECS, 100)
    except f:
        kind = f.kind
        why = f.why.copy()
    assert_equal(kind, ToolFailure.SPAWN)
    assert_equal(why, "the output was longer than 100 bytes")
    _ = scratch^


# Proves a standard error that reached the bound does not refuse the run: only the standard output is the listing. Catches a refusal
# on the stream nobody parses.
def test_a_capped_run_does_not_refuse_a_long_standard_error() raises:
    var scratch = Scratch.new("tool_runner_process_capped_stderr")
    var path = _script(scratch, "noisy", "echo ok\nhead -c 500 /dev/zero >&2")
    var out = ProcessToolRunner().run_capped(path, List[String](), _SECS, 100)
    assert_equal(out.stdout_text(), "ok\n")
    assert_equal(out.code.value(), 0)
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
