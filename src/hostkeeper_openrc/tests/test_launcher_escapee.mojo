# =============================================================================
# test_launcher_escapee.mojo -- a descendant of a step that left the step's process group holds the step's output pipes open;
# the launcher waits for them only as long as its reader grace.
# =============================================================================
#
# The port of a_descendant_that_left_the_group_holds_the_pipe_open_only_for_the_grace and its helper escapee_helper, of
# crates/hostkeeper-openrc/tests/launcher.rs.
#
# The test binary is its own helper, as the Rust test binary is: the step's script runs this binary again with the arguments
# `escapee <hold> <ready> [quiet]`, and its `main` looks at them before it runs the suite. In that run it starts `/bin/sh` in a session
# of its own (komira's `LaunchedChild` with `Launch.set_new_session()`), on the step's own standard input, output and error, so
# that the shell holds the step's pipes, and the shell waits for a writer of the FIFO `<hold>`; the helper then writes the
# shell's process id to `<ready>` and ends. In Rust the helper itself waits on the FIFO, and the test reads its pid from the
# step; here the process that holds the pipes is the shell the helper started, and its pid is what `<ready>` holds, which is
# the process the test checks is still there.
#
# The step runs with an empty environment, so the script gives the helper the test's library search path (the Mojo test
# binary is not static, as the Rust one is) and runs it in the foreground: it ends at once, and the script says its exit code.
#
# The first test runs with a reader grace of 0, so the launcher ends the run at once when the leader has ended and its group
# is killed; the second runs with a grace of 100 milliseconds (New in the Mojo port: the Rust test has the first alone), where
# the launcher waits on the pipes until the grace is over, once with the escapee holding both pipes and once, with `quiet`,
# holding the standard error alone. Each asserts what the run gave and that the escapee is alive: no time is read or asserted.
# =============================================================================

from runtime_paths import test_tmpdir
from std.os import getenv
from std.sys import argv, exit
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from supervisor import ChildSpec, ChildStdio, Launch, LaunchedChild

from hostkeeper_openrc.testing import Rig, UNIT, gone, name_of, parent_of, pid_in, secs, step_call, wait_gone
from hostkeeper_steps._sys import mkfifo, readlink, write_atomic

comptime _ESCAPEE = "escapee"
"""The first argument of the binary run as its own helper."""


def _escapee(hold: String, ready: String, quiet: Bool) raises -> Int:
    """The helper: starts a shell in a session of its own, on this process's standard streams, that waits for a writer of the
    FIFO `hold`, and says the shell's pid in `ready`; a `quiet` shell closes its standard output first, so that it holds the
    step's standard error pipe alone. Returns the exit code of the helper."""
    var spec = ChildSpec("/bin/sh")
    spec.with_arg("-c")
    var closing = String()
    if quiet:
        closing = "exec 1>&-; "
    spec.with_arg(closing + "read x < '" + hold + "'")
    var launch = Launch(ChildStdio(Int32(0), Int32(1), Int32(2)))
    launch.set_new_session()
    var child = LaunchedChild()
    var pid = child.spawn(spec, launch)
    if pid <= Int32(0):
        return 1
    write_atomic(parent_of(ready), name_of(ready), (String(Int(pid)) + "\n").as_bytes())
    return 0


def _run_with_escapee(name: String, grace_ms: UInt64, quiet: Bool) raises:
    """Runs a step whose leader ends while an escapee holds its pipes, under the reader grace `grace_ms`, and holds the run to
    what it must give: the leader's code and last line, with the escapee still there; then lets the escapee go."""
    var rig = Rig.new_with(test_tmpdir(), name, 1, Optional[UInt64](grace_ms), Optional[String]())
    var hold = rig.path("hold")
    mkfifo(hold, 0o600)
    var ready = rig.path("ready")
    var exe = readlink("/proc/self/exe")
    var helper_args = " '" + hold + "' '" + ready + "'"
    if quiet:
        helper_args += " quiet"
    var hook = rig.script(
        "hook",
        "LD_LIBRARY_PATH='"
        + getenv("LD_LIBRARY_PATH")
        + "' '"
        + exe
        + "' "
        + _ESCAPEE
        + helper_args
        + "\necho \"leader-done $?\"",
    )
    var got = rig.launcher.run(step_call(hook, UNIT, secs(1000)))
    # The step ended, and the launcher did not wait for the pipe the escapee holds.
    var said = String(exe)
    for i in range(len(got.stderr_tail)):
        said += " | " + got.stderr_tail[i]
    assert_equal(got.last_line.or_else(String("(no last line)")), "leader-done 0", said)
    assert_equal(got.code.value(), 0)
    # The group's kill did not reach it.
    var escapee = pid_in(ready)
    assert_false(gone(escapee))
    # Let it go; the writer's open and close end its read.
    with open(hold, "w") as f:
        pass
    wait_gone(escapee)


# Proves a descendant that left the step's group holds the pipe open only for the grace: with a reader grace of 0 the run of a
# step whose leader ends while an escapee holds its output pipes returns at once with the leader's code, the escapee is still
# there (the kill of the group did not reach it), and it ends when it is let go. Catches a launcher that waits for the pipes
# to end, which a descendant can hold for ever, and one that kills what left the group.
def test_a_descendant_that_left_the_group_holds_the_pipe_open_only_for_the_grace() raises:
    _run_with_escapee("escapee", UInt64(0), False)


# Proves the same with a reader grace that is not 0: the launcher reads what is left of the pipes until they end or the grace
# has passed, waits on the pipes the escapee holds, and returns the leader's exit when the grace is over, whichever of the two
# pipes it holds (both, or the standard error alone once the standard output has reached its end). The outcome is the same
# however long the grace has run. Catches a launcher that waits for a pipe a descendant holds for ever, one that loses what the
# leader printed when it stops waiting, and one that waits on an end of stream as on a pipe that is open.
def test_a_descendant_holding_the_pipes_is_waited_for_until_the_grace_is_over() raises:
    _run_with_escapee("escapee-grace", UInt64(100), False)
    _run_with_escapee("escapee-grace-quiet", UInt64(100), True)


def main() raises:
    var args = argv()
    if (len(args) == 4 or len(args) == 5) and String(args[1]) == _ESCAPEE:
        exit(_escapee(String(args[2]), String(args[3]), len(args) == 5))
    TestSuite.discover_tests[__functions_in_module()]().run()
