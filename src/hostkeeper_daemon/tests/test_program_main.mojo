# =============================================================================
# test_program_main.mojo -- the entry point of the `hostkeeper` binary: the two environment variables it reads, the image of the
# process, the arguments of the process and `host_main`, which hands them to the command line.
# =============================================================================
#
# The port of `main` and `systemd_vars` of crates/hostkeeper-daemon/src/cli.rs (lines 265 to 316), which the Rust tests reach only
# through `run_from` (ported in test_seed and test_activate_lock).
#
# Deviations from the Rust, all of the shape of the language:
#   * The environment of the test process is changed (`setenv`, `unsetenv`) and each test puts back what it found unset: tests of
#     one file run one after the other in one process.
#   * `host_exe`'s failure (an image that cannot be read) is reached through `image_of`, the function `host_exe` is made of, given
#     a path with nothing at its end; `/proc/self/exe` itself is always readable on Linux.
#   * `host_main` reads the arguments of the test program, which are no command of the binary, so what it answers is compared
#     with `run_from` over the same arguments with captured streams: the exit status the command line asks for.
#
# Not ported: none whole.
# =============================================================================

from std.os import setenv, unsetenv
from std.sys import argv
from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import lstat, real_path, symlink, write_private

from hostkeeper_daemon.cli import run_from
from hostkeeper_daemon.cli_notify import SystemdVars
from hostkeeper_daemon.defaults import NOTIFY_SOCKET, WATCHDOG_USEC
from hostkeeper_daemon.exec import RealExec
from hostkeeper_daemon.packaged import packaged_binaries
from hostkeeper_daemon.program import host_exe, host_main, image_of, process_args, systemd_vars
from hostkeeper_daemon.streams import Streams
from hostkeeper_daemon_health.testing_scratch import Scratch


# Both variables not set.
def _clear():
    _ = unsetenv(NOTIFY_SOCKET)
    _ = unsetenv(WATCHDOG_USEC)


# Proves a process systemd set nothing for has no systemd variables: neither the notify socket nor the watchdog's timeout.
# Catches a variable that is not set read as an empty value, or as the default the lookup was asked with.
def test_no_variable_set_is_none() raises:
    _clear()
    assert_true(systemd_vars() == SystemdVars.none())
    assert_false(Bool(systemd_vars().notify_socket))
    assert_false(Bool(systemd_vars().watchdog_usec))


# Proves both variables are read as they are set: the notify socket's address and the watchdog's microseconds, each in its own
# field. Catches the two fields swapped, or a value cut or changed.
def test_both_variables_are_read_as_set() raises:
    _clear()
    _ = setenv(NOTIFY_SOCKET, "/run/hostkeeper/notify")
    _ = setenv(WATCHDOG_USEC, "30000000")
    var found = systemd_vars()
    _clear()
    assert_true(found == SystemdVars(Optional[String]("/run/hostkeeper/notify"), Optional[String]("30000000")))


# Proves a variable that is set to nothing is `Some("")` (as `var_os` gives it), not "not set", and that each variable is judged on
# its own: the notify socket set empty with the watchdog's timeout not set, then the reverse. Catches an empty value read as not
# set, or one variable's state given to the other.
def test_an_empty_value_is_set_and_each_variable_stands_alone() raises:
    _clear()
    _ = setenv(NOTIFY_SOCKET, "")
    var socket_only = systemd_vars()
    _clear()
    _ = setenv(WATCHDOG_USEC, "")
    var watchdog_only = systemd_vars()
    _clear()
    assert_true(socket_only == SystemdVars(Optional[String](""), Optional[String]()))
    assert_true(watchdog_only == SystemdVars(Optional[String](), Optional[String]("")))


# Proves the image of a process is the real path its link leads to, every link on the way resolved, and an image that cannot be
# read is the empty text. Catches a link given back as it is, or an error that is not the empty text.
def test_the_image_is_the_real_path_and_empty_when_it_cannot_be_read() raises:
    var scratch = Scratch.new("program-image")
    var real = scratch.join("image")
    write_private(real, String("binary").as_bytes())
    var link = scratch.join("link")
    symlink(real, link)
    var second = scratch.join("second")
    symlink(link, second)
    assert_equal(image_of(second), real_path(real))
    assert_equal(image_of(scratch.join("no-such-image")), "")
    _ = scratch^


# Proves `host_exe` is this process's image: the real path of `/proc/self/exe`, an absolute path of a file that is there. Catches
# an empty answer on a Linux host, or a path that is not the program's.
def test_the_host_image_is_the_real_path_of_the_process() raises:
    var exe = host_exe()
    comptime if CompilationTarget.is_macos():
        # A Mac has no `/proc/self/exe`: the image is the real path of the program as it was started, when that was by an absolute
        # path, and empty otherwise.
        var started = String(argv()[0])
        if not started.startswith("/"):
            assert_equal(exe, "")
            return
        assert_equal(exe, real_path(started))
    else:
        assert_equal(exe, real_path("/proc/self/exe"))
    assert_true(exe.startswith("/"), exe)
    assert_true(Bool(lstat(exe)), "the image is there: " + exe)


# Proves the arguments of the process are the program's own, its name first, each as the process was given it. Catches an argument
# lost or put out of order.
def test_the_process_arguments_are_the_programs_own() raises:
    var process = argv()
    var args = process_args()
    assert_true(len(args) >= 1, "the program's name comes first")
    assert_equal(len(args), len(process))
    for i in range(len(process)):
        assert_equal(args[i], String(process[i]))


# Proves `host_main` runs the command line the process was given with the image, the packaged paths and the variables of the
# process, and answers its exit status: the same one `run_from` answers over those, whatever the arguments of the test program
# are. Catches an entry point that runs with arguments, an image or variables that are not the process's.
def test_host_main_answers_the_exit_status_of_the_command_line() raises:
    _clear()
    var expected = run_from(
        process_args(), host_exe(), packaged_binaries(), systemd_vars(), RealExec(), Streams.captured()
    )
    assert_equal(host_main(), expected)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
