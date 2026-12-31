# =============================================================================
# test_adapters.mojo -- the real adapters, each without the host's real service manager, processes or run directory: the
# systemd adapter over a scripted runner, the real runner over scripts of the test as its children, the `/proc` probe over a
# tree in a scratch directory, and the unlink of the stale registration socket in a scratch directory.
# =============================================================================
#
# The port of crates/hostkeeper-observe/tests/adapters.rs. Every test of the Rust file is ported under the same name with
# `test_` before it, with the same values and texts, except where the Mojo API differs:
#
# - The Rust tests run their own test binary as the child of the real runner (`this_binary`). A Mojo test binary cannot be
#   asked to run one test, so the children are `/bin/sh` scripts the test writes into its scratch directory: a script that
#   waits on a FIFO nobody writes (the Rust `child_reads_stdin_to_its_end`, a child that does not end until it is killed),
#   one that prints two lines, and one that prints the environment it was started with (the Rust
#   `child_prints_its_environment` and `child_runs_the_printing_child_through_the_real_runner`, which are not tests of their
#   own and are not ported). The test of the environment sets the six variables of the service manager and one more in its
#   own process, runs the script through the real runner, and takes them away again; the pure rule it stands on, `child_env`,
#   has tests of its own, added to those of the Rust file (`test_child_env_drops_exactly_the_six_of_the_service_manager`,
#   `test_child_env_with_nothing_left_is_refused`).
# - New in the Mojo port, for paths of the port the Rust tests do not reach:
#   `test_child_env_names_an_entry_with_no_equals_sign_by_the_whole_entry`,
#   `test_a_failure_text_reads_as_an_os_error_only_when_it_ends_in_errno_and_a_number`,
#   `test_the_proc_probe_reads_the_start_time_as_a_u64` and `test_the_proc_probe_stats_an_executable_it_cannot_read`.
# - The runner reads the child's whole output and counts it, so a child that prints without end runs to its deadline where
#   the Rust one is stopped at the cap; the test of the cap runs a child that prints and ends.
# - An operating-system error reads as the text of the system followed by `(os error N)`, the text `IoError` writes.
# - A deadline is in milliseconds.
# - `test_a_permission_error_is_surfaced` cannot fail as the user root (root removes a file from a directory closed to
#   writing): when the process is root (`geteuid() == 0`) it says so on standard output and ends at once, which the Rust test
#   does not. It runs, and holds, as any other user. The second half of the Rust test, a directory in the socket's place,
#   does not need another user, so it is a test of its own that runs as root too
#   (`test_a_directory_in_the_sockets_place_is_surfaced`).
#
# Every test is deterministic: the scripts end by themselves or are killed by the deadline given (zero), no test waits for
# a time, and every directory is below the test run's scratch directory.
# =============================================================================

from crypto import sha256
from libc.unix_socket import unix_listen
from runtime_paths import test_tmpdir
from std.os import getenv, setenv, unsetenv
from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_observe.command import MAX_STDOUT, ProcessRunner, _why, child_env
from hostkeeper_observe.error import ObserveError, RunError
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.limits import same_digest
from hostkeeper_observe.ports import (
    ActiveState,
    CommandOutput,
    UnitRestarts,
    UnitState,
)
from hostkeeper_observe.proc import ProcProbe, digest_open_file
from hostkeeper_observe.socket import REGISTER_SOCKET, unlink_stale_registration_socket
from hostkeeper_observe.systemd import SHOW_PROPERTIES, SystemdManager
from hostkeeper_steps._sys import (
    IoError,
    chmod,
    geteuid,
    join,
    lstat,
    mkdir,
    mkdir_p,
    mkfifo,
    open_nofollow,
    rename,
    symlink,
    write_private,
)
from hostkeeper_steps._text import utf8_lossy
from hostkeeper_steps.fakes import scratch

comptime UNIT: String = "tierstore@9301.service"
"""The unit every question of the systemd adapter is about."""


def _dir(name: String) raises -> String:
    """A new empty directory of the test, `name` below the test run's scratch directory (a short name: a socket's path has
    room for little more than a hundred bytes)."""
    return scratch(test_tmpdir(), "obs_" + name)


def _b(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for byte in text.as_bytes():
        out.append(byte)
    return out^


def _put(path: String, text: String) raises:
    """Writes the fixture `path` with `text`."""
    var data = _b(text)
    write_private(path, Span(data))


def _script(dir: String, name: String, body: String) raises -> String:
    """The path of the executable shell script `name` of `dir` that runs `body`."""
    var path = join(dir, name)
    _put(path, "#!/bin/sh\n" + body + "\n")
    chmod(path, 0o755)
    return path^


def _same_bytes(got: List[UInt8], want: List[UInt8], label: String = "") raises:
    """Both lists hold the same bytes."""
    assert_equal(len(got), len(want), label)
    for i in range(len(want)):
        assert_equal(Int(got[i]), Int(want[i]), label + " at byte " + String(i))


def _code(code: Optional[Int32]) -> Int:
    """The exit code, `-1000` for none (the child ended by a signal)."""
    if code:
        return Int(code.value())
    return -1000


def _printed(text: String) -> CommandOutput:
    """What a `systemctl show` that exited 0 printed."""
    return CommandOutput(Optional[Int32](Int32(0)), _b(text), False)


def _unit(active: ActiveState, sub: String, pid: Int) -> UnitState:
    """The state of the unit with the main process `pid` (none when 0) and no restarts."""
    var main_pid = Optional[UInt32]()
    if pid != 0:
        main_pid = Optional[UInt32](UInt32(pid))
    return UnitState(active, sub, main_pid, Optional[UnitRestarts]())


def _manager(runner: FakeCommandRunner) -> SystemdManager[FakeCommandRunner]:
    """The systemd adapter over `runner`, with a deadline of five seconds."""
    return SystemdManager(runner.copy(), UInt64(5000))


def _state_of(var answer: CommandOutput) raises -> UnitState:
    """The state of the unit when the runner answers `answer`; raises when the adapter gives an error."""
    var runner = FakeCommandRunner()
    runner.then(answer^)
    try:
        return _manager(runner).unit_state(UNIT)
    except e:
        raise Error("taken: an error, " + String(e))


def _error_of(runner: FakeCommandRunner) raises -> ObserveError:
    """The error of the adapter over `runner`; raises when it gives a state."""
    try:
        _ = _manager(runner).unit_state(UNIT)
    except e:
        return e.copy()
    raise Error("taken: a state was made of what the runner gave")


def _manager_error(why: String) -> ObserveError:
    """The error of the adapter about `UNIT`, with the reason `why`."""
    return ObserveError.manager(UNIT, why)


def _fails_on(var answer: CommandOutput, why: String) raises:
    """The adapter gives the manager error of `why` when the runner answers `answer`."""
    var runner = FakeCommandRunner()
    runner.then(answer^)
    var e = _error_of(runner)
    assert_true(e == _manager_error(why), why + ": " + String(e))


def _printed_with(code: Optional[Int32], stdout: List[UInt8], truncated: Bool) -> CommandOutput:
    return CommandOutput(code, stdout.copy(), truncated)


# Proves the adapter asks `systemctl show` of the state and restart properties for the one unit, with the unit after `--` so
# no name is read as an option, and within its deadline; a systemd that prints no `NRestarts` gives no restarts. Catches the
# adapter asking anything but that.
def test_systemd_asks_for_the_state_and_restart_properties_of_one_unit() raises:
    var runner = FakeCommandRunner()
    runner.then(
        _printed("ActiveState=active\nSubState=running\nMainPID=4242\nLoadState=loaded\n")
    )
    var manager = SystemdManager(runner.copy(), UInt64(5000))
    var got = manager.unit_state(UNIT)
    assert_true(got == _unit(ActiveState.ACTIVE, "running", 4242))
    var calls = runner.calls()
    assert_equal(len(calls), 1)
    var argv = calls[0].argv.copy()
    assert_equal(len(argv), 5)
    assert_equal(argv[0], "systemctl")
    assert_equal(argv[1], "show")
    assert_equal(argv[2], SHOW_PROPERTIES)
    assert_equal(argv[3], "--")
    assert_equal(argv[4], UNIT)
    assert_equal(Int(calls[0].deadline_ms), 5000)
    assert_equal(
        SHOW_PROPERTIES,
        "--property=ActiveState,SubState,MainPID,LoadState,NRestarts,Result,ExecMainCode,ExecMainStatus",
    )


def _shows(load: String, active: String, pid: String, want: ActiveState, want_pid: Int) raises:
    """A unit with the load state `load`, the active state `active` and the main process `pid` reads as `want`."""
    var got = _state_of(
        _printed("LoadState=" + load + "\nActiveState=" + active + "\nSubState=sub\nMainPID=" + pid + "\n")
    )
    assert_true(got == _unit(want, "sub", want_pid), load + " " + active + " " + pid)


# Proves each load state and active state systemd gives maps to its state of the port, and a main process 0 is none.
# Catches an `ActiveState` or `LoadState` read as the wrong state, and `MainPID=0` read as a process.
def test_systemd_states_map_to_the_port_states() raises:
    _shows("loaded", "active", "7", ActiveState.ACTIVE, 7)
    _shows("loaded", "reloading", "7", ActiveState.ACTIVE, 7)
    _shows("loaded", "refreshing", "7", ActiveState.ACTIVE, 7)
    _shows("loaded", "active", "0", ActiveState.ACTIVE, 0)
    _shows("loaded", "inactive", "0", ActiveState.INACTIVE, 0)
    _shows("loaded", "failed", "0", ActiveState.FAILED, 0)
    _shows("loaded", "activating", "9", ActiveState.ACTIVATING, 9)
    _shows("loaded", "deactivating", "9", ActiveState.DEACTIVATING, 9)
    _shows("not-found", "inactive", "0", ActiveState.NOT_FOUND, 0)
    _shows("masked", "inactive", "0", ActiveState.INACTIVE, 0)


# Proves an answer systemd did not give, or one this adapter cannot read, is never made into a state: a deadline passed, a
# code, a signal, a capped output, output that is not UTF-8, each property missing, a main process that is not a number and
# a state this daemon does not know are each an error with its text; and a runner with nothing scripted fails too. Catches an
# answer systemd did not give being made into a state.
def test_systemd_failures_are_errors_never_states() raises:
    var timed_out = FakeCommandRunner()
    timed_out.then_error(RunError.timed_out("systemctl"))
    var e = _error_of(timed_out)
    assert_true(
        e == _manager_error("systemctl did not finish within its deadline and was killed"), String(e)
    )

    var empty = List[UInt8]()
    var not_utf8 = List[UInt8]()
    not_utf8.append(UInt8(ord("L")))
    not_utf8.append(UInt8(0xFF))
    not_utf8.append(UInt8(ord("\n")))
    _fails_on(_printed_with(Optional[Int32](Int32(1)), empty, False), "systemctl show exited with code 1")
    _fails_on(_printed_with(Optional[Int32](), empty, False), "systemctl show exited with a signal")
    _fails_on(
        _printed_with(Optional[Int32](Int32(0)), _b("LoadState=loaded\n"), True),
        "systemctl show printed more than its cap",
    )
    _fails_on(
        _printed_with(Optional[Int32](Int32(0)), not_utf8, False),
        "systemctl show printed something that is not UTF-8",
    )
    _fails_on(
        _printed("ActiveState=active\nSubState=running\nMainPID=1\n"), "systemctl show printed no LoadState"
    )
    _fails_on(
        _printed("LoadState=loaded\nSubState=running\nMainPID=1\n"), "systemctl show printed no ActiveState"
    )
    _fails_on(
        _printed("LoadState=loaded\nActiveState=active\nMainPID=1\n"), "systemctl show printed no SubState"
    )
    _fails_on(
        _printed("LoadState=loaded\nActiveState=active\nSubState=running\n"),
        "systemctl show printed no MainPID",
    )
    _fails_on(
        _printed("LoadState=loaded\nActiveState=active\nSubState=running\nMainPID=-1\n"),
        "MainPID \"-1\" is not a number",
    )
    _fails_on(
        _printed("LoadState=loaded\nActiveState=maintenance\nSubState=x\nMainPID=0\n"),
        "ActiveState \"maintenance\" is not one this daemon knows",
    )
    # A runner with nothing scripted fails, and so does the adapter.
    var unscripted = FakeCommandRunner()
    var last = _error_of(unscripted)
    assert_true(last == _manager_error("there is no program to run"), String(last))


def _run_error(runner: ProcessRunner, argv: List[String], deadline_ms: UInt64) raises -> Tuple[Int, String, String]:
    """The kind, the program and the text of the error of the real runner's run of `argv`; raises when it ran."""
    try:
        _ = runner.run(argv, deadline_ms)
    except e:
        return (e.kind, e.program.copy(), String(e))
    raise Error("taken: the child ran")


# Proves the real runner gives a child's whole output and exit code, truncated to its cap and no further, and a child that
# fails exits with its own code. Catches the real runner losing a child's output or exit code, or reading past its cap.
def test_the_real_runner_reads_a_child_to_its_end() raises:
    var dir = _dir("runner_reads")
    var lines = _script(dir, "lines", "printf 'first line\\nsecond line\\n'")
    var failing = _script(dir, "failing", "exit 3")
    var argv = List[String]()
    argv.append(lines)
    var runner = ProcessRunner(MAX_STDOUT)
    var out = runner.run(argv, UInt64(60000))
    assert_equal(_code(out.exit_code), 0)
    assert_false(out.truncated)
    assert_equal(String(utf8_lossy(Span(out.stdout))), "first line\nsecond line\n")

    var capped = ProcessRunner(8).run(argv, UInt64(60000))
    assert_true(capped.truncated)
    _same_bytes(capped.stdout, _b("first li"))

    var refused_argv = List[String]()
    refused_argv.append(failing)
    var refused = runner.run(refused_argv, UInt64(60000))
    assert_equal(_code(refused.exit_code), 3)


# Proves a child that never ends does not hold the runner: past the deadline it is killed and the run is an error. The child
# waits on a FIFO nobody writes, so the deadline (zero) has passed before it could end by itself. Catches a child that never
# ends holding the runner.
def test_the_real_runner_kills_a_child_at_its_deadline() raises:
    var dir = _dir("runner_kills")
    var fifo = join(dir, "hold")
    mkfifo(fifo, 0o600)
    var program = _script(dir, "waits", "read line < '" + fifo + "'")
    var argv = List[String]()
    argv.append(program)
    var failed = _run_error(ProcessRunner(1024), argv, UInt64(0))
    assert_equal(failed[0], RunError.TIMED_OUT)
    assert_equal(failed[1], program)
    assert_equal(failed[2], program + " did not finish within its deadline and was killed")


def _manager_only() -> List[String]:
    """The variables systemd sets for the daemon's own process (`sd_notify`, `sd_listen_fds`)."""
    var out = List[String]()
    out.append("NOTIFY_SOCKET")
    out.append("WATCHDOG_USEC")
    out.append("WATCHDOG_PID")
    out.append("LISTEN_FDS")
    out.append("LISTEN_PID")
    out.append("LISTEN_FDNAMES")
    return out^


comptime KEPT_NAME: String = "HOSTKEEPER_TEST_KEPT"
"""A variable of the parent that is not the service manager's: the child keeps it."""


def _same_strings(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


# Proves the environment given to a child is the parent's less exactly the six variables of the service manager, in their
# order, and that names that only begin like one of them stay. Catches a manager's variable reaching a child, and a
# variable of the daemon dropped with them.
def test_child_env_drops_exactly_the_six_of_the_service_manager() raises:
    var environ = List[String]()
    environ.append("NOTIFY_SOCKET=@hostkeeper-test-notify")
    environ.append("PATH=/usr/bin")
    environ.append("WATCHDOG_USEC=30000000")
    environ.append("WATCHDOG_PID=1")
    environ.append("LISTEN_FDS=1")
    environ.append(KEPT_NAME + "=kept")
    environ.append("LISTEN_PID=1")
    environ.append("LISTEN_FDS_MORE=kept")
    environ.append("LISTEN_FDNAMES=admin")
    environ.append("NOTIFY_SOCKET_PATH=kept")
    var want = List[String]()
    want.append("PATH=/usr/bin")
    want.append(KEPT_NAME + "=kept")
    want.append("LISTEN_FDS_MORE=kept")
    want.append("NOTIFY_SOCKET_PATH=kept")
    var got = child_env("systemctl", environ)
    _same_strings(got, want)


# Proves an environment with nothing left of it once the six are dropped is refused with the program named, since an empty
# environment cannot be given to a child (the supervisor reads an empty list as the parent's own). Catches a child started
# with the parent's whole environment, the service manager's variables with it.
def test_child_env_with_nothing_left_is_refused() raises:
    var names = _manager_only()
    var only = List[String]()
    for i in range(len(names)):
        only.append(names[i] + "=1")
    var kinds = List[Int]()
    var texts = List[String]()
    for round in range(2):
        var environ = List[String]()
        if round == 0:
            environ = only.copy()
        try:
            _ = child_env("systemctl", environ)
        except e:
            kinds.append(e.kind)
            texts.append(String(e))
    assert_equal(len(kinds), 2)
    for i in range(2):
        assert_equal(kinds[i], RunError.FAILED)
        assert_equal(
            texts[i],
            "cannot run systemctl: nothing is left of the environment once the service manager's variables are dropped, and an empty one cannot be given",
        )


# Proves the real runner gives its child none of the service manager's variables: the notify socket, watchdog and passed
# sockets would reach a program it runs (`systemctl`), which would then speak to systemd as the daemon (systemd's own tools
# send their exit status to the notify socket when it is set). A process started with those variables, and one more, runs a
# child that prints its environment through the real runner: the child has the one more, and none of them.
def test_the_real_runner_gives_its_child_none_of_the_service_managers_variables() raises:
    var dir = _dir("runner_env")
    var printer = _script(dir, "prints", "exec /usr/bin/env")
    var names = _manager_only()
    names.append(KEPT_NAME)
    # What the process held under these names before is put back, in this test and not after it.
    var before = List[String]()
    for i in range(len(names)):
        before.append(getenv(names[i], ""))
        _ = setenv(names[i], "1", True)
    _ = setenv("NOTIFY_SOCKET", "@hostkeeper-test-notify", True)
    _ = setenv(KEPT_NAME, "kept", True)
    var failure = String()
    var out = CommandOutput(Optional[Int32](), List[UInt8](), False)
    var argv = List[String]()
    argv.append(printer)
    try:
        out = ProcessRunner(MAX_STDOUT).run(argv, UInt64(60000))
    except e:
        failure = String(e)
    for i in range(len(names)):
        if before[i] == "":
            _ = unsetenv(names[i])
        else:
            _ = setenv(names[i], before[i], True)
    assert_equal(failure, "")
    assert_equal(_code(out.exit_code), 0)
    var seen = List[String]()
    var text = utf8_lossy(Span(out.stdout))
    for piece in text.split("\n"):
        var line = String(piece)
        var cut = line.find("=").or_else(-1)
        if cut < 0:
            continue
        var name = String(line[byte=:cut])
        var kept = name == KEPT_NAME
        for i in range(len(names)):
            if name == names[i]:
                kept = True
        if kept:
            seen.append(line^)
    var want = List[String]()
    want.append(KEPT_NAME + "=kept")
    _same_strings(seen, want)


# Proves a program that cannot start, and an empty argv, are reported as such. Catches either being reported as a run.
def test_the_real_runner_reports_what_it_cannot_run() raises:
    var runner = ProcessRunner(1024)
    var none = _run_error(runner, List[String](), UInt64(1000))
    assert_equal(none[0], RunError.EMPTY)
    assert_equal(none[2], "there is no program to run")
    var dir = _dir("runner_missing")
    var missing = join(dir, "no-such-program")
    var argv = List[String]()
    argv.append(missing)
    var failed = _run_error(runner, argv, UInt64(1000))
    assert_equal(failed[0], RunError.FAILED)
    assert_equal(failed[1], missing)
    assert_true(failed[2].startswith("cannot run " + missing + ": "), failed[2])
    assert_true(
        failed[2].find("No such file or directory").or_else(-1) >= 0 or failed[2].find("ENOENT").or_else(-1) >= 0, failed[2]
    )


def _proc_entry(root: String, pid: Int, stat: String, exe: Optional[String]) raises -> String:
    """A `/proc`-shaped tree: `<root>/<pid>/stat` holding `stat`, and `<root>/<pid>/exe` a link to `exe` when given."""
    var dir = join(root, String(pid))
    mkdir_p(dir)
    _put(join(dir, "stat"), stat)
    if exe:
        symlink(exe.value(), join(dir, "exe"))
    return dir^


def _identity_error(probe: ProcProbe, pid: Int) raises -> ObserveError:
    """The error of the probe's identity of `pid`; raises when it read one."""
    try:
        _ = probe.identity(UInt32(pid))
    except e:
        return e.copy()
    raise Error("taken: an identity was read of " + String(pid))


def _stat_error(probe: ProcProbe, pid: Int) raises -> ObserveError:
    """The error of the probe's stat of the executable of `pid`; raises when it read one."""
    try:
        _ = probe.exe_stat(UInt32(pid))
    except e:
        return e.copy()
    raise Error("taken: a stat was read of " + String(pid))


def _digest_error(probe: ProcProbe, pid: Int) raises -> ObserveError:
    """The error of the probe's digest of the executable of `pid`; raises when it read one."""
    try:
        _ = probe.exe_digest(UInt32(pid))
    except e:
        return e.copy()
    raise Error("taken: a digest was read of " + String(pid))


# Proves the start time is read from field 22 of the stat line, even when the command name holds spaces and parentheses, and
# a stat line too short to have one, or with no command name, or missing, is an error naming the path. Catches the start time
# read from the wrong field, or shifted by a command name holding spaces and parentheses, and a stat line too short to have
# one read as a time.
def test_the_proc_probe_reads_the_start_time_from_field_22() raises:
    var root = _dir("proc_stat")
    var stat = "101 (tier) store)) S 1 101 101 0 -1 4194560 100 0 0 0 5 3 0 0 20 0 4 0 987654 123456 789\n"
    _ = _proc_entry(root, 101, stat, Optional[String]())
    var probe = ProcProbe(root)
    var identity = probe.identity(UInt32(101))
    assert_equal(Int(identity.pid), 101)
    assert_equal(Int(identity.start_time), 987654)

    var short = _proc_entry(root, 102, "102 (tierstore) S 1 2 3\n", Optional[String]())
    var e = _identity_error(probe, 102)
    assert_true(
        e == ObserveError.process(UInt32(102), join(short, "stat") + ": no start time in field 22"), String(e)
    )
    var no_paren = _proc_entry(root, 103, "garbage\n", Optional[String]())
    var f = _identity_error(probe, 103)
    assert_true(
        f == ObserveError.process(UInt32(103), join(no_paren, "stat") + ": no start time in field 22"), String(f)
    )
    var gone = join(join(root, "104"), "stat")
    var g = _identity_error(probe, 104)
    assert_true(
        g == ObserveError.process(UInt32(104), gone + ": No such file or directory (os error 2)"), String(g)
    )


# Proves the executable's digest and stat are taken of the file behind `exe`, and a link that opens but cannot be read (a
# directory) or a missing one is an error naming the path. Catches the executable's digest or stat taken of anything but the
# file behind `exe`.
def test_the_proc_probe_hashes_and_stats_the_file_behind_exe() raises:
    var root = _dir("proc_exe")
    var binary = join(root, "tierstore")
    var content = List[UInt8](length=100_000, fill=UInt8(ord("r")))
    write_private(binary, Span(content))
    _ = _proc_entry(root, 101, "x", Optional[String](binary))
    var probe = ProcProbe(root)
    var meta = lstat(binary).value()

    comptime if not CompilationTarget.is_macos():
        var stat = probe.exe_stat(UInt32(101))
        assert_equal(Int(stat.size), 100_000)
        assert_equal(Int(stat.mtime_secs), meta.mtime_ns // 1_000_000_000)
        assert_equal(Int(stat.mtime_nanos), meta.mtime_ns % 1_000_000_000)
    else:
        print("skipped: the stat of an executable is taken through O_PATH, a flag a Mac does not have")
    var digest = probe.exe_digest(UInt32(101))
    assert_true(same_digest(digest, sha256(Span(content))))

    # An `exe` that opens but cannot be read (a directory) is an error, not a digest.
    var dir_exe = _proc_entry(root, 106, "x", Optional[String](root))
    var e = _digest_error(probe, 106)
    assert_true(
        e == ObserveError.process(UInt32(106), join(dir_exe, "exe") + ": Is a directory (os error 21)"), String(e)
    )

    var gone = join(join(root, "105"), "exe")
    var missing = ObserveError.process(UInt32(105), gone + ": No such file or directory (os error 2)")

    comptime if not CompilationTarget.is_macos():
        var by_stat = _stat_error(probe, 105)
        assert_true(by_stat == missing, String(by_stat))
    var by_digest = _digest_error(probe, 105)
    assert_true(by_digest == missing, String(by_digest))


# Proves the stat of the executable is taken as a stat of the path takes it, with no right to read the file: `exe` links to a
# socket, which no one, root included, can open for reading, and its stat is read all the same (size 0, the socket's time),
# while its digest, which reads the file, is the error naming the path. Catches a stat that opens the executable for reading,
# which fails where the Rust `fs::metadata` does not (an executable the daemon's user may run but not read).
def test_the_proc_probe_stats_an_executable_it_cannot_read() raises:
    comptime if CompilationTarget.is_macos():
        print("skipped: the probe over /proc is the Linux one, and a Mac has no O_PATH")
        return
    var root = _dir("proc_noread")
    var sock = join(root, "s")
    _make_stale_socket(sock)
    var entry = _proc_entry(root, 107, "x", Optional[String](sock))
    var probe = ProcProbe(root)
    var meta = lstat(sock).value()
    var stat = probe.exe_stat(UInt32(107))
    assert_equal(Int(stat.size), 0)
    assert_equal(Int(stat.mtime_secs), meta.mtime_ns // 1_000_000_000)
    assert_equal(Int(stat.mtime_nanos), meta.mtime_ns % 1_000_000_000)
    var e = _digest_error(probe, 107)
    assert_true(
        e == ObserveError.process(UInt32(107), join(entry, "exe") + ": No such device or address (os error 6)"), String(e)
    )


# Proves the hash does not re-open the path: the file is replaced on disk after it was opened, as a release switch replaces a
# binary under a running process, and the digest is still the opened file's; the new file hashes as its own. Catches the hash
# re-opening the path.
def test_a_replaced_binary_on_disk_is_hashed_from_the_running_inode() raises:
    var dir = _dir("replaced")
    var path = join(dir, "tierstore")
    var running = List[UInt8](length=70_000, fill=UInt8(ord("1")))
    write_private(path, Span(running))
    var opened = open_nofollow(path, False)
    var next = join(dir, "tierstore-next")
    var upcoming = _b("the next release")
    write_private(next, Span(upcoming))
    rename(next, path)

    assert_true(same_digest(digest_open_file(opened), sha256(Span(running))))
    var on_disk = open_nofollow(path, False)
    assert_true(same_digest(digest_open_file(on_disk), sha256(Span(upcoming))))


def _unlinked(dir: String) raises -> Bool:
    """What the unlink of the stale registration socket in `dir` answers; raises when it refused."""
    try:
        return unlink_stale_registration_socket(dir)
    except e:
        raise Error("taken: refused, " + String(e))


def _there(path: String) raises -> Bool:
    """Whether anything, of any kind, is at `path`."""
    return Bool(lstat(path))


# Proves a socket file left behind (by an earlier agent) is removed at the start: the file stays after its listener is gone, the
# unlink says it removed one, and nothing is there after it. Catches a stale socket left by an earlier agent surviving the start.
def test_a_stale_register_socket_is_unlinked_at_start() raises:
    var dir = _dir("sock")
    var path = join(dir, REGISTER_SOCKET)
    _make_stale_socket(path)
    assert_true(_there(path), "the socket file stays after the listener")
    assert_true(_unlinked(dir))
    assert_false(_there(path))
    assert_equal(REGISTER_SOCKET, "register.sock")


def _make_stale_socket(path: String) raises:
    """Makes a real socket file at `path`, listens on it, and closes the listener again: the file stays."""
    var fd = unix_listen(path, 1)
    _ = fd^


# Proves a start is not refused because there was nothing to remove: the answer is that nothing was removed. Catches a start
# refused because there was nothing to remove.
def test_a_missing_one_is_fine() raises:
    var dir = _dir("sock_missing")
    assert_false(_unlinked(dir))


# Proves a file of another kind in the socket's place is removed too. Catches a file of another kind in the socket's place
# being left for a client to find.
def test_a_regular_file_there_is_removed_too() raises:
    var dir = _dir("sock_file")
    var path = join(dir, REGISTER_SOCKET)
    _put(path, "")
    assert_true(_unlinked(dir))
    assert_false(_there(path))


def _refused(dir: String) raises -> Tuple[String, String]:
    """The path and the text of the error of the unlink in `dir`; raises when it removed or found nothing."""
    try:
        _ = unlink_stale_registration_socket(dir)
    except e:
        return (e.path.copy(), String(e))
    raise Error("taken: the unlink did not fail in " + dir)


# Proves a failure to remove the socket is surfaced, not swallowed (the daemon refuses to start on it): the run directory is
# closed to writing, so the socket in it cannot be removed. As the user root this cannot fail, so the test says so and ends
# there (see the header); its other half, a directory in the socket's place, is
# test_a_directory_in_the_sockets_place_is_surfaced, which holds as root too.
# Catches a failure to remove the socket being swallowed.
def test_a_permission_error_is_surfaced() raises:
    if geteuid() == 0:
        print(
            "SKIP test_a_permission_error_is_surfaced: runs as root (euid 0), which may remove a file from a directory"
            " closed to writing; it holds as any other user"
        )
        return
    var dir = _dir("sock_perm")
    var run = join(dir, "run")
    mkdir(run)
    var path = join(run, REGISTER_SOCKET)
    _put(path, "")
    chmod(run, 0o555)
    var refused = _refused(run)
    chmod(run, 0o755)
    assert_equal(refused[0], path)
    assert_equal(
        refused[1],
        "cannot remove the stale registration socket " + path + ": Permission denied (os error 13)",
    )
    assert_true(_there(path))


# Proves a directory in the socket's place, which no user can unlink, is surfaced as the failure of that path and left as it
# is: the second half of the Rust a_permission_error_is_surfaced, a test of its own here so that it runs as root too. Catches
# a directory in the socket's place being skipped, or taken for a socket that was removed.
def test_a_directory_in_the_sockets_place_is_surfaced() raises:
    var dir = _dir("sock_dir")
    var blocked = join(dir, "blocked")
    mkdir_p(join(blocked, REGISTER_SOCKET))
    var found = _refused(blocked)
    assert_equal(found[0], join(blocked, REGISTER_SOCKET))
    assert_true(_there(join(blocked, REGISTER_SOCKET)))


# Proves an entry of the environment with no `=` is a variable named by the whole entry: it is kept when that is not one of
# the six, and dropped when it is. Catches an entry with no `=` being dropped, or taken for a name it is not.
def test_child_env_names_an_entry_with_no_equals_sign_by_the_whole_entry() raises:
    var environ = List[String]()
    environ.append("LISTEN_PID")
    environ.append("BARE")
    environ.append("PATH=/usr/bin")
    var want = List[String]()
    want.append("BARE")
    want.append("PATH=/usr/bin")
    _same_strings(child_env("systemctl", environ), want)


# Proves the error text of komira's runner reads as the operating system's error only when it ends `errno ` and a number: that
# number is then the system's error, and any other text (none, no digits, a number with a shorter text before it, another word
# before the number) stands as it is. Catches a program that failed for another reason being reported as a system error, and
# a failure to start losing its code.
def test_a_failure_text_reads_as_an_os_error_only_when_it_ends_in_errno_and_a_number() raises:
    assert_equal(_why("spawn failed: errno 2"), String(IoError.os(2)))
    assert_equal(_why("spawn failed: errno 13"), String(IoError.os(13)))
    assert_equal(_why(""), "")
    assert_equal(_why("no digits at the end"), "no digits at the end")
    assert_equal(_why("12345"), "12345")
    assert_equal(_why("error 2"), "error 2")
    assert_equal(_why("spawn failed: errnp 2"), "spawn failed: errnp 2")


def _stat_with_start(field: String) -> String:
    """A stat line whose field 22 is `field`, with no end of line after it."""
    return "101 (tierstore) S 1 101 101 0 -1 4194560 100 0 0 0 5 3 0 0 20 0 4 0 " + field


# Proves the start time is read as Rust's `u64::from_str` reads a number: a stat line that ends with the field and no end of
# line is read, a `+` before the digits is allowed, and a sign alone, a character that is not a digit, and a number past `u64`
# (and the largest number of `u64`, which still is one) are each an error naming the path. Catches a start time read from
# text that is no number, a number that wrapped, and the last field of a line lost for want of an end of line after it.
def test_the_proc_probe_reads_the_start_time_as_a_u64() raises:
    var root = _dir("proc_start")
    var probe = ProcProbe(root)
    _ = _proc_entry(root, 201, _stat_with_start("987654"), Optional[String]())
    assert_equal(Int(probe.identity(UInt32(201)).start_time), 987654)
    _ = _proc_entry(root, 202, _stat_with_start("+31"), Optional[String]())
    assert_equal(Int(probe.identity(UInt32(202)).start_time), 31)
    _ = _proc_entry(root, 203, _stat_with_start("18446744073709551615"), Optional[String]())
    assert_true(probe.identity(UInt32(203)).start_time == UInt64(18446744073709551615))
    var bad = List[String]()
    bad.append("+")
    bad.append("12x4")
    bad.append("18446744073709551616")
    bad.append("99999999999999999999")
    for i in range(len(bad)):
        var pid = 210 + i
        var entry = _proc_entry(root, pid, _stat_with_start(bad[i]), Optional[String]())
        var e = _identity_error(probe, pid)
        assert_true(
            e == ObserveError.process(UInt32(pid), join(entry, "stat") + ": no start time in field 22"),
            bad[i] + ": " + String(e),
        )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
