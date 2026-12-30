# =============================================================================
# test_launcher.mojo -- `LaunchdLauncher`: each step of a hook as a launchd job, the exact `launchctl` commands of a run, the
# files of a job, the bound, the stop, and every failure of launchd as a launcher error.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/tests/launcher.rs and equivalence.rs. The launchd behind the launcher is `FakeLaunchd`,
# which reads the plist it is given, ends a job after a number of prints and writes the job's scripted output to the files the
# plist names; time is `FakePace`, which moves only when the launcher sleeps. Deviations from the Rust: a stop from another
# thread is not tested (a launcher holds no state a thread could reach but the files of a label, which `stop` only boots out).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step

from hostkeeper_launchd.label import Label
from hostkeeper_launchd.launchctl import JobInfo, JobState, JobStatus
from hostkeeper_launchd.launcher import LaunchdLauncher, POLL_MS, Poll, SystemPace, ended, poll
from hostkeeper_launchd.plist import PlistError
from hostkeeper_launchd.testing import Ending, FakeLaunchd, FakePace, KeptLog
from hostkeeper_steps._sys import chmod, join, lstat, mkdir_p, write_atomic
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.launcher import AdditiveCall, Bound, Invocation, LaunchError, StepCall, StepExit
from hostkeeper_steps.step_log import NoLog

comptime UNIT = "updater-web-cutover-7"
comptime LABEL = "dev.hostkeeper.hostkeeper.step.web.cutover.7"
comptime PARAMS = "/var/lib/updater/state/web/params.toml"


struct _Rig(Movable):
    var dir: String
    var jobs: String
    var hook: String
    var launchd: FakeLaunchd
    var pace: FakePace
    var log: KeptLog

    def __init__(out self, name: String) raises:
        self.dir = scratch(test_tmpdir(), "launchd_launcher_" + name)
        self.jobs = join(self.dir, "jobs")
        write_atomic(self.dir, "hook", String("#!/bin/sh\nexit 0\n").as_bytes())
        self.hook = join(self.dir, "hook")
        chmod(self.hook, 0o755)
        self.launchd = FakeLaunchd()
        self.pace = FakePace()
        self.log = KeptLog()

    def launcher(self) -> LaunchdLauncher[FakeLaunchd, FakePace, KeptLog]:
        return LaunchdLauncher[FakeLaunchd, FakePace, KeptLog](
            self.launchd.copy(), self.pace.copy(), self.jobs, self.log.copy()
        )

    def plain(self) -> LaunchdLauncher[FakeLaunchd, FakePace, NoLog]:
        return LaunchdLauncher[FakeLaunchd, FakePace, NoLog](
            self.launchd.copy(), self.pace.copy(), self.jobs, NoLog()
        )

    def call(self, bound: Bound) -> StepCall:
        return StepCall(
            "web",
            Invocation(Step.CUTOVER, Optional[String](), Optional[String](String(PARAMS))),
            List[String](),
            self.hook,
            String(UNIT),
            bound,
        )

    def job_dir(self) -> String:
        return join(self.jobs, LABEL)


def _secs(n: UInt64) raises -> Bound:
    return Bound.seconds(n)


def _calls(launchd: FakeLaunchd) -> List[String]:
    var out = List[String]()
    for call in launchd.calls():
        out.append(" ".join(call))
    return out^


def _run_error(rig: _Rig, call: StepCall) raises -> LaunchError:
    var launcher = rig.plain()
    try:
        _ = launcher.run(call)
    except e:
        return e^
    return LaunchError.launcher("no error")


def _status(state: JobState, exit: Optional[Int32], signal: Optional[Int32]) -> JobStatus:
    return JobStatus.loaded(JobInfo(state, Optional[UInt32](), exit, signal, Optional[UInt32]()))


# Proves the exact commands of a run: a print of the label (is a job of it left loaded?), the bootstrap of the plist in the job's
# directory, a print each poll until the job has ended, and the boot-out; and the launcher sleeps one poll between two prints.
# Catches a command added, dropped or reordered.
def test_the_launchctl_commands_of_a_run() raises:
    var rig = _Rig("commands")
    rig.launchd.always_ends(LABEL, 2, Ending.exit(0, "", ""))
    var exit = rig.launcher().run(rig.call(_secs(60)))
    assert_equal(exit.code.value(), 0)
    var plist = join(rig.job_dir(), String(LABEL) + ".plist")
    var calls = _calls(rig.launchd)
    assert_equal(len(calls), 6)
    assert_equal(calls[0], "print system/" + String(LABEL))
    assert_equal(calls[1], "bootstrap system " + plist)
    assert_equal(calls[2], "print system/" + String(LABEL))
    assert_equal(calls[3], "print system/" + String(LABEL))
    assert_equal(calls[4], "print system/" + String(LABEL))
    assert_equal(calls[5], "bootout system/" + String(LABEL))
    var slept = rig.pace.slept()
    assert_equal(len(slept), 2)
    assert_equal(slept[0], POLL_MS)


# Proves the job the launcher loads: the plist runs the hook executable with the step's arguments and the params file, its
# directory is 0700 and its files 0600, and the directory is gone after the run. Catches a job readable by others, or one left.
def test_the_job_is_a_plist_in_a_private_directory_that_goes_after_the_run() raises:
    var rig = _Rig("job")
    rig.launchd.always_ends(LABEL, 0, Ending.exit(0, "", ""))
    _ = rig.launcher().run(rig.call(_secs(60)))
    var job = rig.launchd.last_loaded(LABEL).value().copy()
    assert_equal(job.arguments[0], rig.hook)
    assert_equal(" ".join(job.arguments[1:]), "cutover --params " + String(PARAMS))
    assert_equal(job.dir_mode, 0o700)
    assert_equal(job.plist_mode, 0o600)
    assert_equal(job.stdout_mode, 0o600)
    assert_equal(job.stderr_mode, 0o600)
    assert_false(Bool(lstat(rig.job_dir())))


# Proves the exit and the report: the code the job ended with, the last line it printed and the tail of its standard error, and
# the log is given the unit and both streams. Catches a report taken from the wrong stream or a log not given.
def test_a_run_reports_the_exit_the_last_line_and_the_stderr_tail() raises:
    var rig = _Rig("report")
    rig.launchd.always_ends(LABEL, 1, Ending.exit(75, "working\nready\n", "first\nsecond\n"))
    var exit = rig.launcher().run(rig.call(_secs(60)))
    assert_equal(exit.code.value(), 75)
    assert_equal(exit.last_line.value(), "ready")
    assert_equal(len(exit.stderr_tail), 2)
    assert_equal(exit.stderr_tail[0], "first")
    assert_equal(exit.stderr_tail[1], "second")
    var logged = rig.log.entries()
    assert_equal(len(logged), 1)
    assert_equal(logged[0].unit, UNIT)
    assert_equal(logged[0].stdout, "working\nready\n")
    assert_equal(logged[0].stderr, "first\nsecond\n")
    assert_equal(logged[0].code.value(), 75)


# Proves a job ended by a signal has no exit code, whatever else it printed. Catches a signal read as a code.
def test_a_job_killed_by_a_signal_has_no_exit_code() raises:
    var rig = _Rig("signal")
    rig.launchd.always_ends(LABEL, 0, Ending.signal(9, "partial\n", ""))
    var exit = rig.launcher().run(rig.call(_secs(60)))
    assert_true(not exit.code)
    assert_equal(exit.last_line.value(), "partial")


# Proves a job of the same label left loaded by an earlier run is booted out before the new one is loaded. Catches a bootstrap
# over a loaded job.
def test_a_leftover_job_is_booted_out_first() raises:
    var rig = _Rig("leftover")
    rig.launchd.preload(LABEL, "old", True)
    rig.launchd.always_ends(LABEL, 0, Ending.exit(0, "", ""))
    _ = rig.launcher().run(rig.call(_secs(60)))
    var calls = _calls(rig.launchd)
    # The stop of a label is a print (is it loaded?) and, when it is, the bootout: as the Rust's `bootout` does.
    assert_equal(calls[0], "print system/" + String(LABEL))
    assert_equal(calls[1], "bootout system/" + String(LABEL))
    assert_equal(calls[2].split(" ")[0], "bootstrap")


# Proves what an earlier run of the label wrote is not read as this run's: the output files are made empty before the job loads.
# Catches a stale last line reported for a step that wrote nothing.
def test_old_output_is_not_read() raises:
    var rig = _Rig("stale")
    mkdir_p(rig.job_dir())
    write_atomic(rig.job_dir(), "stdout", String("stale\n").as_bytes())
    write_atomic(rig.job_dir(), "stderr", String("old error\n").as_bytes())
    rig.launchd.always_ends(LABEL, 0, Ending.exit(0, "", ""))
    var exit = rig.launcher().run(rig.call(_secs(60)))
    assert_true(not exit.last_line)
    assert_equal(len(exit.stderr_tail), 0)


# Proves a bounded step still running at its bound is booted out at the first read past it and reports no exit code, a failed
# step; the job is read every poll until then. Catches a bound that is not enforced or is enforced early.
def test_a_bounded_step_is_booted_out_at_its_bound() raises:
    var rig = _Rig("bound")
    rig.launchd.always_runs(LABEL)
    var exit = rig.launcher().run(rig.call(_secs(3)))
    assert_true(not exit.code)
    assert_equal(len(rig.pace.slept()), 6)
    var calls = _calls(rig.launchd)
    # print, bootstrap, 7 prints (the 7th read is at 3000 ms), the boot-out of the bound (print, bootout), the final boot-out.
    assert_equal(calls[len(calls) - 1], "bootout system/" + String(LABEL))
    assert_equal(calls[len(calls) - 2], "bootout system/" + String(LABEL))
    assert_equal(calls[len(calls) - 3], "print system/" + String(LABEL))


# Proves an unbounded step is never booted out by the launcher, however long it runs: it ends by itself after many polls and its
# code is read. Catches a bound invented for a step that has none.
def test_an_unbounded_step_is_not_armed() raises:
    var rig = _Rig("unbounded")
    rig.launchd.always_ends(LABEL, 400, Ending.exit(0, "done\n", ""))
    var exit = rig.launcher().run(rig.call(Bound.unbounded()))
    assert_equal(exit.code.value(), 0)
    assert_equal(len(rig.pace.slept()), 400)
    assert_equal(exit.last_line.value(), "done")


# Proves a job that is no longer loaded when it is read was stopped: no exit code. Catches a stopped step reported as success.
def test_a_job_stopped_from_outside_has_no_exit_code() raises:
    var rig = _Rig("unloaded")
    rig.launchd.always_ends(LABEL, 1, Ending.unload())
    var exit = rig.launcher().run(rig.call(_secs(60)))
    assert_true(not exit.code)


# Proves what is decided of one read of a job: not loaded is ended with no code; a job with no process and an exit code or a
# signal has ended (its code, none for a signal); a job being spawned, or running, has not, even with an exit code left from an
# earlier run; and a running job past a bound overran, within it or unbounded runs. Catches a busy job read as ended.
def test_what_one_read_of_a_job_decides() raises:
    var in_bound = _secs(2)
    assert_true(poll(JobStatus.not_loaded(), in_bound, 0).kind == Poll.ENDED)
    assert_true(not poll(JobStatus.not_loaded(), in_bound, 0).code)
    var done = poll(_status(JobState.WAITING, Optional[Int32](Int32(3)), Optional[Int32]()), in_bound, 0)
    assert_true(done.kind == Poll.ENDED)
    assert_equal(done.code.value(), Int32(3))
    var signaled = poll(_status(JobState.NOT_RUNNING, Optional[Int32](Int32(0)), Optional[Int32](Int32(9))), in_bound, 0)
    assert_true(signaled.kind == Poll.ENDED)
    assert_true(not signaled.code)
    for busy in [JobState.RUNNING, JobState.SPAWN_SCHEDULED, JobState.SPAWNING]:
        var read = _status(busy, Optional[Int32](Int32(1)), Optional[Int32]())
        assert_false(ended(read.info))
        assert_true(poll(read, in_bound, 1999).kind == Poll.RUNNING)
        assert_true(poll(read, in_bound, 2000).kind == Poll.OVERRAN)
        assert_true(poll(read, Bound.unbounded(), 10_000_000).kind == Poll.RUNNING)
    var never = _status(JobState.WAITING, Optional[Int32](), Optional[Int32]())
    assert_false(ended(never.info))
    assert_true(poll(never, in_bound, 0).kind == Poll.RUNNING)


# Proves a call that cannot run is refused before any launchctl command: a relative executable or params file (a launcher
# error), a unit that is no step unit, and an executable that is missing or not executable (the hook did not start). Catches
# a bad call that reaches launchd.
def test_bad_calls_are_refused_before_any_launchctl_call() raises:
    var rig = _Rig("bad_calls")
    var relative = rig.call(_secs(5))
    relative.executable = "hook"
    assert_equal(
        _run_error(rig, relative), LaunchError.launcher('the hook executable "hook" is not an absolute path')
    )
    var params = rig.call(_secs(5))
    params.invocation.params = Optional[String]("params.toml")
    assert_equal(
        _run_error(rig, params), LaunchError.launcher('the params file "params.toml" is not an absolute path')
    )
    var unit = rig.call(_secs(5))
    unit.unit = "web-cutover"
    assert_equal(
        _run_error(rig, unit),
        LaunchError.launcher('"web-cutover" is not the name of a step unit (updater-<service>-<step>-<generation>)'),
    )
    var missing = rig.call(_secs(5))
    missing.executable = join(rig.dir, "missing")
    var no_start = _run_error(rig, missing)
    assert_equal(no_start.kind, LaunchError.NO_START)
    assert_true(no_start.message.startswith(join(rig.dir, "missing") + ": "))
    write_atomic(rig.dir, "plain", String("x").as_bytes())
    var plain = rig.call(_secs(5))
    plain.executable = join(rig.dir, "plain")
    assert_equal(
        _run_error(rig, plain), LaunchError.no_start(join(rig.dir, "plain") + " is not an executable file")
    )
    var directory = rig.call(_secs(5))
    directory.executable = rig.dir
    assert_equal(_run_error(rig, directory), LaunchError.no_start(rig.dir + " is not an executable file"))
    assert_equal(len(rig.launchd.calls()), 0)
    assert_false(Bool(lstat(rig.jobs)))


# Proves each failure of launchd once the job is written is a launcher error naming the job and why, and that the job is booted
# out once more and its directory removed: a print before the load that fails, a bootstrap that fails or cannot run, and a print
# during the wait that fails. Catches a job left running, or a failure that is swallowed.
def test_each_launchd_failure_is_a_launcher_error() raises:
    var rig = _Rig("failures")
    rig.launchd.fail_print_with(LABEL, "denied")
    var err = _run_error(rig, rig.call(_secs(5)))
    assert_equal(
        err,
        LaunchError.launcher(
            "cannot stop the job " + String(LABEL) + ": launchctl print exited with Some(5): denied"
        ),
    )
    var rig2 = _Rig("failures_bootstrap")
    rig2.launchd.fail_bootstrap(LABEL)
    err = _run_error(rig2, rig2.call(_secs(5)))
    assert_equal(
        err,
        LaunchError.launcher(
            "launchctl bootstrap of the job "
            + String(LABEL)
            + " exited with Some(5): Bootstrap failed: 5: Input/output error"
        ),
    )
    assert_equal(_calls(rig2.launchd)[len(_calls(rig2.launchd)) - 1], "bootout system/" + String(LABEL))
    assert_false(Bool(lstat(rig2.job_dir())))
    var rig3 = _Rig("failures_spawn")
    rig3.launchd.fail_run_of("bootstrap", "gone")
    err = _run_error(rig3, rig3.call(_secs(5)))
    assert_equal(
        err, LaunchError.launcher("cannot load the job " + String(LABEL) + ": cannot run launchctl bootstrap: gone")
    )
    var rig4 = _Rig("failures_read")
    rig4.launchd.always_runs(LABEL)
    rig4.launchd.fail_prints_after_load(LABEL, "nope")
    err = _run_error(rig4, rig4.call(_secs(5)))
    assert_equal(
        err,
        LaunchError.launcher(
            "cannot read the job " + String(LABEL) + ": launchctl print exited with Some(9): nope"
        ),
    )
    assert_false(Bool(lstat(rig4.job_dir())))


# Proves a job whose directory cannot be written is a launcher error naming the directory, and nothing is loaded. Catches a
# load of a job whose files were not written.
def test_a_job_directory_that_cannot_be_written_is_a_launcher_error() raises:
    var rig = _Rig("unwritable")
    write_atomic(rig.dir, "jobs", String("a file, not a directory").as_bytes())
    var err = _run_error(rig, rig.call(_secs(5)))
    assert_equal(err.kind, LaunchError.LAUNCHER)
    assert_true(err.message.startswith("cannot write the job " + rig.job_dir() + ": "))
    assert_equal(len(_calls(rig.launchd)), 1)


# Proves `stop` boots a label out and a label that is not loaded is stopped already, so a second stop is no error, and a unit
# that is no step unit is a launcher error. Catches a stop that fails for a job that has ended.
def test_stop_boots_the_job_out_and_a_second_stop_is_no_error() raises:
    var rig = _Rig("stop")
    rig.launchd.preload(LABEL, "x", True)
    var launcher = rig.launcher()
    launcher.stop(UNIT)
    assert_false(Bool(rig.launchd.job_record(LABEL)))
    launcher.stop(UNIT)
    var bad = LaunchError.launcher("no error")
    try:
        launcher.stop("web")
    except e:
        bad = e^
    assert_equal(bad.kind, LaunchError.LAUNCHER)
    rig.launchd.fail_print_with(LABEL, "denied")
    try:
        launcher.stop(UNIT)
    except e:
        bad = e^
    assert_equal(
        bad,
        LaunchError.launcher("cannot stop the job " + String(LABEL) + ": launchctl print exited with Some(5): denied"),
    )


# Proves an additive step runs as `<executable> <hook_args...> <step> --params <params>` in the job of its unit, and the boot
# step of a service has the label with the word boot. Catches an additive step with the arguments of a step.
def test_an_additive_step_runs_with_its_params() raises:
    var rig = _Rig("additive")
    var label = "dev.hostkeeper.hostkeeper.step.web.boot.2"
    rig.launchd.always_ends(label, 0, Ending.exit(0, "booted\n", ""))
    var hook_args = List[String]()
    hook_args.append("update-hook")
    var call = AdditiveCall("web", "boot", hook_args, PARAMS, rig.hook, "updater-web-boot-2", _secs(30))
    var exit = rig.launcher().run_additive(call)
    assert_equal(exit.last_line.value(), "booted")
    var job = rig.launchd.last_loaded(label).value().copy()
    assert_equal(" ".join(job.arguments[1:]), "update-hook boot --params " + String(PARAMS))


# Proves a launcher that has no tool runner says so as a hook that did not start, naming the program. Catches a tool run that
# is silently dropped.
def test_run_tool_is_not_run_by_this_launcher() raises:
    var rig = _Rig("tool")
    var failed = LaunchError.launcher("no error")
    from hostkeeper_steps.launcher import ToolCall, ToolEnv, ToolNetwork

    var call = ToolCall(
        "web",
        "updater-web-prepare-1",
        "/usr/bin/tool",
        List[String](),
        UInt64(5),
        ToolNetwork.OFFLINE,
        Optional[List[String]](),
        Optional[String](),
        List[ToolEnv](),
    )
    try:
        _ = rig.launcher().run_tool(call)
    except e:
        failed = e^
    assert_equal(failed, LaunchError.no_start("this launcher runs no tool, so /usr/bin/tool for web did not start"))


# Proves the arguments of a step are the hook's, the step's name, the artifact when there is one and then `--params <file>`, and a
# call whose argument holds a control character is refused as a launcher error naming it, before any launchctl call. Catches an
# artifact dropped from the job, or a plist that cannot be written reaching launchd.
def test_the_artifact_is_an_argument_and_an_unwritable_plist_is_refused() raises:
    var rig = _Rig("artifact")
    rig.launchd.always_ends(LABEL, 0, Ending.exit(0, "", ""))
    var call = rig.call(_secs(60))
    call.invocation.artifact = Optional[String]("/srv/releases/7")
    _ = rig.launcher().run(call)
    var job = rig.launchd.last_loaded(LABEL).value().copy()
    assert_equal(" ".join(job.arguments[1:]), "cutover /srv/releases/7 --params " + String(PARAMS))
    var bad = rig.call(_secs(60))
    bad.hook_args.append("a\u0001b")
    assert_equal(_run_error(rig, bad), LaunchError.launcher(String(PlistError("a\u0001b"))))


# Proves the host's pace reads a clock that does not go back and a sleep of no time returns at once. Catches a pace that reads
# an unset origin.
def test_the_system_pace_reads_a_clock_that_does_not_go_back() raises:
    var pace = SystemPace()
    var first = pace.elapsed_ms()
    pace.sleep_ms(0)
    assert_true(pace.elapsed_ms() >= first)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
