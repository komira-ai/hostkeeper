# =============================================================================
# test_systemd_spawn_process.mojo -- the real spawner of the systemd step launcher against real child processes: small
# `/bin/sh` scripts stand in for `systemd-run` and `systemctl`, so that the arguments, the environment, the end of the
# input, both output streams and the way a child ended are all seen without a service manager.
# =============================================================================
#
# The port of the behaviour of `SystemdRunProcess` of crates/hostkeeper-steps/src/systemd.rs (lines 330-400). The Rust has no
# test of this spawner by itself (the privileged tests of crates/hostkeeper-privileged run it against systemd, as root); these
# tests are new in the Mojo port, for the code the package's coverage gate measures.
#
# Not ported: the run of the real `systemd-run` and `systemctl` (they need systemd and root; the privileged tests do that).
# Deviations from the Rust: the child's environment is the one entry `LC_ALL=C` (see the header of systemd_spawn), and what a
# program that cannot be started gives is the `IoError` of the errno komira reports.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, chmod, write_atomic
from hostkeeper_steps._text import utf8_lossy
from hostkeeper_steps.capture import Ring
from hostkeeper_steps.step_log import Captured

from hostkeeper_daemon.systemd_command import Program, SYSTEMCTL_PATH, SYSTEMD_RUN
from hostkeeper_daemon.systemd_spawn import CHILD_ENVIRONMENT, SystemdRunProcess
from hostkeeper_daemon_health.testing_scratch import Scratch


# An executable shell script `name` with `body` in the scratch directory; its path.
def _script(scratch: Scratch, name: String, body: String) raises -> String:
    write_atomic(scratch.path, name, ("#!/bin/sh\n" + body + "\n").as_bytes())
    var path = scratch.join(name)
    chmod(path, 0o755)
    return path


# The text of what a stream of a capture kept.
def _text(ring: Ring) -> String:
    var bytes = ring.bytes()
    return utf8_lossy(Span(bytes))


# The spawner over two scripts that each print their own name, their arguments (one a line), the environment they were
# given, whether their input is at its end, and exit with `code`.
def _spawner(scratch: Scratch, code: Int) raises -> SystemdRunProcess:
    var body = (
        'echo "args=$#"; for a in "$@"; do echo "arg:$a"; done; echo "lc=$LC_ALL"; echo "home=${HOME-unset}"; '
        + "cat; echo after-input; echo oops >&2; exit " + String(code)
    )
    var run = _script(scratch, "systemd-run", 'echo "program=run"; ' + body)
    var ctl = _script(scratch, "systemctl", 'echo "program=ctl"; ' + body)
    return SystemdRunProcess(run, ctl)


# Proves the host's spawner runs `/usr/bin/systemd-run` for `Program.SYSTEMD_RUN` and `/usr/bin/systemctl` for
# `Program.SYSTEMCTL`, and a spawner given other files runs those. Catches a spawner that mixes the two programs up or ignores
# the files it was given.
def test_the_spawner_names_the_file_of_each_program() raises:
    var host = SystemdRunProcess.system()
    assert_equal(host.program(Program.SYSTEMD_RUN), String(SYSTEMD_RUN))
    assert_equal(host.program(Program.SYSTEMCTL), String(SYSTEMCTL_PATH))
    assert_equal(host.systemd_run, "/usr/bin/systemd-run")
    assert_equal(host.systemctl, "/usr/bin/systemctl")
    var other = SystemdRunProcess("/x/run", "/x/ctl")
    assert_equal(other.program(Program.SYSTEMD_RUN), "/x/run")
    assert_equal(other.program(Program.SYSTEMCTL), "/x/ctl")


# Proves a spawn runs the file of the program asked for with the arguments in order, the environment `LC_ALL=C` alone (not the
# daemon's), the input at its end, and reads both streams and the exit code. Catches a spawner that runs the wrong program,
# drops or reorders an argument, hands the child the daemon's environment, leaves the input open (the child would hang), or
# loses a stream or the code.
def test_a_spawn_gives_the_child_its_arguments_and_environment_and_reads_both_streams() raises:
    var scratch = Scratch.new("systemd-spawn-args")
    var spawner = _spawner(scratch, 7)
    var args = List[String]()
    args.append("--unit=u")
    args.append("two words")
    args.append("--")
    var run = spawner.spawn(Program.SYSTEMD_RUN, args)
    assert_equal(
        _text(run.stdout),
        "program=run\nargs=3\narg:--unit=u\narg:two words\narg:--\nlc=C\nhome=unset\nafter-input\n",
    )
    assert_equal(_text(run.stderr), "oops\n")
    assert_true(Bool(run.code) and run.code.value() == 7, String(run))
    assert_equal(String(CHILD_ENVIRONMENT), "LC_ALL=C")

    var ctl = spawner.spawn(Program.SYSTEMCTL, List[String]())
    assert_equal(_text(ctl.stdout), "program=ctl\nargs=0\nlc=C\nhome=unset\nafter-input\n")
    _ = scratch^


# Proves a child that writes much to both streams at once is read to its end on both: the 3000 lines on each are all kept, in
# order. Catches a reader that serves one stream first, so that the child blocks on the full pipe of the other.
def test_a_child_that_fills_both_pipes_is_read_to_the_end_of_each() raises:
    var scratch = Scratch.new("systemd-spawn-big")
    var body = (
        "i=0; while [ $i -lt 3000 ]; do printf 'line %05d xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n' $i; "
        + "printf 'err %05d yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\\n' $i >&2; i=$((i+1)); done"
    )
    var spawner = SystemdRunProcess(_script(scratch, "big", body), "/unused")
    var got = spawner.spawn(Program.SYSTEMD_RUN, List[String]())
    var out = String()
    var err = String()
    for i in range(3000):
        var n = String(i)
        var padded = String("0") * (5 - n.byte_length()) + n
        out += "line " + padded + " xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n"
        err += "err " + padded + " yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\n"
    assert_true(_text(got.stdout) == out, "standard output was cut or reordered")
    assert_true(_text(got.stderr) == err, "standard error was cut or reordered")
    assert_true(Bool(got.code) and got.code.value() == 0, String(got))
    _ = scratch^


# Proves a child that has not written anything when it is first looked at is waited for: its late output and its exit code
# are still read. Catches a loop that ends at the first empty read, or that never looks at the pipes again.
def test_a_child_that_writes_late_is_waited_for() raises:
    var scratch = Scratch.new("systemd-spawn-late")
    var spawner = SystemdRunProcess(_script(scratch, "late", "sleep 0.2; echo late; exit 3"), "/unused")
    var got = spawner.spawn(Program.SYSTEMD_RUN, List[String]())
    assert_equal(_text(got.stdout), "late\n")
    assert_true(Bool(got.code) and got.code.value() == 3, String(got))
    _ = scratch^


# Proves a child that a signal ended is reported with no exit code, and what it wrote before is kept. Catches a spawner that
# reads a killed child as one that exited, with a code.
def test_a_child_that_a_signal_ended_has_no_exit_code() raises:
    var scratch = Scratch.new("systemd-spawn-signal")
    var spawner = SystemdRunProcess(_script(scratch, "killed", "echo before; kill -9 $$"), "/unused")
    var got = spawner.spawn(Program.SYSTEMD_RUN, List[String]())
    assert_false(Bool(got.code), String(got))
    assert_equal(_text(got.stdout), "before\n")
    _ = scratch^


# Proves a program that cannot be started is the error of the errno komira reports, `No such file or directory (os error 2)`
# for a file that is not there. Catches a spawner that reads a failed start as an end with no code.
def test_a_program_that_is_not_there_is_an_error_of_its_errno() raises:
    var scratch = Scratch.new("systemd-spawn-missing")
    var spawner = SystemdRunProcess(scratch.join("not-there"), "/unused")
    var failed = False
    try:
        _ = spawner.spawn(Program.SYSTEMD_RUN, List[String]())
    except e:
        failed = True
        assert_equal(String(e), String(IoError.os(2)))
        assert_equal(e.errno, 2)
    assert_true(failed, "the spawn of a missing program did not fail")
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
