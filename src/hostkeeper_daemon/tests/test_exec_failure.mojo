# =============================================================================
# test_exec_failure.mojo -- the process's own exec when it fails: the error is the operating system's, by its kind.
# =============================================================================
#
# The port of the failing arms of `exec` of crates/hostkeeper-daemon/src/packaged.rs. The Rust tests of that function exec a
# program that is not there (`an_exec_that_fails_returns_its_error_...`, ported in test_seed.mojo); these tests add what a
# successful exec cannot be tested for (it replaces the test's own process): each way the exec refuses.
#
# Deviations from the Rust: komira's `execv` takes the whole argv; `exec_program` puts the program's own name first.
# Not ported: an exec that succeeds. It replaces the process that runs the tests.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import IoError, chmod, join, mkdir, write_private

from hostkeeper_daemon.exec import PackagedExec, RealExec, exec_program
from hostkeeper_daemon_health.testing_scratch import Scratch


# Proves an exec of a program that is not there returns `NOT_FOUND` with the operating system's errno 2, and that `RealExec` is that
# function. Catches an exec that hides why it failed, or one that answers another kind.
def test_a_program_that_is_not_there_is_not_found() raises:
    var scratch = Scratch.new("exec-missing")
    var missing = scratch.join("no-such-program")
    var args = List[String]()
    args.append("one")
    var error = exec_program(missing, args)
    assert_equal(error.kind, IoError.NOT_FOUND, String(error))
    assert_equal(error.errno, 2)
    var through = RealExec().exec(missing, args)
    assert_true(through == error, String(through))
    _ = scratch^


# Proves a file that is not executable, and a directory, are refused with `PERMISSION_DENIED` (errno 13), naming no other kind.
# Catches an exec of a file without the execute bit being taken for a missing program.
def test_a_file_without_the_execute_bit_and_a_directory_are_permission_denied() raises:
    var scratch = Scratch.new("exec-denied")
    var plain = scratch.join("plain")
    write_private(plain, "#!/bin/sh\nexit 0\n".as_bytes())
    chmod(plain, 0o600)
    var denied = exec_program(plain, List[String]())
    assert_equal(denied.kind, IoError.PERMISSION_DENIED, String(denied))
    assert_equal(denied.errno, 13)

    var dir = scratch.join("a-directory")
    mkdir(dir)
    var of_dir = exec_program(dir, List[String]())
    assert_equal(of_dir.kind, IoError.PERMISSION_DENIED, String(of_dir))
    _ = scratch^


# Proves a path holding a NUL byte is refused before any exec as invalid input (errno 22). Catches a path cut at its NUL byte and
# run as another program.
def test_a_path_with_a_nul_byte_is_invalid_input() raises:
    var bad = String("/bin/true") + chr(0) + "x"
    var error = exec_program(bad, List[String]())
    assert_equal(error.kind, IoError.INVALID_INPUT, String(error))
    assert_equal(error.errno, 22)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
