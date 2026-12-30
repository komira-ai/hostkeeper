# =============================================================================
# test_launcher.mojo -- the step launcher of an OpenRC host against real child processes (small `/bin/sh` scripts): how a step
# and an additive step are started and read, how the bound and the end of the leader take the process group down, the file
# kept for each running step, and every refusal.
# =============================================================================
#
# The port of crates/hostkeeper-openrc/tests/launcher.rs. Time is a clock that moves when it is read (`ReadClock`), so no test
# waits for a bound or asserts a time; the launcher's own looks are what pass it.
#
# Not ported here: escapee_helper, the helper of a_descendant_that_left_the_group_holds_the_pipe_open_only_for_the_grace. In
# Rust the test binary is re-run as the helper, with an ignored test; in Mojo the test binary is its own helper through its own
# `main`, so the two are in test_launcher_escapee.mojo, which holds that test.
#
# New in the Mojo port: test_the_rigs_failure_helpers_fail_a_call_that_succeeds,
# test_the_rigs_slot_and_notes_keep_what_a_refused_call_gave and
# test_the_rigs_readers_of_the_process_table_refuse_what_they_cannot_read, tests of the rig (`hostkeeper_openrc.testing`),
# which sits in the package and is measured with it.
#
# Deviations from the Rust: a bound, the reader grace and the poll are milliseconds or seconds as the launcher's constants
# are (`READER_GRACE_MS`, `POLL_MS`); `run_then_release` of Rust, which runs on a scoped thread, is a body of komira's `fork_join`
# (tid 0 runs the step, tid 1 waits for the number of looks of the clock and creates the file the step waits for); a launcher
# error is read from the launch error's kind and message.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from fork_join import ForkJoinBody, fork_join

from hostkeeper_hook import Step
from hostkeeper_openrc.launcher import OpenrcLauncher, POLL_MS, READER_GRACE_MS, STEPS_DIR, STOP_TIMEOUT_SECS
from hostkeeper_openrc.testing import (
    Logged,
    PARAMS,
    ReadClock,
    Rig,
    RunSlot,
    UNIT,
    additive_call,
    additive_into,
    ends_with,
    exists,
    exit_of,
    failed,
    lines_of,
    parent_of,
    parse_stat,
    pid_in,
    run_error,
    run_into,
    secs,
    start_of,
    step_call,
    stop_error,
    stop_into,
    text,
    touch,
    wait_for,
    wait_for_or_end,
    wait_gone,
)
from hostkeeper_steps._sys import join, lstat, mkdir_p, remove_tree, unlink, write_atomic, yield_now
from hostkeeper_steps.capture import LAST_LINE_MAX, RING_BYTES
from hostkeeper_steps.clock import ProcBootId, SystemClock
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.launcher import AdditiveCall, Bound, Invocation, LaunchError, StepCall, StepExit
from hostkeeper_steps.step_log import NoLog


def _rig(name: String, step: UInt64) raises -> Rig:
    """A rig of the scratch directory below the tests' base."""
    return Rig.new(test_tmpdir(), name, step)


def _rep(piece: String, times: Int) -> String:
    """`piece` written `times` times."""
    var out = String()
    for _ in range(times):
        out += piece
    return out^


def _assert_exit(got: StepExit, want: StepExit) raises:
    """Fails unless the two exits are the same."""
    assert_true(got == want, String(got) + " is not " + String(want))


def _done(code: Int, line: String) -> StepExit:
    """The exit of a step that ended with `code` after printing `line`."""
    return exit_of(Optional[Int](code), Optional[String](line))


def _no_code(line: String) -> StepExit:
    """The exit of a step that has no code and printed `line` last."""
    return exit_of(Optional[Int](), Optional[String](line))


def _quote(path: String) -> String:
    """`path` in single quotes, for a script."""
    return "'" + path + "'"


def _wait_until_file(go: String) -> String:
    """The body of a script that spins until the file `go` is there."""
    return "while [ ! -e " + _quote(go) + " ]; do :; done"


struct _ReleaseRun(ForkJoinBody):
    """Two threads: 0 runs the step, 1 waits until the launcher has read the clock `reads` times (so it has supervised the step
    for that many looks, a run that ends before that is returned as it is) and then creates `go`, what the step waits for."""

    var launcher: OpenrcLauncher[ReadClock, Logged]
    var clock: ReadClock
    var call: StepCall
    var slot: RunSlot
    var go: String
    var reads: UInt64

    def __init__(
        out self,
        launcher: OpenrcLauncher[ReadClock, Logged],
        clock: ReadClock,
        call: StepCall,
        slot: RunSlot,
        go: String,
        reads: UInt64,
    ):
        self.launcher = launcher.copy()
        self.clock = clock.copy()
        self.call = call.copy()
        self.slot = slot.copy()
        self.go = go.copy()
        self.reads = reads

    def run(self, tid: Int) raises:
        if tid == 0:
            run_into(self.launcher, self.call, self.slot)
        else:
            while not self.slot.is_done() and self.clock.reads() < self.reads:
                yield_now()
            touch(self.go)


struct _ReleaseAdditive(ForkJoinBody):
    """As `_ReleaseRun`, for an additive step."""

    var launcher: OpenrcLauncher[ReadClock, Logged]
    var clock: ReadClock
    var call: AdditiveCall
    var slot: RunSlot
    var go: String
    var reads: UInt64

    def __init__(
        out self,
        launcher: OpenrcLauncher[ReadClock, Logged],
        clock: ReadClock,
        call: AdditiveCall,
        slot: RunSlot,
        go: String,
        reads: UInt64,
    ):
        self.launcher = launcher.copy()
        self.clock = clock.copy()
        self.call = call.copy()
        self.slot = slot.copy()
        self.go = go.copy()
        self.reads = reads

    def run(self, tid: Int) raises:
        if tid == 0:
            additive_into(self.launcher, self.call, self.slot)
        else:
            while not self.slot.is_done() and self.clock.reads() < self.reads:
                yield_now()
            touch(self.go)


def _run_then_release(rig: Rig, go: String, reads: UInt64, call: StepCall) raises -> StepExit:
    """Runs `call` and, once the launcher has read the clock `reads` times, creates `go`. The exit of the run."""
    var slot = RunSlot()
    var body = _ReleaseRun(rig.launcher, rig.clock, call, slot, go, reads)
    fork_join(body, 2)
    return slot.exit()


def _additive_then_release(rig: Rig, go: String, reads: UInt64, call: AdditiveCall) raises -> StepExit:
    """Runs the additive `call` and, once the launcher has read the clock `reads` times, creates `go`. The exit of the run."""
    var slot = RunSlot()
    var body = _ReleaseAdditive(rig.launcher, rig.clock, call, slot, go, reads)
    fork_join(body, 2)
    return slot.exit()


# Proves the contracts of the launcher's constants: the directory of the files of the running steps, the stop timeout of 90
# seconds, the reader grace of 5 seconds and the poll of 50 milliseconds; and that the host's launcher builds without touching
# the host. Catches a constant changed in passing.
def test_constants_are_the_contracts() raises:
    assert_equal(STEPS_DIR, "/run/hostkeeper/steps")
    assert_equal(STOP_TIMEOUT_SECS, UInt64(90))
    assert_equal(READER_GRACE_MS, UInt64(5000))
    assert_equal(POLL_MS, UInt64(50))
    _ = OpenrcLauncher[SystemClock[ProcBootId], NoLog].system()


# Proves a step's exit is its code and the last line it printed, for the three codes a hook means something by (0, 75, 76)
# and one it does not (3). Catches a code read from the wrong place, and a last line that is not the last.
def test_a_step_exit_is_the_code_and_the_last_line() raises:
    var rig = _rig("exit-codes", 1)
    var codes: List[Int] = [0, 75, 76, 3]
    for i in range(len(codes)):
        var code = String(codes[i])
        var hook = rig.script("hook" + code, "echo first\necho '{\"report\":" + code + "}'\nexit " + code)
        var got = rig.launcher.run(step_call(hook, UNIT, secs(1000)))
        _assert_exit(got, _done(codes[i], '{"report":' + code + "}"))


# Proves a step is run as its invocation prints it, in a clean environment: the step, the artifact and `--params <file>` as
# its arguments, `/` as its directory, a path of the system's directories and no home, an input that is at its end, and what it
# printed on each stream kept apart; and the log is called once with the unit. Catches an argument left out or out of order,
# an environment that leaks the daemon's, an input that is not at its end, and a stream that is mixed with the other.
def test_a_step_is_run_as_its_invocation_prints_it_in_a_clean_environment() raises:
    var rig = _rig("argv", 1)
    var hook = rig.script(
        "hook",
        "printf 'arg:%s\\n' \"$@\"\npwd\necho \"path:$PATH\"\necho \"home:${HOME-unset}\"\n"
        + "read line\necho \"stdin:[$line]\"\necho oops >&2",
    )
    var call = StepCall(
        "web",
        Invocation(Step.PREPARE, Optional[String]("/stage/release"), Optional[String](String(PARAMS))),
        List[String](),
        hook,
        UNIT,
        Bound.unbounded(),
    )
    _ = rig.launcher.run(call)
    assert_equal(rig.logged.len(), 1)
    assert_equal(rig.logged.unit(0), UNIT)
    var captured = rig.logged.captured(0)
    assert_equal(
        text(captured.stdout),
        "arg:prepare\narg:/stage/release\narg:--params\narg:"
        + PARAMS
        + "\n/\npath:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n"
        + "home:unset\nstdin:[]\n",
    )
    assert_equal(text(captured.stderr), "oops\n")
    assert_equal(captured.code.value(), 0)


# Proves a launcher with no log runs steps all the same, and its rig's log stays empty. Catches a launcher that needs a log
# to run.
def test_a_launcher_without_a_log_runs_steps_all_the_same() raises:
    var rig = _rig("no-log", 1)
    var hook = rig.script("hook", "echo quiet\nexit 75")
    var got = rig.launcher_over("/proc").run(step_call(hook, UNIT, secs(1000)))
    _assert_exit(got, _done(75, "quiet"))
    assert_equal(rig.logged.len(), 0)


# Proves a step ended by a signal has no code and no last line. Catches a signal read as an exit code.
def test_a_step_ended_by_a_signal_has_no_code() raises:
    var rig = _rig("signal", 1)
    var hook = rig.script("hook", "kill -KILL $$")
    var got = rig.launcher.run(step_call(hook, UNIT, secs(1000)))
    _assert_exit(got, failed())


# Proves output past the ring is cut to its last bytes: 1100 lines of 1000 bytes leave the ring full, marked cut, ending with
# the last lines, the last line is still the report, the standard error is kept whole and apart, and its tail is in the exit.
# Catches a capture that stops reading when it is full (a step blocked on a full pipe), and one that keeps the first bytes.
def test_output_past_the_ring_is_cut_to_its_last_bytes() raises:
    var rig = _rig("big-output", 1)
    var line = _rep("x", 999)
    var hook = rig.script(
        "hook",
        "i=0\nwhile [ $i -lt 1100 ]; do echo '" + line + "'; i=$((i+1)); done\necho END\necho err >&2",
    )
    var got = rig.launcher.run(step_call(hook, UNIT, secs(1000)))
    var tail_lines = List[String]()
    tail_lines.append("err")
    var want = StepExit(Optional[Int](0), Optional[String]("END"), tail_lines^)
    _assert_exit(got, want)
    var captured = rig.logged.captured(0)
    assert_true(captured.stdout.cut())
    assert_equal(len(captured.stdout.bytes()), RING_BYTES)
    assert_true(ends_with(text(captured.stdout), "x\nEND\n"))
    assert_equal(text(captured.stderr), "err\n")


# Proves a last line longer than the limit is no report: the step still has its code. Catches a launcher that hands a report
# of any length to the hook's reader.
def test_a_last_line_past_the_limit_is_no_report() raises:
    var rig = _rig("long-line", 1)
    var line = _rep("y", LAST_LINE_MAX + 1)
    var hook = rig.script("hook", "echo '" + line + "'")
    var got = rig.launcher.run(step_call(hook, UNIT, secs(1000)))
    _assert_exit(got, exit_of(Optional[Int](0), Optional[String]()))


# Proves a hook that cannot start is refused before it runs, as not started: one that is not there, one with no execute bit,
# a directory, and one whose interpreter is not there; none is logged, and the directory of the launcher's files is not made.
# Catches a refusal that comes after a file is written, a log entry for a run that never began, and a refusal that is another
# kind of error.
def test_a_hook_that_cannot_start_is_refused_before_it_runs() raises:
    var rig = _rig("refusals", 1)
    var plain = rig.write("plain", "#!/bin/sh\nexit 0\n", 0o644)
    var broken = rig.write("broken", "#!/no/such/interpreter\n", 0o755)
    var missing = rig.path("missing")
    var dir = rig.path("dir")
    mkdir_p(dir)
    var executables = List[String]()
    var wants = List[String]()
    executables.append(missing)
    wants.append("No such file")
    executables.append(plain)
    wants.append("is not an executable file")
    executables.append(dir)
    wants.append("is not an executable file")
    executables.append(broken)
    wants.append("No such file")
    for i in range(len(executables)):
        var err = run_error(rig.launcher, step_call(executables[i], UNIT, secs(5)))
        assert_true(err.kind == LaunchError.NO_START, executables[i] + ": " + String(err))
        assert_true(wants[i] in err.message, executables[i] + ": " + String(err))
    assert_equal(rig.logged.len(), 0)
    assert_false(exists(rig.steps_dir()))


# Proves a relative executable, a relative params file and a unit name that is no file name are the launcher's refusals with
# the words that say which: the path quoted, and `is not a unit name` for an empty name, one with a slash and a hidden one;
# nothing is logged. Catches a relative path that is run from the daemon's directory, and a unit name that is joined to a
# path.
def test_a_relative_path_or_a_bad_unit_name_is_the_launchers_refusal() raises:
    var rig = _rig("relative", 1)
    var hook = rig.script("hook", "exit 0")

    var err = run_error(rig.launcher, step_call("hook", UNIT, secs(5)))
    assert_true(err.kind == LaunchError.LAUNCHER, String(err))
    assert_equal(err.message, 'the hook executable "hook" is not an absolute path')

    var call = step_call(hook, UNIT, secs(5))
    call.invocation.params = Optional[String]("params.toml")
    err = run_error(rig.launcher, call)
    assert_true(err.kind == LaunchError.LAUNCHER, String(err))
    assert_equal(err.message, 'the params file "params.toml" is not an absolute path')

    var units = List[String]()
    units.append("")
    units.append("a/b")
    units.append(".hidden")
    for i in range(len(units)):
        err = run_error(rig.launcher, step_call(hook, units[i], secs(5)))
        assert_true(err.kind == LaunchError.LAUNCHER, String(err))
        assert_true("is not a unit name" in err.message, units[i] + ": " + String(err))

    assert_equal(rig.logged.len(), 0)


# Proves a step that runs past its bound gets SIGTERM and has no code: a busy loop under a bound of 3 seconds on a clock that
# moves a second a look. Catches a bound that is never enforced.
def test_a_step_that_runs_past_its_bound_gets_sigterm_and_has_no_code() raises:
    var rig = _rig("bound-term", 1)
    var hook = rig.script("hook", "while :; do :; done")
    var got = rig.launcher.run(step_call(hook, UNIT, secs(3)))
    _assert_exit(got, failed())


# Proves a step that exits 0 after the bound's SIGTERM still has no code, and the log is given no code either, while what it
# printed in its trap is kept (the clock stands still until the step has set its trap, so the signal never comes before).
# Catches a step ended by its bound that reports the code it exited with after the signal, which would read as a success.
def test_a_step_that_exits_zero_after_the_bounds_sigterm_still_has_no_code() raises:
    var rig = _rig("bound-term-exit", 1)
    var armed = rig.path("armed")
    rig.clock.gate_on(armed)
    var hook = rig.script("hook", "trap 'echo late; exit 0' TERM\n: > " + _quote(armed) + "\nwhile :; do :; done")
    var got = rig.launcher.run(step_call(hook, UNIT, secs(3)))
    _assert_exit(got, _no_code("late"))
    assert_false(Bool(rig.logged.captured(0).code))


# Proves a step that ignores SIGTERM gets SIGKILL after the stop timeout. Each read of the clock is 30 seconds, once the script
# has set its trap: the bound (1) is over at the first look after, and the stop timeout (90) three looks later. The trap says
# the SIGTERM came and ignores it, so only the SIGKILL ends the step. Catches a launcher that waits for a step that ignores
# SIGTERM for ever.
def test_a_step_that_ignores_sigterm_gets_sigkill_after_the_stop_timeout() raises:
    var rig = _rig("bound-kill", 30)
    var armed = rig.path("armed")
    rig.clock.gate_on(armed)
    var hook = rig.script("hook", "trap 'echo term' TERM\n: > " + _quote(armed) + "\nwhile :; do :; done")
    var got = rig.launcher.run(step_call(hook, UNIT, secs(1)))
    _assert_exit(got, _no_code("term"))


# Proves a step inside its bound is not signalled: it waits for a file the test creates after the launcher has looked four
# times, under a bound of 1000 seconds, and ends with its own code. Catches a bound that ends a step early.
def test_a_step_inside_its_bound_is_not_signalled() raises:
    var rig = _rig("inside-bound", 1)
    var go = rig.path("go")
    var hook = rig.script("hook", _wait_until_file(go) + "\necho done")
    var got = _run_then_release(rig, go, 4, step_call(hook, UNIT, secs(1000)))
    _assert_exit(got, _done(0, "done"))


# Proves an unbounded step is never ended by the launcher: each read of the clock is a million seconds, so any bound would have
# passed at the first look. Catches a launcher that gives an unbounded step a bound.
def test_an_unbounded_step_is_never_ended_by_the_launcher() raises:
    var rig = _rig("unbounded", 1_000_000)
    var go = rig.path("go")
    var hook = rig.script("hook", _wait_until_file(go) + "\necho done")
    var got = _run_then_release(rig, go, 5, step_call(hook, UNIT, Bound.unbounded()))
    _assert_exit(got, _done(0, "done"))


# Proves what the leader left in its process group is killed when the leader ends: a background process that ignores SIGTERM
# and spins is gone after the run. Catches a launcher that kills only the leader.
def test_what_the_leader_left_in_its_process_group_is_killed_when_it_ends() raises:
    var rig = _rig("group-kill", 1)
    var pid_file = rig.path("grandchild")
    var hook = rig.script(
        "hook", "(trap '' TERM; while :; do :; done) &\necho $! > " + _quote(pid_file) + "\necho leader-done"
    )
    var got = rig.launcher.run(step_call(hook, UNIT, secs(1000)))
    _assert_exit(got, _done(0, "leader-done"))
    wait_gone(pid_in(pid_file))


# Proves a file names the running step and is gone when it ends: while the step runs, the file `<steps>/<unit>` holds the
# step's process id and the start time from its entry of the process table, the directory is at 0700, and after the run the
# file is gone. Catches a record that holds another process's id, a start time read from the wrong field, a directory open to
# others, and a file left behind.
def test_a_file_names_the_running_step_and_is_gone_when_it_ends() raises:
    var rig = _rig("record", 1)
    var file = join(rig.steps_dir(), UNIT)
    var hook = rig.script(
        "hook",
        "while [ ! -s "
        + _quote(file)
        + " ]; do :; done\necho $$\nread stat < /proc/$$/stat\necho \"$stat\"\nread record < "
        + _quote(file)
        + "\necho \"$record\"",
    )
    _ = rig.launcher.run(step_call(hook, UNIT, secs(1000)))
    var out = text(rig.logged.captured(0).stdout)
    var lines = lines_of(out)
    var pid = lines[0].copy()
    var start = parse_stat(lines[1]).start
    assert_equal(lines[2], pid + " " + String(start))
    assert_false(exists(file))
    assert_equal(lstat(rig.steps_dir()).value().mode & 0o777, 0o700)


# Proves a step whose file cannot be written is killed and fails the launcher, and leaves nothing running under the name: a
# file where the directory should be, and then a directory where the file should be, are each the launcher's `cannot write`
# naming the unit; after them the unit runs again, and only that run is logged. Catches a step left running that no file names,
# and a name left taken by a failed run.
def test_a_step_whose_file_cannot_be_written_is_killed_and_fails_the_launcher() raises:
    var rig = _rig("record-fails", 1)
    var hook = rig.script("hook", "while :; do :; done")

    # The directory cannot be made: a file is in its place.
    write_atomic(rig.dir, "steps", String("not a directory").as_bytes())
    var err = run_error(rig.launcher, step_call(hook, UNIT, Bound.unbounded()))
    assert_true(err.kind == LaunchError.LAUNCHER, String(err))
    assert_true("cannot write" in err.message and UNIT in err.message, String(err))
    unlink(rig.steps_dir())

    # The file cannot be written: a directory is in its place.
    mkdir_p(join(rig.steps_dir(), UNIT))
    err = run_error(rig.launcher, step_call(hook, UNIT, Bound.unbounded()))
    assert_true(err.kind == LaunchError.LAUNCHER, String(err))
    assert_true("cannot write" in err.message, String(err))
    remove_tree(join(rig.steps_dir(), UNIT))

    # The failed runs left nothing running under the name: it runs again.
    var quick = rig.script("quick", "echo fine")
    var got = rig.launcher.run(step_call(quick, UNIT, secs(1000)))
    _assert_exit(got, _done(0, "fine"))
    assert_equal(rig.logged.len(), 1)


# Proves a step whose process is not in the process table fails the launcher with words that name the table: a launcher whose
# process table is a directory that is not there. Catches a start time that is made up when the table cannot be read.
def test_a_step_whose_process_is_not_in_the_process_table_fails_the_launcher() raises:
    var rig = Rig.new_with(
        test_tmpdir(), "no-proc", 1, Optional[UInt64](), Optional[String]("/nonexistent-proc-root")
    )
    var hook = rig.script("hook", "while :; do :; done")
    var err = run_error(rig.launcher, step_call(hook, UNIT, Bound.unbounded()))
    assert_true(err.kind == LaunchError.LAUNCHER, String(err))
    assert_true("is not in /nonexistent-proc-root" in err.message, String(err))


struct _Twice(ForkJoinBody):
    """Two threads: 0 runs the first step, which says it has started and waits for `go`; 1 waits for that, runs a second step
    under the same unit, notes how that ends, and releases the first."""

    var launcher: OpenrcLauncher[ReadClock, Logged]
    var first: StepCall
    var second: StepCall
    var slot: RunSlot
    var notes: Notes
    var started: String
    var go: String

    def __init__(
        out self,
        launcher: OpenrcLauncher[ReadClock, Logged],
        first: StepCall,
        second: StepCall,
        slot: RunSlot,
        notes: Notes,
        started: String,
        go: String,
    ):
        self.launcher = launcher.copy()
        self.first = first.copy()
        self.second = second.copy()
        self.slot = slot.copy()
        self.notes = notes.copy()
        self.started = started.copy()
        self.go = go.copy()

    def run(self, tid: Int) raises:
        if tid == 0:
            run_into(self.launcher, self.first, self.slot)
        else:
            wait_for_or_end(self.started, self.slot)
            var seen = String()
            try:
                var err = run_error(self.launcher, self.second)
                seen = String(err.kind) + ":" + err.message
            except e:
                seen = "the second run did not fail: " + String(e)
            touch(self.go)
            self.notes.add(seen)


# Proves a unit that is running cannot be run again: a second run under the same name, while the first waits, is the
# launcher's refusal `<unit> is already running`; once the first has ended the name is free. Catches two runs that share a
# unit and a file.
def test_a_unit_that_is_running_cannot_be_run_again() raises:
    var rig = _rig("twice", 1)
    var go = rig.path("go")
    var started = rig.path("started")
    var hook = rig.script("hook", ": > " + _quote(started) + "\n" + _wait_until_file(go))
    var quick = rig.script("quick", "exit 0")
    var slot = RunSlot()
    var notes = Notes()
    var body = _Twice(
        rig.launcher,
        step_call(hook, UNIT, Bound.unbounded()),
        step_call(quick, UNIT, Bound.unbounded()),
        slot,
        notes,
        started,
        go,
    )
    fork_join(body, 2)
    var seen = notes.lines()
    assert_equal(len(seen), 1)
    assert_equal(seen[0], String(LaunchError.LAUNCHER) + ":" + UNIT + " is already running")
    _ = slot.exit()
    # Once it has ended the name is free again.
    _ = rig.launcher.run(step_call(quick, UNIT, Bound.unbounded()))


# Proves a step of an update is run with the hook command's leading arguments before the step and its own arguments, in order.
# Catches leading arguments dropped, or given after the step, by `run`.
def test_a_step_is_run_with_the_hooks_arguments_before_its_step() raises:
    var rig = _rig("step-args", 1)
    var hook = rig.script("hook", "printf 'arg:%s\\n' \"$@\"\nexit 0")
    var call = step_call(hook, UNIT, secs(100))
    call.hook_args.append("update-hook")
    call.hook_args.append("--fast")
    var got = rig.launcher.run(call)
    assert_equal(got.code.value(), 0)
    assert_equal(
        text(rig.logged.captured(0).stdout),
        "arg:update-hook\narg:--fast\narg:cutover\narg:--params\narg:" + PARAMS + "\n",
    )


# Proves an additive step is run with the hook command's leading arguments before its step and `--params <file>`, and ends with
# the hook's own code. Catches an additive step that is run as a step of an update, and leading arguments dropped.
def test_an_additive_step_is_run_with_the_hooks_arguments_before_its_step() raises:
    var rig = _rig("additive", 1)
    var params = rig.path("params.toml")
    var hook = rig.script("hook", "printf 'arg:%s\\n' \"$@\"\nexit 76")
    var hook_args = List[String]()
    hook_args.append("update-hook")
    hook_args.append("--fast")
    var got = rig.launcher.run_additive(additive_call(hook, hook_args, params, secs(100)))
    assert_equal(got.code.value(), 76)
    assert_equal(
        text(rig.logged.captured(0).stdout),
        "arg:update-hook\narg:--fast\narg:uninstall\narg:--params\narg:" + params + "\n",
    )


# Proves an additive step is bounded by its bound: a busy loop under a bound of 2 seconds has no code. Catches an additive step
# that is never ended.
def test_an_additive_step_is_bounded_by_its_bound() raises:
    var rig = _rig("additive-bound", 1)
    var params = rig.path("params.toml")
    var hook = rig.script("hook", "while :; do :; done")
    var got = rig.launcher.run_additive(additive_call(hook, List[String](), params, secs(2)))
    _assert_exit(got, failed())


# Proves an additive step with no bound is not ended by the launcher: a clock that jumps a million seconds a look does not end
# it. Catches an additive step that is given a bound of its own.
def test_an_additive_step_with_no_bound_is_not_ended_by_the_launcher() raises:
    var rig = _rig("additive-unbounded", 1_000_000)
    var params = rig.path("params.toml")
    var go = rig.path("go")
    var waiting = rig.script("waiting", _wait_until_file(go) + "\necho done")
    var got = _additive_then_release(
        rig, go, 5, additive_call(waiting, List[String](), params, Bound.unbounded())
    )
    _assert_exit(got, _done(0, "done"))


# Proves a drain with no bound is not ended by the launcher however far the clock goes: each read of the clock is a year, so
# any bound would have passed at the first look, and the drain still reports its own exit code. Catches a launcher that
# decides a bound by the step's name.
def test_a_drain_with_no_bound_is_not_ended_by_the_launcher_however_far_the_clock_goes() raises:
    var rig = _rig("drain-unbounded", 31_536_000)
    var params = rig.path("params.toml")
    var go = rig.path("go")
    var hook = rig.script("hook", _wait_until_file(go) + "\necho drained\nexit 75")
    var got = _additive_then_release(
        rig, go, 5, additive_call(hook, List[String](), params, Bound.unbounded(), "drain")
    )
    _assert_exit(got, _done(75, "drained"))


# Proves a drain with a bound is ended at the bound and has no code. Catches a launcher that leaves a drain unbounded when its
# call names a bound.
def test_a_drain_with_a_bound_is_ended_at_the_bound_and_has_no_code() raises:
    var rig = _rig("drain-bounded", 1)
    var params = rig.path("params.toml")
    var hook = rig.script("hook", "while :; do :; done")
    var got = rig.launcher.run_additive(additive_call(hook, List[String](), params, secs(2), "drain"))
    _assert_exit(got, failed())


def _failure_text(rig: Rig, what: String) raises -> String:
    """The text of the error of the test that a helper of the rig raises for a call that did not fail."""
    var hook = rig.script("ok-" + what, "exit 0")
    try:
        if what == "run":
            _ = run_error(rig.launcher, step_call(hook, UNIT, secs(100)))
        else:
            _ = stop_error(rig.launcher, UNIT)
    except e:
        return String(e)
    return String("(no error)")


# Proves the helpers of the rig that expect a failure fail the test when there is none: a run that succeeds, and a stop of a
# unit that is not running (which is no error), each raise their own text. Catches a helper that gives a success back as an
# error, which would let a test of a refusal pass on a launcher that refuses nothing.
def test_the_rigs_failure_helpers_fail_a_call_that_succeeds() raises:
    var rig = _rig("rig-succeeds", 1)
    assert_equal(_failure_text(rig, "run"), "the run did not fail")
    assert_equal(_failure_text(rig, "stop"), "the stop did not fail")


# Proves the slot a run on a thread of its own leaves its end in says what happened: a slot nothing was left in has not ended
# and its exit is an error of the test saying so; a run, an additive run and a stop the launcher refuses leave the launcher's
# error, which the exit of the slot (or the notes of the stop) gives in words. Catches a run that fails on a thread being read
# as one that ended with an exit, and a refused stop dropped.
def test_the_rigs_slot_and_notes_keep_what_a_refused_call_gave() raises:
    var rig = _rig("rig-slot", 1)
    var empty = RunSlot()
    assert_false(empty.is_done())
    try:
        _ = empty.exit()
        raise Error("taken: a slot nothing was left in had an exit")
    except e:
        assert_equal(String(e), "the run has not ended")

    var call = step_call("hook", UNIT, secs(5))
    var refusal = String(run_error(rig.launcher, call))
    var slot = RunSlot()
    run_into(rig.launcher, call, slot)
    assert_true(slot.is_done())
    try:
        _ = slot.exit()
        raise Error("taken: a refused run had an exit")
    except e:
        assert_equal(String(e), "the run failed: " + refusal)

    var additive = RunSlot()
    var extra = additive_call("hook", List[String](), rig.path("params.toml"), secs(5))
    var additive_refusal = String()
    try:
        _ = rig.launcher.run_additive(extra)
    except e:
        additive_refusal = String(e)
    additive_into(rig.launcher, extra, additive)
    assert_true(additive.is_done())
    assert_true(additive_refusal.byte_length() > 0)
    try:
        _ = additive.exit()
        raise Error("taken: a refused additive run had an exit")
    except e:
        assert_equal(String(e), "the run failed: " + additive_refusal)

    var notes = Notes()
    stop_into(rig.launcher, "a/b", notes)
    stop_into(rig.launcher, UNIT, notes)
    var lines = notes.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], String(stop_error(rig.launcher, "a/b")))


# Proves the helpers of the rig that read a process table say what is wrong with what they read: a stat line with no closing
# parenthesis, one with too few fields and one whose start time is no number, a file that holds no pid, and a process that is
# not there; and the directory of a path directly below the root is the root. Catches a malformed table read as a start time.
def test_the_rigs_readers_of_the_process_table_refuse_what_they_cannot_read() raises:
    var cases = List[String]()
    cases.append("garbage")
    cases.append("1 (x) S 1 1")
    cases.append("1 (x) S 1 1 1 0 -1 4194304 0 0 0 0 0 0 0 0 20 0 1 0 abc")
    var wants = List[String]()
    wants.append("a closing parenthesis")
    wants.append("a start time")
    wants.append("a number")
    for i in range(len(cases)):
        try:
            _ = parse_stat(cases[i])
            raise Error("taken: " + cases[i] + " was read")
        except e:
            assert_equal(String(e), wants[i])

    var rig = _rig("rig-reads", 1)
    var bad = rig.write("pid", "not a pid\n", 0o600)
    try:
        _ = pid_in(bad)
        raise Error("taken: a pid was read from text that holds none")
    except e:
        assert_equal(String(e), "a pid in " + bad)
    try:
        _ = start_of(2147483646)
        raise Error("taken: the start of a process that is not there")
    except e:
        assert_equal(String(e), "the process 2147483646 is not there")
    assert_equal(parent_of("/top"), "/")
    assert_equal(parent_of("/a/b"), "/a")
    assert_false(exists(join(bad, "below-a-file")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
