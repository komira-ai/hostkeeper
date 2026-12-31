# =============================================================================
# test_manager.mojo -- `OpenrcServiceManager`: what each exit of `rc-service <service> status` reads as, the child pid
# supervise-daemon keeps, and every way a state cannot be read.
# =============================================================================
#
# The port of crates/hostkeeper-openrc/tests/manager.rs; all of its tests are ported, and one is new in the Mojo port,
# test_an_init_directory_that_cannot_be_looked_into_has_no_init_script. The command runner is the fake of
# `hostkeeper_observe.fake_io`; the init directory and the run directory are scratch directories, so no OpenRC and no host
# path is touched. Deviations from the Rust: the deadline is in milliseconds; the unit state is compared field by field (the
# state it reads, its words, its main pid, and that it has no restarts), which is the equality of Rust's `UnitState`; the
# cause of an unreadable `child_pid` (a directory in its place) is taken from reading the directory as text, as Rust takes it
# from `read_to_string`.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import debug_str
from hostkeeper_observe.error import ObserveError, RunError
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.ports import ActiveState, CommandOutput, UnitState
from hostkeeper_openrc.manager import (
    CHILD_PID,
    INIT_DIR,
    OPENRC_RUN_DIR,
    OpenrcServiceManager,
    parse_child_pid,
    state_of,
)
from hostkeeper_openrc.testing import name_of, parent_of
from hostkeeper_steps._sys import IoError, join, mkdir_p, read_text, symlink, write_atomic
from hostkeeper_steps.fakes import scratch

comptime DEADLINE_MS: UInt64 = 9000
"""The deadline every command is given."""


def _rep(text: String, times: Int) -> String:
    """`text` written `times` times."""
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    write_atomic(parent_of(path), name_of(path), text.as_bytes())


struct _Host(Movable):
    """A scratch init directory and run directory, a fake command runner, and a manager over all three."""

    var dir: String
    var runner: FakeCommandRunner
    var manager: OpenrcServiceManager[FakeCommandRunner]

    def __init__(out self, name: String) raises:
        var dir = scratch(test_tmpdir(), "openrc_manager_" + name)
        mkdir_p(join(dir, "init.d"))
        mkdir_p(join(dir, "run"))
        var runner = FakeCommandRunner()
        self.manager = OpenrcServiceManager[FakeCommandRunner](
            runner.copy(), DEADLINE_MS, join(dir, "init.d"), join(dir, "run")
        )
        self.runner = runner^
        self.dir = dir^

    def init_script(self, service: String) raises -> String:
        """An init script of `service`."""
        var path = join(join(self.dir, "init.d"), service)
        if service.byte_length() > 200:
            # A file of the longest name a directory takes cannot be written through its temporary name (`<name>.tmp` is
            # longer than any name); a link is as much an init script to the manager, which only looks that the name is there.
            symlink("/sbin/openrc-run", path)
        else:
            _put(path, "#!/sbin/openrc-run\n")
        return path

    def options_dir(self, service: String) raises -> String:
        """The directory of the options OpenRC keeps for `service`."""
        var dir = join(join(join(self.dir, "run"), "options"), service)
        mkdir_p(dir)
        return dir

    def child_pid_file(self, service: String, text: String) raises -> String:
        """The `child_pid` file of `service` with `text`."""
        var path = join(self.options_dir(service), CHILD_PID)
        _put(path, text)
        return path

    def exits(self, code: Optional[Int32]):
        """The next command ends with `code` (nothing: a signal)."""
        self.runner.then(CommandOutput(code.copy(), List[UInt8](), False))

    def state(self, unit: String) raises -> UnitState:
        """What the manager reads of `unit`."""
        return self.manager.unit_state(unit)

    def failure(self, unit: String) raises -> ObserveError:
        """The error the manager gives for `unit`; a state is an error of the test."""
        var error = ObserveError.manager("none", "no error")
        var did_fail = False
        try:
            _ = self.manager.unit_state(unit)
        except e:
            did_fail = True
            error = e.copy()
        if not did_fail:
            raise Error("the state of " + unit + " was read")
        return error^


def _status_argv(service: String) -> List[String]:
    """The command that asks for the state of `service`."""
    var argv = List[String]()
    argv.append("/sbin/rc-service")
    argv.append(service.copy())
    argv.append("status")
    return argv^


def _assert_called(host: _Host, want: List[String]) raises:
    """Fails unless exactly one command ran, `want` with the deadline."""
    var calls = host.runner.calls()
    assert_equal(len(calls), 1)
    assert_equal(len(calls[0].argv), len(want))
    for i in range(len(want)):
        assert_equal(calls[0].argv[i], want[i])
    assert_equal(calls[0].deadline_ms, DEADLINE_MS)


def _assert_state(
    got: UnitState, active: ActiveState, sub: String, main_pid: Optional[UInt32], what: String = ""
) raises:
    """Fails unless `got` is the state `active` with the words `sub`, the main pid, and no restarts."""
    assert_true(got.active == active, what + ": the state is " + String(got.active))
    assert_equal(got.sub, sub, what)
    assert_equal(Bool(got.main_pid), Bool(main_pid), what + ": the main pid is there or not")
    if main_pid:
        assert_equal(got.main_pid.value(), main_pid.value(), what)
    assert_false(Bool(got.restarts), what + ": restarts")


def _assert_error(got: ObserveError, unit: String, why: String) raises:
    """Fails unless `got` is the manager's error of `unit` with the words `why`."""
    var want = ObserveError.manager(unit, why)
    assert_true(got == want, String(got) + " is not " + String(want))


def _no_pid() -> Optional[UInt32]:
    return Optional[UInt32]()


# Proves the three host paths are OpenRC's: the init directory, the directory OpenRC keeps its run state in, and the name of
# the file that holds a supervised child's pid. Catches a path that was changed.
def test_the_host_paths_are_openrcs() raises:
    assert_equal(INIT_DIR, "/etc/init.d")
    assert_equal(OPENRC_RUN_DIR, "/run/openrc")
    assert_equal(CHILD_PID, "child_pid")


def _assert_reads(code: Int32, active: ActiveState, words: String) raises:
    var got = state_of(code)
    assert_true(Bool(got), "exit " + String(code) + " reads as a state")
    assert_true(got.value().active == active, "exit " + String(code))
    assert_equal(got.value().words, words)


# Proves each exit `rc-service status` gives is the state and the words OpenRC means by it: 0 started, 3 stopped, 4 stopping,
# 8 starting, 16 inactive, 32 crashed, 64 unsupervised. Catches an exit mapped to the wrong state, or a state and words that
# disagree.
def test_state_of_reads_each_exit_openrc_gives() raises:
    _assert_reads(0, ActiveState.ACTIVE, "started")
    _assert_reads(3, ActiveState.INACTIVE, "stopped")
    _assert_reads(4, ActiveState.DEACTIVATING, "stopping")
    _assert_reads(8, ActiveState.ACTIVATING, "starting")
    _assert_reads(16, ActiveState.INACTIVE, "inactive")
    _assert_reads(32, ActiveState.FAILED, "crashed")
    _assert_reads(64, ActiveState.FAILED, "unsupervised")


# Proves every other exit is no state: the ones next to the known codes (1, 2, 5, 7, 9, 15, 17, 31, 33, 63, 65), the ones
# past them (127, 128, 255) and a negative one. Catches a mapping by bit test or by range, which reads an exit OpenRC never
# gives as a state.
def test_state_of_reads_no_other_exit() raises:
    var codes: List[Int] = [1, 2, 5, 7, 9, 15, 17, 31, 33, 63, 65, 127, 128, 255, -1]
    for i in range(len(codes)):
        assert_false(Bool(state_of(Int32(codes[i]))), "exit " + String(codes[i]))


# Proves a child pid file reads as its digits, one line feed after them allowed, leading zeros allowed, and the largest pid
# a 32-bit number holds. Catches a reader that refuses the line feed `supervise-daemon` writes, or one that stops at 31 bits.
def test_parse_child_pid_takes_digits_and_one_line_feed() raises:
    assert_equal(parse_child_pid("123").value(), UInt32(123))
    assert_equal(parse_child_pid("123\n").value(), UInt32(123))
    assert_equal(parse_child_pid("1").value(), UInt32(1))
    assert_equal(parse_child_pid("007").value(), UInt32(7))
    assert_equal(parse_child_pid("4294967295").value(), UInt32.max)


# Proves a child pid file that is not digits and at most one line feed is no pid: empty, a bare line feed, zero in any
# spelling, letters, white space either side or two line feeds or a carriage return, a sign, two numbers, a number past 32
# bits (one past it, and one past 64 bits) and a non-ASCII digit. Catches a reader that trims, takes a sign, wraps a number
# that is too large, or reads a digit of another script.
def test_parse_child_pid_refuses_all_else() raises:
    var texts = List[String]()
    texts.append("")
    texts.append("\n")
    texts.append("0")
    texts.append("0\n")
    texts.append("000")
    texts.append("abc")
    texts.append("12 \n")
    texts.append(" 12")
    texts.append("12\n\n")
    texts.append("12\r\n")
    texts.append("-5")
    texts.append("+5")
    texts.append("1 2")
    texts.append("4294967296")
    texts.append("99999999999999999999")
    texts.append(chr(0x663))
    for i in range(len(texts)):
        assert_false(Bool(parse_child_pid(texts[i])), debug_str(texts[i]))


# Proves a service with no init script is not found, with the words `no init script` and no main pid, and that no command
# runs for it. Catches a manager that runs `rc-service` for a name nothing on the host defines.
def test_a_service_with_no_init_script_is_not_found_and_nothing_runs() raises:
    var host = _Host("no-script")
    _assert_state(host.state("hostkeeper"), ActiveState.NOT_FOUND, "no init script", _no_pid())
    assert_equal(len(host.runner.calls()), 0)


# Proves the child pid file of a service with no init script is not read: the state is not found, there is no main pid, and no
# command ran. Catches a manager that reads the pid before it looks for the script.
def test_a_child_pid_file_is_not_read_for_a_service_with_no_init_script() raises:
    var host = _Host("no-script-pid")
    _ = host.child_pid_file("hostkeeper", "123\n")
    var state = host.state("hostkeeper")
    assert_true(state.active == ActiveState.NOT_FOUND)
    assert_false(Bool(state.main_pid))
    assert_equal(len(host.runner.calls()), 0)


# Proves a link to nothing is an init script: the command runs and its exit is read. Catches a lookup that follows the link
# and reports a script that is there as not found.
def test_a_dangling_symlink_is_an_init_script() raises:
    var host = _Host("dangling")
    symlink(join(host.dir, "missing-target"), join(join(host.dir, "init.d"), "net.eth0"))
    host.exits(Optional[Int32](Int32(3)))
    _assert_state(host.state("net.eth0"), ActiveState.INACTIVE, "stopped", _no_pid())
    _assert_called(host, _status_argv("net.eth0"))


def _each_exit(code: Int32, active: ActiveState, sub: String) raises:
    var host = _Host("codes")
    _ = host.init_script("hostkeeper")
    host.exits(Optional[Int32](code))
    var what = "exit " + String(code)
    _assert_state(host.state("hostkeeper"), active, sub, _no_pid(), what)
    _assert_called(host, _status_argv("hostkeeper"))


# Proves each exit code is the state `rc-service` reports for it when the manager asks, through the command
# `/sbin/rc-service <service> status` with the deadline it was given, and that no pid is read for a state that is not started.
# Catches a manager that gives the deadline of another command, or the wrong argument vector.
def test_each_exit_code_is_the_state_rc_service_reports() raises:
    _each_exit(0, ActiveState.ACTIVE, "started")
    _each_exit(3, ActiveState.INACTIVE, "stopped")
    _each_exit(4, ActiveState.DEACTIVATING, "stopping")
    _each_exit(8, ActiveState.ACTIVATING, "starting")
    _each_exit(16, ActiveState.INACTIVE, "inactive")
    _each_exit(32, ActiveState.FAILED, "crashed")
    _each_exit(64, ActiveState.FAILED, "unsupervised")


# Proves an exit that is no state is an error that names the command and the code, never a state. Catches an unknown exit
# read as stopped or as failed.
def test_an_unknown_exit_code_is_an_error() raises:
    var host = _Host("unknown-code")
    _ = host.init_script("hostkeeper")
    host.exits(Optional[Int32](Int32(5)))
    _assert_error(
        host.failure("hostkeeper"), "hostkeeper", "/sbin/rc-service hostkeeper status exited 5, which is no state"
    )


# Proves a command that ended by a signal is an error that says so. Catches a missing exit code read as 0.
def test_an_end_by_a_signal_is_an_error() raises:
    var host = _Host("signal")
    _ = host.init_script("hostkeeper")
    host.exits(Optional[Int32]())
    _assert_error(host.failure("hostkeeper"), "hostkeeper", "/sbin/rc-service hostkeeper status ended by a signal")


# Proves a command that could not run is the manager's error with the words of the runner's. Catches a runner error that is
# dropped or turned into a state.
def test_a_command_that_could_not_run_is_an_error() raises:
    var host = _Host("runner-error")
    _ = host.init_script("hostkeeper")
    host.runner.then_error(RunError.failed("/sbin/rc-service", "No such file or directory"))
    _assert_error(
        host.failure("hostkeeper"), "hostkeeper", "cannot run /sbin/rc-service: No such file or directory"
    )


# Proves a command that timed out is the manager's error with the words of the runner's. Catches a timeout read as an exit.
def test_a_command_that_timed_out_is_an_error() raises:
    var host = _Host("timed-out")
    _ = host.init_script("hostkeeper")
    host.runner.then_error(RunError.timed_out("/sbin/rc-service"))
    _assert_error(
        host.failure("hostkeeper"),
        "hostkeeper",
        "/sbin/rc-service did not finish within its deadline and was killed",
    )


# Proves a started service has the pid in its `child_pid` file as its main pid. Catches a manager that never reads it.
def test_a_started_service_has_the_pid_in_its_child_pid_file() raises:
    var host = _Host("pid")
    _ = host.init_script("hostkeeper")
    _ = host.child_pid_file("hostkeeper", "123\n")
    host.exits(Optional[Int32](Int32(0)))
    _assert_state(host.state("hostkeeper"), ActiveState.ACTIVE, "started", Optional[UInt32](UInt32(123)))


# Proves a `child_pid` file with no line feed is a pid. Catches a reader that needs the line feed.
def test_a_child_pid_file_with_no_line_feed_is_a_pid() raises:
    var host = _Host("pid-bare")
    _ = host.init_script("hostkeeper")
    _ = host.child_pid_file("hostkeeper", "4567")
    host.exits(Optional[Int32](Int32(0)))
    assert_equal(host.state("hostkeeper").main_pid.value(), UInt32(4567))


# Proves a started service whose `child_pid` file does not exist has no main pid and is still started. Catches an absent file
# read as an error.
def test_a_started_service_without_a_child_pid_file_has_no_main_pid() raises:
    var host = _Host("pid-absent")
    _ = host.init_script("hostkeeper")
    host.exits(Optional[Int32](Int32(0)))
    _assert_state(host.state("hostkeeper"), ActiveState.ACTIVE, "started", _no_pid())


# Proves the same when the options directory of the service is there with no file in it. Catches a directory read as a file.
def test_a_started_service_with_an_options_directory_but_no_file_has_no_main_pid() raises:
    var host = _Host("pid-no-file")
    _ = host.init_script("hostkeeper")
    _ = host.options_dir("hostkeeper")
    host.exits(Optional[Int32](Int32(0)))
    assert_false(Bool(host.state("hostkeeper").main_pid))


# Proves a `child_pid` file that holds no pid (zero, empty, letters, white space after the digits) is an error that names the
# file and quotes what it holds. Catches a bad file read as no pid, which would show a service that runs as one with no
# process to check.
def test_a_child_pid_file_that_holds_no_pid_is_an_error_naming_the_file() raises:
    var texts = List[String]()
    texts.append("0")
    texts.append("")
    texts.append("abc")
    texts.append("12 \n")
    for i in range(len(texts)):
        var host = _Host("pid-bad")
        _ = host.init_script("hostkeeper")
        var path = host.child_pid_file("hostkeeper", texts[i])
        host.exits(Optional[Int32](Int32(0)))
        _assert_error(host.failure("hostkeeper"), "hostkeeper", path + " holds no pid: " + debug_str(texts[i]))


# Proves a `child_pid` that cannot be read (a directory in the file's place) is an error that names the file and says why.
# Catches an unreadable file read as an absent one.
def test_an_unreadable_child_pid_is_an_error_naming_the_file() raises:
    var host = _Host("pid-dir")
    _ = host.init_script("hostkeeper")
    var path = join(host.options_dir("hostkeeper"), CHILD_PID)
    mkdir_p(path)
    var cause = IoError.other("not taken")
    var failed = False
    try:
        _ = read_text(path)
    except e:
        failed = True
        cause = e.copy()
    assert_true(failed, "a directory is not readable as text")
    host.exits(Optional[Int32](Int32(0)))
    _assert_error(host.failure("hostkeeper"), "hostkeeper", path + ": " + String(cause))


# Proves the pid file is read only for a service that is started: a file that would be an error if it were read gives no main
# pid and no error for every other exit (3, 4, 8, 16, 32, 64). Catches a manager that reads the file whatever the state.
def test_the_child_pid_is_not_read_unless_the_service_is_started() raises:
    var codes: List[Int] = [3, 4, 8, 16, 32, 64]
    for i in range(len(codes)):
        var host = _Host("pid-not-active")
        _ = host.init_script("hostkeeper")
        _ = host.child_pid_file("hostkeeper", "not a pid")
        host.exits(Optional[Int32](Int32(codes[i])))
        var state = host.state("hostkeeper")
        assert_false(Bool(state.main_pid), "exit " + String(codes[i]))
        assert_false(state.active == ActiveState.ACTIVE, "exit " + String(codes[i]))


# Proves each service reads the pid file of its own directory, and the commands run in the order the states were asked for.
# Catches a manager that caches the first pid it read or reads another service's file.
def test_each_service_reads_its_own_child_pid() raises:
    var host = _Host("pid-per-service")
    _ = host.init_script("a")
    _ = host.init_script("b")
    _ = host.child_pid_file("a", "11\n")
    _ = host.child_pid_file("b", "22\n")
    host.exits(Optional[Int32](Int32(0)))
    host.exits(Optional[Int32](Int32(0)))
    assert_equal(host.state("b").main_pid.value(), UInt32(22))
    assert_equal(host.state("a").main_pid.value(), UInt32(11))
    var calls = host.runner.calls()
    assert_equal(len(calls), 2)
    assert_equal(calls[0].argv[1], "b")
    assert_equal(calls[1].argv[1], "a")
    assert_equal(calls[0].deadline_ms, DEADLINE_MS)
    assert_equal(calls[1].deadline_ms, DEADLINE_MS)
    assert_equal(len(calls[0].argv), 3)
    assert_equal(calls[0].argv[0], "/sbin/rc-service")
    assert_equal(calls[0].argv[2], "status")


# Proves a name that is no service name (empty, an option, hidden, a path that leaves the directory, a slash, a non-ASCII
# letter, an at sign) is an error that quotes the name, before the disk is looked at and before any command runs: a file the
# name would reach if it were joined to the init directory is there. Catches a name that reaches the disk or a command.
def test_a_name_that_is_no_service_name_is_an_error_before_the_disk_or_a_command() raises:
    var host = _Host("bad-name")
    _put(join(host.dir, "outside"), "")
    var units = List[String]()
    units.append("")
    units.append("-s")
    units.append(".hidden")
    units.append("../outside")
    units.append("a/b")
    units.append("café")
    units.append("a@b")
    for i in range(len(units)):
        _assert_error(
            host.failure(units[i]), units[i], debug_str(units[i]) + " is not the name of an OpenRC service"
        )
    assert_equal(len(host.runner.calls()), 0)


# Proves a name of 255 bytes is looked up and its command run, and one of 256 is refused: the longest name a file can have.
# Catches a limit off by one in either direction.
def test_a_name_of_255_bytes_is_looked_up_and_one_of_256_is_refused() raises:
    var host = _Host("name-length")
    var longest = _rep("a", 255)
    _ = host.init_script(longest)
    host.exits(Optional[Int32](Int32(3)))
    assert_true(host.state(longest).active == ActiveState.INACTIVE)
    var too_long = _rep("a", 256)
    _assert_error(
        host.failure(too_long), too_long, debug_str(too_long) + " is not the name of an OpenRC service"
    )
    assert_equal(len(host.runner.calls()), 1)


# Proves an init directory that cannot be looked into (one that is a file, so that no name below it can be looked up) holds no
# init script: the state is not found with the words `no init script`, and no command runs. Catches a lookup that fails with
# an error where the Rust has no script, or that runs `rc-service` for a script it could not look for.
def test_an_init_directory_that_cannot_be_looked_into_has_no_init_script() raises:
    var host = _Host("init-is-a-file")
    var not_a_directory = join(host.dir, "init-file")
    _put(not_a_directory, "a file\n")
    var manager = OpenrcServiceManager[FakeCommandRunner](
        host.runner.copy(), DEADLINE_MS, not_a_directory, join(host.dir, "run")
    )
    _assert_state(manager.unit_state("hostkeeper"), ActiveState.NOT_FOUND, "no init script", _no_pid())
    assert_equal(len(host.runner.calls()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
