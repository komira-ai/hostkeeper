# =============================================================================
# test_stage_programs.mojo -- how the stage touches the disk and runs a program: the host's disk under a root, the lock wait the stage asks its
# waiter for, and the host's programs run with the environment they are given and the arguments given.
# =============================================================================
#
# The port of the disk, wait and host-programs tests of crates/hostkeeper-daemon/src/maintenance_hook/linux/stage_tests.rs, and three new tests
# of `HostPrograms`. The Rust test of the programs ran a re-executed child of the test binary with an empty environment; Mojo has no empty
# environment (komira reads one as "inherit", decision S4), so the test runs a script of /bin/sh from the scratch directory that prints its
# arguments and its environment, and pins what `HostPrograms` promises: the arguments exactly as given, `LC_ALL=C` and no `LANGUAGE`.
#
# - test_the_host_disk_makes_and_measures_under_its_root: the host's disk makes a directory and its parents under its root, reads a free space no
#   larger than the filesystem's total, and names the directory when it cannot (a missing directory to measure, a directory under a file).
#   Catches a free space read from the wrong path, or an error that does not say which.
# - test_a_wait_asks_its_waiter_for_the_seconds_given: the waiter is asked for exactly the seconds each time, once per wait, in order, and the
#   stage's wait of a held lock over a bound of 3 asks for 2 and then 1. Nothing is timed. Catches a wait that is not made (a busy retry of the package
#   manager), or one of a duration other than the seconds asked for.
# - test_the_host_programs_run_with_the_environment_they_are_given: a command and a listing of the host's programs run /bin/sh with exactly the
#   arguments given, in the C locale (`LC_ALL=C`) and with no `LANGUAGE`. Catches a runner that passes the hook's own locale on to apt, dnf or apk
#   (their output is parsed in English), or that adds or drops an argument.
# - test_a_host_listing_gives_the_lines_and_the_exit_of_a_program: a listing returns the lines the program wrote on its standard output and its exit
#   code, a non-zero one included. Catches a listing that drops the last line, or reports 0 for a failed program.
# - test_a_host_listing_of_a_missing_program_raises_the_spawn_text: a listing of a program that does not exist raises a text, not an exit code.
#   Catches a program that could not start read as a run with no output and no exit.
# - test_a_host_command_of_a_missing_program_is_a_failure: a command of a program that does not exist raises the spawn failure. Catches a program
#   that could not start read as a success.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.look_apt import APT_GET
from hostkeeper_daemon_maintenance.stage_calls import Busy, Calls, REASON_BUSY, REASON_LISTING_FAILED
from hostkeeper_daemon_maintenance.stage_programs import HostDisk, HostPrograms
from hostkeeper_daemon_maintenance.testing_look import put, scratch
from hostkeeper_daemon_maintenance.testing_stage import Answer, FakeHost, joined, numbers
from hostkeeper_daemon_maintenance.testing_tool import args
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure
from libc.path_calls import statvfs


def test_the_host_disk_makes_and_measures_under_its_root() raises:
    var root = scratch("stage-disk")
    var host = HostRoot.at(root)
    var disk = HostDisk(HostRoot.at(root))
    disk.make_dir("/var/cache/stage/apk")
    assert_true(host.is_dir("/var/cache/stage/apk"))
    var usage = statvfs(root)
    var free = disk.free_bytes("/var/cache/stage/apk")
    assert_true(free <= UInt64(usage.total_bytes), String(free))
    var missing = String()
    try:
        _ = disk.free_bytes("/missing")
    except e:
        missing = e
    assert_true(missing.startswith("the free space of /missing could not be read: "), missing)
    put(root, "/file", "")
    var made = String()
    try:
        disk.make_dir("/file/sub")
    except e:
        made = e
    assert_true(made.startswith("/file/sub could not be made: "), made)
    assert_true(disk == HostDisk(HostRoot.at(root)))
    assert_true(disk != HostDisk(HostRoot.at(root + "/var")))


def test_a_wait_asks_its_waiter_for_the_seconds_given() raises:
    var fake = FakeHost()
    fake.wait(2)
    fake.wait(1)
    fake.wait(0)
    assert_equal(numbers(fake.waits()), "2,1,0")

    var held = FakeHost()
    held.always(args("update", "-qq"), Answer.ran(100, "", "E: Could not get lock /var/lib/apt/lists/lock"))
    var calls = Calls[FakeHost, FakeHost](APT_GET, held.copy(), held.copy(), 3)
    var reason = String()
    try:
        _ = calls.command("apt-get update", args("update", "-qq"), Busy.apt(), REASON_LISTING_FAILED, 600)
    except e:
        reason = e.reason
    assert_equal(reason, REASON_BUSY)
    assert_equal(numbers(held.waits()), "2,1")


def _env_script(root: String) raises -> String:
    """A script that prints each argument it was given as `arg:<text>` and then its environment, one `NAME=value` a line."""
    var path = root + "/env.sh"
    put(root, "/env.sh", "for a in \"$@\"; do printf 'arg:%s\\n' \"$a\"; done\nenv\n")
    return path


def _has(lines: List[String], line: String) -> Bool:
    for i in range(len(lines)):
        if lines[i] == line:
            return True
    return False


def _starts(lines: List[String], prefix: String) -> Bool:
    for i in range(len(lines)):
        if lines[i].startswith(prefix):
            return True
    return False


def _split(text: String) -> List[String]:
    var out = List[String]()
    var parts = text.split("\n")
    for i in range(len(parts)):
        out.append(String(parts[i]))
    return out^


def test_the_host_programs_run_with_the_environment_they_are_given() raises:
    var root = scratch("stage-programs-env")
    var script = _env_script(root)
    var given = args(script, "one", "two words", "--flag=3")

    var output = HostPrograms().command("/bin/sh", given, 60)
    assert_true(Bool(output.code) and output.code.value() == 0, "the script did not exit 0")
    var printed = _split(output.stdout_text())
    assert_true(_has(printed, "arg:one"))
    assert_true(_has(printed, "arg:two words"))
    assert_true(_has(printed, "arg:--flag=3"))
    assert_false(_has(printed, "arg:" + script), "the script's own path is not an argument")
    assert_true(_has(printed, "LC_ALL=C"), "the command runs in the C locale")
    assert_false(_starts(printed, "LANGUAGE="), "no LANGUAGE reaches the command")

    var lines = List[String]()
    var code = HostPrograms().listing("/bin/sh", given, 60, lines)
    assert_true(Bool(code) and code.value() == 0, "the listing did not exit 0")
    assert_true(_has(lines, "arg:one"))
    assert_true(_has(lines, "arg:two words"))
    assert_true(_has(lines, "arg:--flag=3"))
    assert_true(_has(lines, "LC_ALL=C"), "the listing runs in the C locale")
    assert_false(_starts(lines, "LANGUAGE="), "no LANGUAGE reaches the listing")


def test_a_host_listing_gives_the_lines_and_the_exit_of_a_program() raises:
    var root = scratch("stage-programs-lines")
    var path = root + "/lines.sh"
    put(root, "/lines.sh", "printf 'one\\ntwo\\nthree'\nexit 3\n")
    var lines = List[String]()
    var code = HostPrograms().listing("/bin/sh", args(path), 60, lines)
    assert_true(Bool(code) and code.value() == 3, "the exit code is the program's")
    assert_equal(joined(lines), "one two three")


def test_a_host_listing_of_a_missing_program_raises_the_spawn_text() raises:
    var root = scratch("stage-programs-missing-listing")
    var lines = List[String]()
    var why = String()
    try:
        _ = HostPrograms().listing(root + "/no-such-program", args("x"), 60, lines)
    except e:
        why = e
    assert_true(why.byte_length() > 0, "no text for a program that could not start")
    assert_false(why.startswith("killed after"), why)
    assert_equal(len(lines), 0)


def test_a_host_command_of_a_missing_program_is_a_failure() raises:
    var root = scratch("stage-programs-missing-command")
    var kind = -1
    try:
        _ = HostPrograms().command(root + "/no-such-program", args("x"), 60)
    except e:
        kind = e.kind
    assert_equal(kind, ToolFailure.SPAWN)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
