# =============================================================================
# test_ready_file.mojo -- the readiness notice as a file (`--ready-file`, `notify.ReadyFile`): what the init script of the Alpine
# package waits for after an OpenRC start, having removed it before. The daemon writes it, with its pid, once its boot work is over,
# and removes nothing.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/ready_file.rs, all four tests:
# `the_ready_file_is_written_with_the_pid_when_ready`, `a_ready_file_that_cannot_be_written_is_an_error`,
# `the_start_writes_the_ready_file_once_the_boot_work_is_over` and `the_ready_file_flag_excludes_the_systemd_notice`.
#
# Not ported: none.
#
# How the Rust seams read here:
#
#   * `Rig::new` is `StdHost.new()`; `rig.scratch.path().join(x)` is `rig.rig.dir.join(x)`.
#   * `std::process::id()` is `_sys.getpid()`; `daemon_flags(&[..])` is `testing_cli.daemon_flags` and its `expect_err` form is
#     `testing_cli.refused`; `ErrorKind::ArgumentConflict` is `UsageError.ARGUMENT_CONFLICT`.
#   * The start's `drop(started)` is `started^.end()`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, lstat, mkdir, read_text, write_private

from hostkeeper_daemon._sys import getpid
from hostkeeper_daemon.cli_notify import notifier
from hostkeeper_daemon.notify import ReadyFile, ReadyNotifier
from hostkeeper_daemon.start import startup_notifying
from hostkeeper_daemon.testing_cli import daemon_flags, refused
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.usage_error import UsageError


def _args(*items: String) -> List[String]:
    """The items as a list."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _there(path: String) raises -> Bool:
    """Whether something is at `path` (a link is not followed)."""
    return Bool(lstat(path))


def _fails[N: ReadyNotifier](notice: N) -> Bool:
    """Whether the notice `notice` is an error."""
    try:
        notice.ready()
    except:
        return True
    return False


# Proves the notice writes the pid of this process and a line feed, over a file that was there, with no temporary file left beside
# it; making the notifier changes nothing on disk. Catches a ready file written half, or with what is not this process.
def test_the_ready_file_is_written_with_the_pid_when_ready() raises:
    var rig = StdHost.new("ready-file-write")
    var path = rig.rig.dir.join("ready")
    write_private(path, "1\n".as_bytes())
    var notice = ReadyFile(path)
    assert_equal(notice.path(), path)
    assert_equal(read_text(path), "1\n")
    notice.ready()
    assert_equal(read_text(path), String(getpid()) + "\n")
    assert_false(_there(rig.rig.dir.join("ready.tmp")))


# Proves a file in a directory that is gone, and one whose place is a directory, are each an error, and the directory is left as it
# is. Catches a notice that cannot be written read as done.
def test_a_ready_file_that_cannot_be_written_is_an_error() raises:
    var rig = StdHost.new("ready-file-errors")
    var gone = rig.rig.dir.join("gone") + "/ready"
    assert_true(_fails(ReadyFile(gone)))
    var dir = rig.rig.dir.join("a-dir")
    mkdir(dir)
    assert_true(_fails(ReadyFile(dir)))
    var left = lstat(dir)
    assert_true(Bool(left), "the directory is left as it is")
    _ = rig^


# Proves the start of the daemon with the file's notifier writes the file once the boot work is over, and the notifier made from the
# flags writes nothing before. Catches a start that is told ready before its boot work (or never).
def test_the_start_writes_the_ready_file_once_the_boot_work_is_over() raises:
    var rig = StdHost.new("ready-file-start")
    var path = rig.rig.dir.join("ready")
    var flags = daemon_flags(_args("--ready-file", path))
    var made = notifier(flags, Optional[String]("/nowhere.sock"))
    assert_false(_there(path), "nothing is written before the start")
    var started = startup_notifying(rig.settings(), rig.ports(), own_version(), made)
    started^.end()
    assert_equal(read_text(path), String(getpid()) + "\n")
    _ = rig^


# Proves `--ready-file` is the file, no flag is none, and the two notices together are refused as a conflict of arguments. Catches
# the flags read wrong.
def test_the_ready_file_flag_excludes_the_systemd_notice() raises:
    var flags = daemon_flags(_args("--ready-file", "/run/r"))
    assert_true(Bool(flags.ready_file))
    assert_equal(flags.ready_file.value(), "/run/r")
    assert_false(Bool(daemon_flags(List[String]()).ready_file))
    var both = refused(_args("daemon", "--ready-file", "/run/r", "--notify-systemd"))
    assert_equal(both.kind, UsageError.ARGUMENT_CONFLICT)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
