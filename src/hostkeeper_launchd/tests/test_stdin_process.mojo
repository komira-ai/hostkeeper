# =============================================================================
# test_stdin_process.mojo -- the runner of a program whose standard input is a pipe: its real runner, `run_ok` and the scripted fake.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/tests/stdin_process.rs. The program is a shell script of the scratch directory; what it saw
# is written to a file or to its standard error, which the test compares whole. The deadline test gives the deadline 0, so no test
# waits for a time (rule T10). Deviations from the Rust: the child's environment is the one variable `PATH`, where the Rust gives
# none (komira reads an empty environment as the parent's).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_launchd.launchctl import OUTPUT_MAX, LaunchctlOutput
from hostkeeper_launchd.stdin_process import FakeStdinRun, StdinCall, StdinError, StdinProcess, run_ok
from hostkeeper_steps._sys import chmod, join, read_file, write_atomic
from hostkeeper_steps.fakes import scratch

comptime STEP = "softwareupdate"
comptime LONG: UInt64 = 60_000


def _input() -> List[UInt8]:
    """What the tests give as input: a password with bytes a shell, an argument list or a log line would treat specially."""
    var out = List[UInt8]()
    for b in "pa ss=word\"$x\\".as_bytes():
        out.append(b)
    out.append(UInt8(1))
    out.append(UInt8(10))
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _words(text: String) -> List[String]:
    var out = List[String]()
    for word in text.split(" "):
        out.append(String(word))
    return out^


def _script(name: String, body: String) raises -> String:
    var dir = scratch(test_tmpdir(), "stdin_process_" + name)
    write_atomic(dir, "program", String("#!/bin/sh\n" + body + "\n").as_bytes())
    var path = join(dir, "program")
    chmod(path, 0o755)
    return path


# Proves the input reaches the child on its standard input alone, closed after it (the child reads to its end), the child's
# arguments are exactly those given and its environment is the one variable. Catches the input going in an argument or the
# environment, a standard input never closed, and the daemon's environment reaching the child.
def test_the_input_reaches_the_child_on_its_standard_input_alone() raises:
    var program = _script(
        "record", 'cat > "$1.in"; echo "args:$# $1 $2" >&2; echo "env:$PATH ${HOME-unset} ${NOTIFY_SOCKET-unset}" >&2'
    )
    var dir = String(program[byte = 0 : program.byte_length() - "/program".byte_length()])
    var sink = join(dir, "seen")
    var args = List[String]()
    args.append(sink)
    args.append("--install")
    var process = StdinProcess(program, LONG)
    var out = process.run(STEP, args, _input())
    assert_equal(out.code.value(), 0)
    assert_equal(out.stderr_text(), "args:2 " + sink + " --install\nenv:/usr/bin:/bin:/usr/sbin:/sbin unset unset\n")
    assert_equal(String(unsafe_from_utf8=Span(read_file(sink + ".in"))), String(unsafe_from_utf8=Span(_input())))
    assert_equal(process.program(), program)


# Proves a failed run's error is the step and the exit code alone, as text, while the output the error drops did hold the input.
# Catches an error that holds the input, the arguments or what the child wrote.
def test_a_failed_run_is_named_by_its_step_and_exit_code_alone() raises:
    var process = StdinProcess(_script("echo", "tee /dev/stderr; exit 3"), LONG)
    var args = _words("--install")
    var out = process.run(STEP, args, _input())
    assert_equal(len(out.stderr), len(_input()))
    assert_equal(out.stderr[0], _input()[0])
    var failure = StdinError.spawn("none", "no error")
    try:
        _ = run_ok(process, STEP, args, _input())
    except e:
        failure = e^
    assert_equal(failure, StdinError.exit(STEP, 3))
    assert_equal(String(failure), "softwareupdate: the program exited with code 3")


# Proves a run ended by a signal has no exit code and `run_ok` says so. Catches a signal taken for a success or for a code.
def test_a_child_ended_by_a_signal_has_no_exit_code() raises:
    var process = StdinProcess(_script("signal", "kill -9 $$"), LONG)
    var failure = StdinError.spawn("none", "no error")
    try:
        _ = run_ok(process, STEP, _words("--install"), _input())
    except e:
        failure = e^
    assert_equal(String(failure), "softwareupdate: the program ended without an exit code")


# Proves a child's output is cut to the cap in both streams. Catches output kept past the cap, or a child stalled on a full pipe.
def test_a_child_printing_past_the_cap_is_cut_to_it() raises:
    var process = StdinProcess(
        _script("cap", "head -c 200000 /dev/zero | tr '\\0' 'x' >&2; head -c 200000 /dev/zero | tr '\\0' 'y'"), LONG
    )
    var out = process.run(STEP, _words("--install"), _input())
    assert_equal(len(out.stdout), OUTPUT_MAX)
    assert_equal(len(out.stderr), OUTPUT_MAX)
    assert_equal(out.stdout[0], UInt8(ord("y")))
    assert_equal(out.stderr[OUTPUT_MAX - 1], UInt8(ord("x")))


# Proves the runner does not wait for a child to take its input: the child reads none of an input far larger than a pipe holds
# and exits, and the run ends with that exit. Catches a write that holds the run past the child's end.
def test_a_child_that_never_reads_its_input_still_ends_the_run() raises:
    var input = List[UInt8]()
    for _ in range(4 * 1024 * 1024):
        input.append(UInt8(ord("p")))
    var process = StdinProcess(_script("unread", "echo left >&2; exit 0"), LONG)
    var out = process.run(STEP, _words("--install"), input)
    assert_equal(out.code.value(), 0)
    assert_equal(out.stderr_text(), "left\n")


# Proves a child still running at its deadline is killed and the run is an error naming the step alone. Catches a child that never
# ends holding the daemon.
def test_a_child_that_never_ends_is_killed_at_its_deadline() raises:
    var process = StdinProcess(_script("never", "sleep 60"), UInt64(0))
    var failure = StdinError.spawn("none", "no error")
    try:
        _ = process.run(STEP, _words("--install"), _input())
    except e:
        failure = e^
    assert_equal(failure, StdinError.timed_out(STEP))
    assert_equal(
        String(failure), "softwareupdate: the program did not finish within its deadline and was killed"
    )


# Proves a program that cannot start is a spawn error naming the step and the system's reason, and nothing else. Catches a missing
# program reported as a run, or an error that says more than the step.
def test_a_program_that_does_not_exist_is_a_spawn_error() raises:
    var dir = scratch(test_tmpdir(), "stdin_process_missing")
    var process = StdinProcess(join(dir, "no-such-program"), LONG)
    var failure = StdinError.timed_out("none")
    try:
        _ = process.run(STEP, _words("--install"), _input())
    except e:
        failure = e^
    assert_true(String(failure).startswith("softwareupdate: the program could not be started: "))
    assert_equal(process.program(), join(dir, "no-such-program"))


# Proves `run_ok` gives a success back whole. Catches `run_ok` refusing a success or changing its output.
def test_run_ok_gives_a_success_back_whole() raises:
    var fake = FakeStdinRun()
    fake.then(_words("--list"), LaunchctlOutput.success("listed\n"))
    var out = run_ok(fake, STEP, _words("--list"), _input())
    assert_equal(out.stdout_text(), "listed\n")


# Proves `run_ok` passes an error of the run on as it is. Catches an error of the run turned into another.
def test_run_ok_passes_a_run_error_on() raises:
    var fake = FakeStdinRun()
    fake.then_error(_words("--list"), StdinError.timed_out(STEP))
    var failure = StdinError.spawn("none", "no error")
    try:
        _ = run_ok(fake, STEP, _words("--list"), _input())
    except e:
        failure = e^
    assert_equal(failure, StdinError.timed_out(STEP))


# Proves the fake gives each answer once, in order, and keeps each call with its input. Catches an answer given twice, out of
# order or for other arguments, and a call not kept.
def test_the_fake_gives_each_answer_once_in_order_and_keeps_each_call() raises:
    var fake = FakeStdinRun()
    var kept = fake.copy()
    var args = _words("--install")
    fake.then(args, LaunchctlOutput.exit(1, "first"))
    fake.then(args, LaunchctlOutput.success("second"))
    assert_equal(fake.run(STEP, args, _bytes("one")).stderr_text(), "first")
    assert_equal(fake.run(STEP, args, _bytes("two")).stdout_text(), "second")
    var failure = StdinError.timed_out("none")
    try:
        _ = fake.run("other", args, _bytes("three"))
    except e:
        failure = e^
    assert_equal(failure, StdinError.spawn("other", "the fake has no answer"))
    try:
        _ = fake.run("other", List[String](), List[UInt8]())
    except e:
        failure = e^
    assert_equal(failure, StdinError.spawn("other", "the fake has no answer"))
    var calls = kept.calls()
    assert_equal(len(calls), 4)
    assert_equal(calls[0].step, STEP)
    assert_equal(calls[0].args, args)
    assert_equal(String(unsafe_from_utf8=Span(calls[0].input)), "one")
    assert_equal(String(unsafe_from_utf8=Span(calls[1].input)), "two")
    assert_equal(calls[2].step, "other")
    assert_equal(len(calls[3].args), 0)


# Proves a written call withholds its input: the length alone is shown. Catches a password in a log line or a failure text.
def test_a_written_call_withholds_its_input() raises:
    var call = StdinCall(STEP, _words("--install"), _bytes("pw\n"))
    assert_equal(
        String(call), 'StdinCall { step: "softwareupdate", args: ["--install"], input: <3 bytes withheld> }'
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
