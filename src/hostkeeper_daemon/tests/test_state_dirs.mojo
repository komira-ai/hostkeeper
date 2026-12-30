# =============================================================================
# test_state_dirs.mojo -- the state directories the daemon makes at start, so that a Mac (no tmpfiles) boots: the packages
# directory (0711), the hooks directory (0700) and the daemon's run directory (0700).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/state_dirs.rs, whole (6 tests):
# an_empty_root_gets_the_packages_and_hooks_directories_with_their_modes,
# a_file_or_a_link_where_a_directory_belongs_stops_the_start_naming_the_path,
# existing_directories_keep_their_modes_and_contents,
# a_file_or_a_link_at_the_hooks_path_stops_the_start_naming_it,
# a_file_where_a_parent_directory_belongs_stops_the_start and
# the_run_directory_is_made_or_set_0700_and_a_file_there_stops_the_start.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, join, lstat, mkdir, mkdir_p, read_text, remove_tree, symlink, unlink, write_private
from libc.path_calls import FileKind

from hostkeeper_daemon.defaults import DEFAULT_LAUNCHD_UNLOAD_SECS
from hostkeeper_daemon.layout import RUN_SUBDIR, ensure_state_dirs
from hostkeeper_daemon.prune import DEFAULT_KEEP_VERSIONS
from hostkeeper_daemon.settings import DEFAULT_PACKAGE_LOCK_WAIT_SECS, Settings
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime NOT_A_DIRECTORY = "is not a directory"


# The permission bits of `path`, not followed.
def _mode(path: String) raises -> Int:
    var found = lstat(path)
    assert_true(Bool(found), msg=path + " is there")
    return Int(found.value().mode) & 0o7777


def _is_dir(path: String) raises -> Bool:
    var found = lstat(path)
    return Bool(found) and found.value().kind == FileKind.DIRECTORY


def _put(path: String, text: String) raises:
    write_private(path, text.as_bytes())


def _settings(root: String) -> Settings:
    return Settings(
        join(root, "hostkeeper.toml"),
        join(root, "var/lib/updater/state"),
        join(root, "var/lib/hostkeeper/packages"),
        join(root, "var/lib/hostkeeper/facts.json"),
        join(root, "run"),
        UInt32(0),
        DEFAULT_PACKAGE_LOCK_WAIT_SECS,
        DEFAULT_KEEP_VERSIONS,
        DEFAULT_LAUNCHD_UNLOAD_SECS,
    )


# The error `ensure_state_dirs` stops the start with; the test fails when it does not stop it.
def _stopped(settings: Settings) raises -> StartError:
    try:
        ensure_state_dirs(settings)
    except e:
        return e.copy()
    raise Error("ensure_state_dirs did not stop the start")


# `error` is an I/O error naming `path`.
def _names(error: StartError, path: String) raises:
    assert_equal(error.kind, StartError.IO, String(error))
    assert_equal(error.path, path, String(error))


# Proves that on an empty root each directory tmpfiles makes is there after the call, with its mode (the packages directory 0711,
# as tmpfiles makes it, the hooks directory 0700). Catches a daemon that reads `--packages-dir` before making it, makes it
# listable by other users, or makes it one a service's user cannot pass through.
def test_an_empty_root_gets_the_packages_and_hooks_directories_with_their_modes() raises:
    var scratch = Scratch.new("state-dirs-empty")
    var settings = _settings(scratch.path)
    ensure_state_dirs(settings)
    assert_equal(_mode(settings.packages_dir), 0o711)
    var hooks = join(scratch.path, "var/lib/updater/hooks")
    assert_equal(_mode(hooks), 0o700)
    assert_true(_is_dir(hooks))
    _ = scratch^


# Proves a packages path that is a file, or a link (to a directory even), stops the start, naming the path and saying it is not a
# directory. Catches a start that goes on past either.
def test_a_file_or_a_link_where_a_directory_belongs_stops_the_start_naming_the_path() raises:
    var scratch = Scratch.new("state-dirs-refused")
    var settings = _settings(scratch.path)
    mkdir_p(join(scratch.path, "var/lib/hostkeeper"))

    _put(settings.packages_dir, "x")
    var error = _stopped(settings)
    _names(error, settings.packages_dir)
    assert_true(NOT_A_DIRECTORY in String(error), String(error))

    unlink(settings.packages_dir)
    var target = join(scratch.path, "elsewhere")
    mkdir(target)
    symlink(target, settings.packages_dir)
    var linked = _stopped(settings)
    assert_true(NOT_A_DIRECTORY in String(linked), String(linked))
    _ = scratch^


def _existing(dir: String, mode: Int) raises:
    """`dir` with the mode `mode` and a file `keep` in it."""
    mkdir_p(dir)
    chmod(dir, mode)
    _put(join(dir, "keep"), "kept")


# Proves existing directories keep their modes and contents: a packages directory of 0750 and a hooks directory of 0711, each
# holding a file, are as they were after the call. Catches a start that re-modes or empties what is there.
def test_existing_directories_keep_their_modes_and_contents() raises:
    var scratch = Scratch.new("state-dirs-existing")
    var settings = _settings(scratch.path)
    var hooks = join(scratch.path, "var/lib/updater/hooks")
    _existing(settings.packages_dir, 0o750)
    _existing(hooks, 0o711)
    ensure_state_dirs(settings)
    assert_equal(_mode(settings.packages_dir), 0o750)
    assert_equal(_mode(hooks), 0o711)
    assert_equal(read_text(join(settings.packages_dir, "keep")), "kept")
    assert_equal(read_text(join(hooks, "keep")), "kept")
    _ = scratch^


# Proves a hooks path is checked as the packages path is: a file, then a link, there stops the start naming the hooks path, and the
# packages directory before it is still made. Catches a hooks path that is taken as it is.
def test_a_file_or_a_link_at_the_hooks_path_stops_the_start_naming_it() raises:
    var scratch = Scratch.new("state-dirs-hooks-refused")
    var settings = _settings(scratch.path)
    var hooks = join(scratch.path, "var/lib/updater/hooks")
    mkdir_p(join(scratch.path, "var/lib/updater"))

    _put(hooks, "x")
    _names(_stopped(settings), hooks)
    assert_true(_is_dir(settings.packages_dir))

    unlink(hooks)
    symlink(scratch.path, hooks)
    _names(_stopped(settings), hooks)
    _ = scratch^


# Proves a file where a parent directory belongs makes the creation fail, naming the packages path. Catches an unmakeable path
# going unreported.
def test_a_file_where_a_parent_directory_belongs_stops_the_start() raises:
    var scratch = Scratch.new("state-dirs-parent-file")
    var settings = _settings(scratch.path)
    mkdir_p(join(scratch.path, "var/lib"))
    _put(join(scratch.path, "var/lib/hostkeeper"), "x")
    _names(_stopped(settings), settings.packages_dir)
    _ = scratch^


# Proves the daemon's run directory (`/var/run/hostkeeper` on a Mac, where the step jobs live) is made mode 0700 on an empty
# root, one that is there with mode 0755 is set 0700 and keeps its contents, and a file there stops the start naming the path
# and saying it is not a directory. Catches a start that leaves the run directory to the umask once no admin socket makes it.
def test_the_run_directory_is_made_or_set_0700_and_a_file_there_stops_the_start() raises:
    var scratch = Scratch.new("state-dirs-run")
    var settings = _settings(scratch.path)
    var run = join(settings.run_dir, RUN_SUBDIR)
    ensure_state_dirs(settings)
    assert_equal(_mode(run), 0o700)

    chmod(run, 0o755)
    mkdir(join(run, "steps"))
    ensure_state_dirs(settings)
    assert_equal(_mode(run), 0o700)
    assert_true(_is_dir(join(run, "steps")))

    remove_tree(run)
    _put(run, "x")
    var error = _stopped(settings)
    _names(error, run)
    assert_true(NOT_A_DIRECTORY in String(error), String(error))
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
