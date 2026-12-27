# =============================================================================
# test_gh_runner.mojo -- `SystemRunner`, the runner of a host: a child process run through komira's supervisor with no input, a
# closed environment, its standard output and standard error each kept (the first `STDERR_BYTES`), polled on the injected
# clock and killed at the deadline.
# =============================================================================
#
# The port of the `a_child_*`, `a_program_that_does_not_exist_cannot_be_started`, `a_missing_working_directory_is_an_error` and
# `a_deadline_that_*` tests of crates/hostkeeper-package/src/gh_tests.rs, with the same names. Rust starts its own test binary as
# the child (`--list`, a bad flag, an ignored test that parks); here the child is a script written into a scratch directory of
# its own, as the Rust verifier's `gh` is a program the daemon installed: no real `gh`, and no program of the host but `sh`,
# `echo`, `head`, `tr`, `pwd` and `sleep`. The child's directory is another scratch directory, so that "nothing is left in the
# working directory" is a statement about the whole directory, not only about the Rust `.fetch-` staging files (komira's
# supervisor keeps output on pipes: the Mojo runner makes no staging file, and leaves none).
#
# Rust's `FakeClock::yielding` is `hostkeeper_steps.fakes.FakeClock`: the runner's one-second sleeps on it move it and wait for
# nothing, so a deadline a few seconds ahead is reached by a few polls, and `slept()` says how often the runner slept. A child
# that must still be running at the deadline is `exec sleep 600`, which only the kill ends.
#
# New in the Mojo port: the output cap (a child that writes more than the cap to each stream is not blocked and keeps the first
# `STDERR_BYTES` of each), the arguments, the closed environment and the working directory the child is started with.
# =============================================================================

from runtime_paths import test_tmpdir
from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_package.fakes import stamp_at
from hostkeeper_package.gh import STDERR_BYTES, EnvVar, Ran, Spawn, SystemRunner
from hostkeeper_package._sys import IoError, chmod, join, list_names, real_path, write_atomic
from hostkeeper_steps.clock import BootId, BootIdError, Stamp, StepClock
from hostkeeper_steps.fakes import FakeClock, scratch

comptime FAR = UInt64(1000000000)
"""Seconds ahead of the clock for a deadline that is not reached."""


def _script(bin: String, name: String, body: String) raises -> String:
    """An executable `sh` script `name` with `body` in the directory `bin`; its path."""
    var text = "#!/bin/sh\n" + body + "\n"
    write_atomic(bin, name, text.as_bytes())
    var path = join(bin, name)
    chmod(path, 0o755)
    return path^


def _spawn(program: String, cwd: String, deadline_stamp: Stamp) -> Spawn:
    return Spawn(program, List[String](), List[EnvVar](), cwd, deadline_stamp.copy())


def _text(bytes: List[UInt8]) -> String:
    var out = String()
    for i in range(len(bytes)):
        out += chr(Int(bytes[i]))
    return out^


def _no_staging(dir: String) raises:
    """Nothing is left in `dir`: no staging file and nothing else."""
    var names = list_names(dir)
    for i in range(len(names)):
        assert_false(names[i].startswith(".fetch-"), names[i])
    assert_equal(len(names), 0)


struct _Looks(Movable):
    var count: Int

    def __init__(out self):
        self.count = 0


struct _PassesAfterOneLook(StepClock, Copyable, Movable):
    """A clock that reads 1000 the first time it is looked at and 2000 ever after: the deadline passes between the check before
    the start and the first poll."""

    var inner: FakeClock
    var looks: ArcPointer[_Looks]

    def __init__(out self, var inner: FakeClock):
        self.inner = inner^
        self.looks = ArcPointer[_Looks](_Looks())

    def mono_secs(self) -> UInt64:
        var seen = self.looks[].count
        self.looks[].count += 1
        if seen == 0:
            return 1000
        return 2000

    def boot_id(self) raises BootIdError -> BootId:
        return self.inner.boot_id()

    def sleep_secs(self, secs: UInt64):
        self.inner.sleep_secs(secs)


# Proves a child that exits by itself is reported with its exit code, not timed out, and leaves nothing in its working
# directory. Catches a run that waits for the deadline, loses the code, or leaves a file behind.
def test_a_child_that_exits_is_reported_with_its_code_and_leaves_no_staging_file() raises:
    var bin = scratch(test_tmpdir(), "gh_run_exit_bin")
    var dir = scratch(test_tmpdir(), "gh_run_exit")
    var clock = FakeClock()
    var runner = SystemRunner(clock.copy())
    var ran = runner.run(_spawn(_script(bin, "child", "exit 7"), dir, stamp_at(clock, clock.mono_secs() + FAR)))
    assert_equal(ran.code.value(), 7)
    assert_false(ran.timed_out)
    _no_staging(dir)


# Proves a child's standard output is kept in `Ran.stdout`, apart from its standard error in `Ran.stderr`, and nothing is left in
# the working directory. Catches the two streams mixed, or one of them lost.
def test_a_childs_standard_output_is_kept() raises:
    var bin = scratch(test_tmpdir(), "gh_run_stdout_bin")
    var dir = scratch(test_tmpdir(), "gh_run_stdout")
    var clock = FakeClock()
    var runner = SystemRunner(clock.copy())
    var child = _script(bin, "child", "echo out-text\necho err-text >&2")
    var ran = runner.run(_spawn(child, dir, stamp_at(clock, clock.mono_secs() + FAR)))
    assert_equal(ran.code.value(), 0)
    assert_equal(_text(ran.stdout), "out-text\n")
    assert_equal(_text(ran.stderr), "err-text\n")
    _no_staging(dir)


# Proves a child that fails keeps its standard error and a non-zero code. Catches standard error not being captured or a failure
# reported as success.
def test_a_child_that_fails_has_its_standard_error_kept() raises:
    var bin = scratch(test_tmpdir(), "gh_run_fail_bin")
    var dir = scratch(test_tmpdir(), "gh_run_fail")
    var clock = FakeClock()
    var runner = SystemRunner(clock.copy())
    var child = _script(bin, "child", "echo 'gh: no attestation' >&2\nexit 1")
    var ran = runner.run(_spawn(child, dir, stamp_at(clock, clock.mono_secs() + FAR)))
    assert_false(ran.timed_out)
    assert_equal(ran.code.value(), 1)
    assert_equal(_text(ran.stderr), "gh: no attestation\n")
    assert_equal(len(ran.stdout), 0)
    _no_staging(dir)


# Proves a child still running at the deadline is killed and reported as timed out with no exit code, after the runner slept on
# the injected clock, and leaves nothing in its working directory. Catches a child left running, a timeout reported with a code,
# and a loop that never sleeps.
def test_a_child_still_running_at_the_deadline_is_killed() raises:
    var bin = scratch(test_tmpdir(), "gh_run_kill_bin")
    var dir = scratch(test_tmpdir(), "gh_run_kill")
    var clock = FakeClock()
    var runner = SystemRunner(clock.copy())
    var child = _script(bin, "child", "exec sleep 600")
    var ran = runner.run(_spawn(child, dir, stamp_at(clock, clock.mono_secs() + 3)))
    assert_false(Bool(ran.code))
    assert_true(ran.timed_out)
    var slept = clock.slept()
    assert_true(len(slept) >= 1)
    for i in range(len(slept)):
        assert_equal(slept[i], UInt64(1))
    _no_staging(dir)


# Proves a program that does not exist is an error of kind not found, and nothing is left in the working directory. Catches a
# start failure reported as a finished run.
def test_a_program_that_does_not_exist_cannot_be_started() raises:
    var dir = scratch(test_tmpdir(), "gh_run_missing")
    var clock = FakeClock()
    var runner = SystemRunner(clock.copy())
    var failure = Optional[IoError]()
    try:
        _ = runner.run(_spawn(join(dir, "no-such-program"), dir, stamp_at(clock, clock.mono_secs() + 200)))
    except e:
        failure = Optional[IoError](e.copy())
    assert_true(Bool(failure))
    assert_equal(failure.value().kind, IoError.NOT_FOUND)
    _no_staging(dir)


# Proves a working directory that does not exist stops the run before the child does anything: not found. Catches a start in the
# wrong directory.
def test_a_missing_working_directory_is_an_error() raises:
    var bin = scratch(test_tmpdir(), "gh_run_nocwd_bin")
    var dir = scratch(test_tmpdir(), "gh_run_nocwd")
    var clock = FakeClock()
    var runner = SystemRunner(clock.copy())
    var marker = join(dir, "marker")
    var child = _script(bin, "child", "echo ran > '" + marker + "'")
    var failure = Optional[IoError]()
    try:
        _ = runner.run(_spawn(child, join(dir, "absent"), stamp_at(clock, clock.mono_secs() + 200)))
    except e:
        failure = Optional[IoError](e.copy())
    assert_true(Bool(failure))
    assert_equal(failure.value().kind, IoError.NOT_FOUND)
    assert_equal(len(list_names(dir)), 0)


# Proves a deadline that has passed before the start is a timeout without anything started: the program does not exist, yet no
# start error comes back, the runner did not sleep and nothing is left in the working directory. The deadline at the clock, one
# before it and zero are each past. Catches a child spawned (or a file made) after the deadline.
def test_a_deadline_that_has_passed_before_the_start_starts_nothing() raises:
    var dir = scratch(test_tmpdir(), "gh_run_expired")
    var clock = FakeClock()
    var runner = SystemRunner(clock.copy())
    var deadlines = List[UInt64]()
    deadlines.append(clock.mono_secs())
    deadlines.append(clock.mono_secs() - 1)
    deadlines.append(0)
    for i in range(len(deadlines)):
        var ran = runner.run(_spawn(join(dir, "no-such-program"), dir, stamp_at(clock, deadlines[i])))
        assert_false(Bool(ran.code))
        assert_true(ran.timed_out)
        assert_equal(len(ran.stderr), 0)
        assert_equal(len(ran.stdout), 0)
    assert_equal(len(clock.slept()), 0)
    assert_equal(len(list_names(dir)), 0)


# Proves a deadline that passes after the start but before the first poll wins over a child that exits at once: the run is a
# timeout with no exit code. Catches an exit observed at or after the deadline being taken for an answer in time.
def test_a_deadline_that_passes_before_the_first_poll_wins_over_the_childs_exit() raises:
    var bin = scratch(test_tmpdir(), "gh_run_expiry_wins_bin")
    var dir = scratch(test_tmpdir(), "gh_run_expiry_wins")
    var inner = FakeClock()
    var clock = _PassesAfterOneLook(inner.copy())
    var runner = SystemRunner(clock.copy())
    var ran = runner.run(_spawn(_script(bin, "child", "exit 0"), dir, stamp_at(inner, 1500)))
    assert_false(Bool(ran.code))
    assert_true(ran.timed_out)
    _no_staging(dir)


# Proves a child that writes more than the cap to each stream is not blocked on a full pipe and keeps the first `STDERR_BYTES` of
# each. Catches a runner that stops reading at the cap and hangs the child, or keeps without bound.
def test_a_childs_output_is_cut_at_the_cap_and_the_child_is_not_blocked() raises:
    var bin = scratch(test_tmpdir(), "gh_run_cap_bin")
    var dir = scratch(test_tmpdir(), "gh_run_cap")
    var clock = FakeClock()
    var runner = SystemRunner(clock.copy())
    var child = _script(
        bin, "child", "head -c 300000 /dev/zero | tr '\\0' 'x'\nhead -c 200000 /dev/zero | tr '\\0' 'e' >&2"
    )
    var ran = runner.run(_spawn(child, dir, stamp_at(clock, clock.mono_secs() + FAR)))
    assert_equal(ran.code.value(), 0)
    assert_equal(STDERR_BYTES, 64 * 1024)
    assert_equal(len(ran.stdout), STDERR_BYTES)
    assert_equal(len(ran.stderr), STDERR_BYTES)
    assert_equal(ran.stdout[0], UInt8(ord("x")))
    assert_equal(ran.stderr[STDERR_BYTES - 1], UInt8(ord("e")))


# Proves the child gets exactly the arguments, the environment and the working directory it is given: its arguments in order
# with their spaces, only the variables of the spawn (nothing of this process's environment), and the directory as its current
# one. Catches an environment inherited from the daemon, arguments split or reordered, and a child started in the wrong place.
def test_a_child_gets_exactly_the_arguments_environment_and_directory_it_is_given() raises:
    var bin = scratch(test_tmpdir(), "gh_run_given_bin")
    var dir = scratch(test_tmpdir(), "gh_run_given")
    var clock = FakeClock()
    var runner = SystemRunner(clock.copy())
    var child = _script(
        bin, "child", 'echo "args:$1|$2"\necho "A=$A"\necho "HOME=${HOME-unset}"\necho "TOKEN=${GITHUB_TOKEN-unset}"\npwd'
    )
    var args = List[String]()
    args.append("a b")
    args.append("c")
    var env = List[EnvVar]()
    env.append(EnvVar("A", "1"))
    var spawn = Spawn(child, args^, env^, dir, stamp_at(clock, clock.mono_secs() + FAR))
    var ran = runner.run(spawn)
    assert_equal(ran.code.value(), 0)
    assert_equal(
        _text(ran.stdout),
        "args:a b|c\nA=1\nHOME=unset\nTOKEN=unset\n" + real_path(dir) + "\n",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
