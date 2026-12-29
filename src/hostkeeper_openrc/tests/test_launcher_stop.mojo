# =============================================================================
# test_launcher_stop.mojo -- `StepLauncher.stop()` of the OpenRC launcher against real child processes: a stop of a step this
# launcher runs, from another thread, and a stop of a step an earlier daemon left running, found by the file it kept.
# =============================================================================
#
# The port of crates/hostkeeper-openrc/tests/launcher_stop.rs; all of its tests are ported. Time is a clock that moves when it
# is read (`ReadClock`). The thread of Rust's `thread::scope` is a body of komira's `fork_join`: thread 0 runs the step, thread
# 1 waits until the step says it has started (or the run has ended, which a step that failed to start does) and stops the unit.
# A step an earlier daemon left is an `Orphan`: a script started as the leader of a process group of its own with no input or
# output, whose end the test reaps.
# New in the Mojo port: test_two_stops_of_one_run_say_nothing_of_the_next_run, two stops of the one run from two threads,
# for the set of stopped units the Rust keeps (a `BTreeSet`, where a second mark of a unit is no second entry).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from fork_join import ForkJoinBody, fork_join

from hostkeeper_openrc.launcher import OpenrcLauncher
from hostkeeper_openrc.testing import (
    Logged,
    Orphan,
    ReadClock,
    Rig,
    RunSlot,
    UNIT,
    exists,
    failed,
    gone,
    name_of,
    parent_of,
    pid_in,
    run_into,
    start_of,
    stat_line,
    step_call,
    stop_error,
    stop_into,
    wait_for,
    wait_for_or_end,
    wait_gone,
)
from hostkeeper_steps._sys import join, mkdir_p, remove_tree, unlink, write_atomic
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.launcher import Bound, LaunchError, StepCall


def _rig(name: String, step: UInt64) raises -> Rig:
    """A rig of the scratch directory below the tests' base."""
    return Rig.new(test_tmpdir(), name, step)


def _quote(path: String) -> String:
    """`path` in single quotes, for a script."""
    return "'" + path + "'"


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    write_atomic(parent_of(path), name_of(path), text.as_bytes())


def _write_record(rig: Rig, unit: String, text: String) raises:
    """Writes the file a run of `unit` keeps in `rig`'s steps directory."""
    mkdir_p(rig.steps_dir())
    _put(join(rig.steps_dir(), unit), text)


def _assert_refusal(err: LaunchError, words: String) raises:
    """Fails unless `err` is the launcher's own refusal and says `words`."""
    assert_true(err.kind == LaunchError.LAUNCHER, String(err))
    assert_true(words in err.message, words + " is not in: " + String(err))


struct _StopBody(ForkJoinBody):
    """Two threads: 0 runs the step, which makes `started` once it is ready to be stopped; 1 waits for the file (or for the
    run to end) and stops the unit, noting the error of the stop if it has one."""

    var launcher: OpenrcLauncher[ReadClock, Logged]
    var call: StepCall
    var slot: RunSlot
    var notes: Notes
    var started: String

    def __init__(
        out self,
        launcher: OpenrcLauncher[ReadClock, Logged],
        call: StepCall,
        slot: RunSlot,
        notes: Notes,
        started: String,
    ):
        self.launcher = launcher.copy()
        self.call = call.copy()
        self.slot = slot.copy()
        self.notes = notes.copy()
        self.started = started.copy()

    def run(self, tid: Int) raises:
        if tid == 0:
            run_into(self.launcher, self.call, self.slot)
        else:
            wait_for_or_end(self.started, self.slot)
            stop_into(self.launcher, UNIT, self.notes)


# Proves a stop ends the step the launcher runs and the step reports no code even if it exits 0: the hook traps SIGTERM, says
# `stopped` and exits 0; the run, stopped from another thread, has no code and that last line, the log is given the 0 the step
# exited with, and the file of the run is gone; a later run under the same name is not affected by the stop and reports its
# code. Catches a stopped step that reads as a success, a stop that leaves its file, and a stop that is kept for the next run.
def test_stop_ends_the_step_it_runs_and_the_step_reports_no_code_even_if_it_exits_zero() raises:
    var rig = _rig("stop-running", 1)
    var started = rig.path("started")
    var hook = rig.script("hook", "trap 'echo stopped; exit 0' TERM\n: > " + _quote(started) + "\nwhile :; do :; done")
    var quick = rig.script("quick", "exit 0")
    var slot = RunSlot()
    var notes = Notes()
    var body = _StopBody(rig.launcher, step_call(hook, UNIT, Bound.unbounded()), slot, notes, started)
    fork_join(body, 2)
    assert_equal(len(notes.lines()), 0)
    var got = slot.exit()
    # It exited 0 after its SIGTERM, and printed what it was asked to.
    assert_false(Bool(got.code))
    assert_equal(got.last_line.value(), "stopped")
    assert_equal(rig.logged.captured(0).code.value(), 0)
    assert_false(exists(join(rig.steps_dir(), UNIT)))

    # The stop said nothing of a later run under the same name.
    var later = rig.launcher.run(step_call(quick, UNIT, Bound.unbounded()))
    assert_equal(later.code.value(), 0)


struct _TwoStopsBody(ForkJoinBody):
    """Three threads: 0 runs the step, which makes `started` once it is ready to be stopped; 1 and 2 each wait for the file (or
    for the run to end) and stop the unit, noting the error of the stop if it has one."""

    var launcher: OpenrcLauncher[ReadClock, Logged]
    var call: StepCall
    var slot: RunSlot
    var notes: Notes
    var started: String

    def __init__(
        out self,
        launcher: OpenrcLauncher[ReadClock, Logged],
        call: StepCall,
        slot: RunSlot,
        notes: Notes,
        started: String,
    ):
        self.launcher = launcher.copy()
        self.call = call.copy()
        self.slot = slot.copy()
        self.notes = notes.copy()
        self.started = started.copy()

    def run(self, tid: Int) raises:
        if tid == 0:
            run_into(self.launcher, self.call, self.slot)
        else:
            wait_for_or_end(self.started, self.slot)
            stop_into(self.launcher, UNIT, self.notes)


# Proves two stops of the one run, from two threads while it runs, say nothing of the next run under the same name: the hook
# counts the SIGTERMs it is sent and ends with 0 at the second (or is killed at the stop timeout, if two came as one), so each
# stop has found the run and marked its unit before it signalled; the run has no code, and a later run of the unit that exits 0
# reports 0. Catches stops kept as a list of marks, of which the end of the run takes one, so that the next clean run of the
# unit reads as stopped and reports no code.
def test_two_stops_of_one_run_say_nothing_of_the_next_run() raises:
    var rig = _rig("stop-twice", 1)
    var started = rig.path("started")
    var hook = rig.script(
        "hook",
        "n=0\ntrap 'n=$((n + 1))' TERM\n: > " + _quote(started) + '\nwhile [ "$n" -lt 2 ]; do :; done\nexit 0',
    )
    var quick = rig.script("quick", "exit 0")
    var slot = RunSlot()
    var notes = Notes()
    var body = _TwoStopsBody(rig.launcher, step_call(hook, UNIT, Bound.unbounded()), slot, notes, started)
    fork_join(body, 3)
    assert_equal(len(notes.lines()), 0)
    var got = slot.exit()
    assert_false(Bool(got.code), String(got))
    assert_false(exists(join(rig.steps_dir(), UNIT)))

    var later = rig.launcher.run(step_call(quick, UNIT, Bound.unbounded()))
    assert_true(Bool(later.code), "the run after two stops reports no code: " + String(later))
    assert_equal(later.code.value(), 0)


# Proves a stop sends SIGKILL to a step that ignores SIGTERM at the stop timeout: the clock moves 30 seconds a read, so three
# reads past the first are the stop timeout; the run ends with no code and nothing printed. Catches a stop that waits for ever
# for a step that ignores the signal.
def test_stop_sends_sigkill_to_a_step_that_ignores_sigterm_at_the_stop_timeout() raises:
    var rig = _rig("stop-kill", 30)
    var started = rig.path("started")
    var hook = rig.script("hook", "trap '' TERM\n: > " + _quote(started) + "\nwhile :; do :; done")
    var slot = RunSlot()
    var notes = Notes()
    var body = _StopBody(rig.launcher, step_call(hook, UNIT, Bound.unbounded()), slot, notes, started)
    fork_join(body, 2)
    assert_equal(len(notes.lines()), 0)
    var got = slot.exit()
    assert_true(got == failed(), String(got))


# Proves a stop of a unit that is not running is done: no file, no run, nothing raised and no directory made. Catches a stop
# that makes the directory of the files, or fails for a unit nobody started.
def test_stop_of_a_unit_that_is_not_running_is_done() raises:
    var rig = _rig("stop-nothing", 1)
    rig.launcher.stop(UNIT)
    assert_false(exists(rig.steps_dir()))


# Proves a stop refuses a name that is no file name (empty, a slash, a way out of the directory, a hidden name) with the
# launcher's `is not a unit name`. Catches a unit name that is joined to the directory of the files and reaches another file.
def test_stop_refuses_a_name_that_is_no_file_name() raises:
    var rig = _rig("stop-names", 1)
    var units = List[String]()
    units.append("")
    units.append("a/b")
    units.append("../escape")
    units.append(".hidden")
    for i in range(len(units)):
        _assert_refusal(stop_error(rig.launcher, units[i]), "is not a unit name")


# Proves a stop after a restart ends the process the file names and what it started: the leader a crashed daemon left, with
# a grandchild that ignores SIGTERM, is stopped by a launcher that never ran it; the leader is gone, the grandchild is gone
# (the kill of the group after the leader's end reaches it) and the file is removed. Catches a stop that signals the leader
# only, and a file left after a stop.
def test_stop_after_a_restart_ends_the_process_the_file_names_and_what_it_started() raises:
    var rig = _rig("stop-file", 1)
    var ready = rig.path("ready")
    var started = rig.path("started")
    var grandchild = rig.path("grandchild")
    # The grandchild ignores SIGTERM, so only the kill of the group after the leader's end reaches it.
    var hook = rig.script(
        "hook",
        "(trap '' TERM; : > "
        + _quote(ready)
        + "; while :; do :; done) &\necho $! > "
        + _quote(grandchild)
        + "\nwhile [ ! -e "
        + _quote(ready)
        + " ]; do :; done\ntrap 'exit 0' TERM\n: > "
        + _quote(started)
        + "\nwhile :; do :; done",
    )
    var leader = Orphan(hook)
    var pid = leader.pid()
    wait_for(started)
    _write_record(rig, UNIT, String(pid) + " " + String(start_of(pid)) + "\n")

    # A launcher that never ran it: the daemon that did is gone.
    var again = rig.launcher_over("/proc")
    again.stop(UNIT)

    assert_true(gone(pid))
    wait_gone(pid_in(grandchild))
    assert_false(exists(join(rig.steps_dir(), UNIT)))
    leader.wait()


# Proves a stop after a restart sends SIGKILL at the stop timeout to a leader that ignores SIGTERM: the clock moves 30 seconds
# a read; the leader is gone and the file removed. Catches a stop of a recorded step that waits for ever.
def test_stop_after_a_restart_sends_sigkill_at_the_stop_timeout() raises:
    var rig = _rig("stop-file-kill", 30)
    var started = rig.path("started")
    var hook = rig.script("hook", "trap '' TERM\n: > " + _quote(started) + "\nwhile :; do :; done")
    var leader = Orphan(hook)
    var pid = leader.pid()
    wait_for(started)
    _write_record(rig, UNIT, String(pid) + " " + String(start_of(pid)) + "\n")

    rig.launcher_over("/proc").stop(UNIT)

    assert_true(gone(pid))
    assert_false(exists(join(rig.steps_dir(), UNIT)))
    leader.wait()


# Proves a stop after a restart leaves a process that took the pid alone: the file names the pid with another start time, so
# the process is a stranger; it is still there after the stop, and the file is removed. Catches a stop that kills whatever
# process has the pid now.
def test_stop_after_a_restart_leaves_a_process_that_took_the_pid_alone() raises:
    var rig = _rig("stop-reused", 1)
    var started = rig.path("started")
    var hook = rig.script("hook", ": > " + _quote(started) + "\nwhile :; do :; done")
    var stranger = Orphan(hook)
    var pid = stranger.pid()
    wait_for(started)
    # The file was written for another process, which had this pid before.
    _write_record(rig, UNIT, String(pid) + " " + String(start_of(pid) + 1) + "\n")

    rig.launcher_over("/proc").stop(UNIT)

    assert_false(gone(pid))
    assert_false(exists(join(rig.steps_dir(), UNIT)))
    stranger.kill()
    stranger.wait()


# Proves a stop after a restart of a process that is a zombie, and then of one that is gone, is done, and removes the file each
# time: a script that ended and was not waited for, then the same pid reaped. Catches a stop that waits for a zombie to end, or
# fails for a pid that is not in the process table.
def test_stop_after_a_restart_of_a_process_that_is_gone_or_a_zombie_is_done() raises:
    var rig = _rig("stop-gone", 1)
    var quick = rig.script("quick", "exit 0")

    # A zombie: it ended, and nobody has waited for it.
    var zombie = Orphan(quick)
    var pid = zombie.pid()
    var start = start_of(pid)
    wait_gone(pid)
    _write_record(rig, UNIT, String(pid) + " " + String(start) + "\n")
    rig.launcher.stop(UNIT)
    assert_false(exists(join(rig.steps_dir(), UNIT)))
    zombie.wait()

    # Gone: reaped, and not in the process table.
    _write_record(rig, UNIT, String(pid) + " " + String(start) + "\n")
    rig.launcher.stop(UNIT)
    assert_false(exists(join(rig.steps_dir(), UNIT)))


# Proves a stop after a restart reads the process table by its last parenthesis: a fake table whose process is a zombie named
# `a) b (c` is stopped already, and one whose start time is another process's is not this step; neither is signalled, and the
# file is removed. Catches a stat read from the first parenthesis.
def test_stop_after_a_restart_reads_the_fake_process_table_by_its_last_parenthesis() raises:
    var rig = _rig("stop-fake-proc", 1)
    var proc_root = rig.path("proc")
    mkdir_p(join(proc_root, "4242"))
    var again = rig.launcher_over(proc_root)
    var stat = join(join(proc_root, "4242"), "stat")

    # A zombie, whose name has parentheses and spaces in it: nobody is signalled.
    _put(stat, stat_line(4242, "a) b (c", "Z", 100))
    _write_record(rig, UNIT, "4242 100\n")
    again.stop(UNIT)
    assert_false(exists(join(rig.steps_dir(), UNIT)))

    # Another process with the pid.
    _put(stat, stat_line(4242, "sh", "S", 99))
    _write_record(rig, UNIT, "4242 100\n")
    again.stop(UNIT)
    assert_false(exists(join(rig.steps_dir(), UNIT)))


# Proves a stop after a restart with a process table it cannot read is the launcher's failure, and the file stays: a directory
# where the stat file is, then an empty stat, one with no parenthesis, one that ends after the name, one that ends before the
# start time and one whose start time is no number. Catches a stat that cannot be read taken as a process that is gone, which
# would remove the record of a step that may still run.
def test_stop_after_a_restart_with_a_process_table_it_cannot_read_is_the_launchers_failure() raises:
    var rig = _rig("stop-bad-proc", 1)
    var proc_root = rig.path("proc")
    mkdir_p(join(proc_root, "4242"))
    var again = rig.launcher_over(proc_root)
    var stat = join(join(proc_root, "4242"), "stat")
    _write_record(rig, UNIT, "4242 100\n")

    # A directory where the stat file is.
    mkdir_p(stat)
    _assert_refusal(stop_error(again, UNIT), "cannot read")
    remove_tree(stat)

    var eighteen = String()
    for i in range(18):
        if i > 0:
            eighteen += " "
        eighteen += "0"
    var texts = List[String]()
    texts.append("")
    texts.append("4242 no parenthesis S 0")
    texts.append("4242 (sh)")
    texts.append("4242 (sh) S 0 0")
    texts.append("4242 (sh) S " + eighteen + " soon")
    for i in range(len(texts)):
        _put(stat, texts[i])
        _assert_refusal(stop_error(again, UNIT), "is not a process's stat")
    # The file stays: the step may still be there.
    assert_true(exists(join(rig.steps_dir(), UNIT)))


# Proves a stop after a restart with a file it cannot use is the launcher's failure, and the file stays: an empty file, a word
# that is no pid, a pid of 0, a negative one, one past what a signal can name, a pid with no start time, one that is no number
# and one with a third word; and a directory where the file is cannot be read. Catches a file read loosely, which would stop
# a process that is not the step's.
def test_stop_after_a_restart_with_a_file_it_cannot_use_is_the_launchers_failure() raises:
    var rig = _rig("stop-bad-file", 1)
    var texts = List[String]()
    texts.append("")
    texts.append("abc 1")
    texts.append("0 1")
    texts.append("-5 1")
    texts.append("4294967295 1")
    texts.append("4242")
    texts.append("4242 x")
    texts.append("4242 1 extra")
    for i in range(len(texts)):
        _write_record(rig, UNIT, texts[i])
        _assert_refusal(stop_error(rig.launcher, UNIT), "does not hold a process id and a start time")
    assert_true(exists(join(rig.steps_dir(), UNIT)))

    # A directory where the file is cannot be read.
    unlink(join(rig.steps_dir(), UNIT))
    mkdir_p(join(rig.steps_dir(), UNIT))
    _assert_refusal(stop_error(rig.launcher, UNIT), "cannot read")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
