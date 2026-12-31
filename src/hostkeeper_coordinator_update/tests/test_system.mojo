# =============================================================================
# test_system.mojo -- the machine's process runner: what a program it starts
# is given, and what it answers.
# =============================================================================
#
# `SystemExec` (system.mojo) is the port of the real `Exec` and `ExecSealed`
# of crates/xtask/src/release/real.rs, over komira's `run_with_timeout`. These
# tests start `/bin/sh` by its absolute path, as the tests of `db-backup` do:
# a child that prints what it was given (its environment, its directory) and
# ends with a set status, in a scratch directory of the test's own.
# =============================================================================

from std.os import makedirs
from std.os.path import exists, realpath
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_coordinator_update._posix import chmod_path, close_fd, rename_path
from hostkeeper_coordinator_update.ports import Ran, Sealed
from hostkeeper_coordinator_update.system import SystemExec

comptime _SH = "/bin/sh"


def _scratch(name: String) raises -> String:
    var dir = test_tmpdir() + "/system_" + name
    makedirs(dir, exist_ok=True)
    return dir


def _text(bytes: List[UInt8]) -> String:
    return String(from_utf8_lossy=Span(bytes))


def _sh(script: String) -> List[String]:
    var args = List[String]()
    args.append(String("-c"))
    args.append(script)
    return args^


# Proves: a sealed run starts in the directory it is given, with exactly the
# environment it is given (a variable of the list is there, `HOME` of this
# process is not), and answers the child's stdout and stderr as printed and a
# failure for a nonzero status. Catches: a sealed run that leaks this
# process's environment to `gh`, ignores its directory, swaps the two
# outputs, or calls a failed child a success.
def test_a_sealed_run_gets_only_its_environment_and_directory() raises:
    var dir = _scratch("sealed")
    var env = List[String]()
    env.append(String("HK_PROBE=sealed"))
    var run = Sealed(
        String(_SH),
        _sh('printf "%s|%s|%s" "$HK_PROBE" "${HOME-unset}" "$(pwd -P)"; printf oops >&2; exit 3'),
        env^,
        dir.copy(),
    )
    var exec = SystemExec()
    var ran = exec.spawn_sealed(run)
    assert_false(ran.success)
    assert_equal(_text(ran.stdout), "sealed|unset|" + realpath(dir))
    assert_equal(_text(ran.stderr), "oops")


# Proves: a sealed run whose child exits 0 is a success. Catches: a status
# read as a failure whatever it is.
def test_a_sealed_run_that_exits_zero_is_a_success() raises:
    var dir = _scratch("sealed_ok")
    var run = Sealed(String(_SH), _sh("printf done"), List[String](), dir.copy())
    var exec = SystemExec()
    var ran = exec.spawn_sealed(run)
    assert_true(ran.success)
    assert_equal(_text(ran.stdout), "done")
    assert_equal(_text(ran.stderr), "")


# Proves: a plain run passes its arguments as they are and answers the
# child's output and status. Catches: arguments dropped or split, a nonzero
# status read as a success.
def test_a_run_passes_its_arguments_and_answers_the_status() raises:
    var exec = SystemExec()
    var args = _sh('printf "%s-%s" "$0" "$1"')
    args.append(String("first word"))
    args.append(String("second"))
    var ran = exec.spawn(String(_SH), args)
    assert_true(ran.success)
    assert_equal(_text(ran.stdout), "first word-second")
    var failed = exec.spawn(String(_SH), _sh("exit 1"))
    assert_false(failed.success)


# Proves: a program that is not there is an error naming it (the run could
# not start), for a plain and a sealed run alike. Catches: a missing `curl`
# or `gh` answered as a failed run with empty output instead of the reason.
def test_a_program_that_is_not_there_cannot_start() raises:
    var exec = SystemExec()
    var missing = String("/nonexistent/hk-system-probe")
    try:
        _ = exec.spawn(missing, List[String]())
        assert_true(False, "a missing program started")
    except e:
        assert_equal(String(e), "run_with_timeout: cannot start /nonexistent/hk-system-probe: errno 2")
    var dir = _scratch("missing")
    try:
        _ = exec.spawn_sealed(Sealed(missing.copy(), List[String](), List[String](), dir.copy()))
        assert_true(False, "a missing program started sealed")
    except e:
        assert_equal(String(e), "run_with_timeout: cannot start /nonexistent/hk-system-probe: errno 2")


def test_renaming_a_missing_path_raises_with_the_errno() raises:
    """Renaming a path that is not there raises a message naming both paths
    and errno 2, and creates nothing at the destination."""
    var dir = _scratch("rename")
    var src = dir + "/no-such-source"
    var dst = dir + "/destination"
    var got = String()
    try:
        rename_path(src, dst)
    except e:
        got = String(e)
    assert_equal(got, "rename " + src + " to " + dst + ": errno 2")
    assert_false(exists(dst))


def test_chmod_of_a_missing_path_raises_with_the_errno() raises:
    """Changing the mode of a path that is not there raises a message naming
    the path and errno 2."""
    var dir = _scratch("chmod")
    var path = dir + "/no-such-file"
    var got = String()
    try:
        chmod_path(path, 0o600)
    except e:
        got = String(e)
    assert_equal(got, "chmod " + path + ": errno 2")


def test_closing_a_negative_descriptor_is_left_alone() raises:
    """Closing a descriptor of -1 does nothing and returns, as the caller of a
    failed socketpair expects."""
    close_fd(Int32(-1))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
