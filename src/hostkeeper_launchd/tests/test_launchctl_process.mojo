# =============================================================================
# test_launchctl_process.mojo -- the real `launchctl` runner: a child process with both streams kept to a cap, an environment of
# its own and a deadline.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/tests/launchctl_process.rs. The program is a shell script of the scratch directory in
# the place of `launchctl`. The deadline test gives the deadline 0: the script would run for a minute, and ends at the first
# look, so no test waits for a time. Deviations from the Rust: the child's environment is the one variable `PATH`, where the Rust
# gives none (komira reads an empty environment as the parent's own).
# =============================================================================

from runtime_paths import test_tmpdir
from std.sys import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_launchd.label import Label
from hostkeeper_launchd.launchctl import (
    LAUNCHCTL,
    OUTPUT_MAX,
    JobStatus,
    LaunchctlError,
    LaunchctlProcess,
    print_job,
)
from hostkeeper_steps._sys import chmod, join, write_atomic
from hostkeeper_steps.fakes import scratch


def _script(name: String, body: String) raises -> String:
    var dir = scratch(test_tmpdir(), "launchd_process_" + name)
    write_atomic(dir, "launchctl", String("#!/bin/sh\n" + body + "\n").as_bytes())
    var path = join(dir, "launchctl")
    chmod(path, 0o755)
    return path


def _words(text: String) -> List[String]:
    var out = List[String]()
    for word in text.split(" "):
        out.append(String(word))
    return out^


# Proves the runner gives the exit code and both streams, and passes its arguments as they are. Catches a stream swapped, or a
# code lost.
def test_the_runner_gives_the_exit_and_both_streams() raises:
    var runner = LaunchctlProcess(_script("streams", 'echo "out $1 $2"; echo "err" >&2; exit 3'), UInt64(60_000))
    var out = runner.run(_words("print system/x"))
    assert_equal(out.code.value(), 3)
    assert_equal(out.stdout_text(), "out print system/x\n")
    assert_equal(out.stderr_text(), "err\n")


# Proves the child's environment is the one variable the runner gives and nothing of the daemon's. Catches the daemon's
# environment (its notify socket, a token) handed to launchctl.
def test_the_child_has_an_environment_of_its_own() raises:
    var runner = LaunchctlProcess(
        _script("env", 'echo "$PATH"; echo "${HOME-unset} ${USER-unset} ${NOTIFY_SOCKET-unset} ${TMPDIR-unset}"'),
        UInt64(60_000),
    )
    var out = runner.run(_words("print x"))
    assert_equal(out.stdout_text(), "/usr/bin:/bin:/usr/sbin:/sbin\nunset unset unset unset\n")


# Proves what a child writes past the cap is dropped, the first bytes kept, and the child still ends. Catches a pipe that stalls
# a chatty child, or a cap that is not applied.
def test_output_is_capped() raises:
    var runner = LaunchctlProcess(
        _script("cap", "head -c 200000 /dev/zero | tr '\\0' 'a'; head -c 200000 /dev/zero | tr '\\0' 'b' >&2"),
        UInt64(60_000),
    )
    var out = runner.run(_words("print x"))
    assert_equal(len(out.stdout), OUTPUT_MAX)
    assert_equal(len(out.stderr), OUTPUT_MAX)
    assert_equal(out.stdout[0], UInt8(ord("a")))
    assert_equal(out.stderr[OUTPUT_MAX - 1], UInt8(ord("b")))


# Proves a child that ends by a signal has no exit code. Catches a signal read as a code.
def test_a_child_ended_by_a_signal_has_no_exit_code() raises:
    var runner = LaunchctlProcess(_script("signal", "kill -9 $$"), UInt64(60_000))
    var out = runner.run(_words("print x"))
    assert_true(not out.code)


# Proves a child still running at its deadline is killed and the run is a timeout naming the arguments. Catches a launchctl
# that hangs the daemon.
def test_a_child_that_passes_its_deadline_is_killed() raises:
    var runner = LaunchctlProcess(_script("deadline", "sleep 60"), UInt64(0))
    var failure = LaunchctlError.spawn("none", "no error")
    try:
        _ = runner.run(_words("bootout system/x"))
    except e:
        failure = e^
    assert_equal(String(failure), "launchctl bootout system/x did not finish within its deadline and was killed")


# Proves a program that is not there is a spawn error naming the arguments and the system's words. Catches an error that does
# not say what could not run.
def test_a_missing_program_is_a_spawn_error() raises:
    var dir = scratch(test_tmpdir(), "launchd_process_missing")
    var runner = LaunchctlProcess(join(dir, "no-launchctl"), UInt64(60_000))
    var failure = LaunchctlError.timed_out("none")
    try:
        _ = runner.run(_words("print system/x"))
    except e:
        failure = e^
    assert_true(String(failure).startswith("cannot run launchctl print system/x: "))
    assert_equal(runner.program(), join(dir, "no-launchctl"))


# Proves the system runner is `/bin/launchctl`; on a Mac it reads a label no job has as not loaded, and elsewhere it cannot run
# the program. Catches a system runner that is not the host's launchctl.
def test_the_system_runner_is_the_hosts_launchctl() raises:
    var runner = LaunchctlProcess.system(UInt64(60_000))
    assert_equal(runner.program(), LAUNCHCTL)
    assert_equal(LAUNCHCTL, "/bin/launchctl")
    comptime if CompilationTarget.is_macos():
        var status = print_job(runner, Label.parse("dev.hostkeeper.no-such-job-in-the-tests"))
        assert_true(not status.is_loaded)
    else:
        var failed = False
        var label = Label.parse("dev.hostkeeper.no-such-job-in-the-tests")
        try:
            _ = print_job(runner, label)
        except e:
            failed = String(e).startswith("cannot run launchctl print system/")
        assert_true(failed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
