# =============================================================================
# test_mac_write.mojo -- how a Mac's start writes the files it makes from managed preferences, in a scratch directory.
# =============================================================================
#
# The port of the tests of `write_new` of crates/hostkeeper-daemon/tests/mac_config.rs (a_temporary_file_that_is_there_fails_the_
# write_and_stays, a_config_directory_that_cannot_be_made_fails, a_link_that_fails_is_an_error_and_leaves_no_temporary_file) and of
# `replace` of crates/hostkeeper-daemon/tests/mac_files.rs (a_failure_to_write_is_an_error_naming_the_target,
# a_temporary_left_by_a_killed_start_is_removed, a_file_with_the_rendered_bytes_and_another_mode_is_written_again), over the two
# functions themselves. The failures are made by what is in the way (a directory where the temporary file goes, a file where a
# directory goes, a name too long to link).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_mac.mac_write import Configured, NoBetween, Rendered, ReplaceError, replace, write_new
from hostkeeper_install._sys import list_names, lstat, read_file
from hostkeeper_package._sys import getpid
from hostkeeper_steps._sys import IoError, chmod, geteuid, join, mkdir, write_atomic
from hostkeeper_steps.fakes import scratch


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _text(path: String) raises -> String:
    return String(unsafe_from_utf8=Span(read_file(path)))


def _new_error(config: String) raises -> IoError:
    var failure = IoError.other("none")
    var made = False
    try:
        _ = write_new(config, "text", NoBetween())
        made = True
    except e:
        failure = e^
    if made:
        raise Error("the file was made")
    return failure^


def _replace_error(target: String, text: String) raises -> ReplaceError:
    var failure = ReplaceError(False, Optional[IoError]())
    var made = False
    try:
        _ = replace(target, Span(_bytes(text)), geteuid(), "hostkeeper-test")
        made = True
    except e:
        failure = e^
    if made:
        raise Error("the file was replaced")
    return failure^


# Proves the words of what a write did: `Written` and `Kept`, `Absent`, `Unchanged` and `Written`. Catches a result worded as
# another.
def test_the_results_are_worded() raises:
    assert_equal(String(Configured.WRITTEN), "Written")
    assert_equal(String(Configured.KEPT), "Kept")
    assert_equal(String(Rendered.ABSENT), "Absent")
    assert_equal(String(Rendered.UNCHANGED), "Unchanged")
    assert_equal(String(Rendered.WRITTEN), "Written")


# Proves a new file is written 0600 where none is, the file that is there is kept when it is linked first, and the directory is
# made on the way. Catches a file overwritten, or made with another mode.
def test_a_new_file_is_written_and_one_that_is_there_is_kept() raises:
    var dir = scratch(test_tmpdir(), "mac_write_new")
    var config = join(join(dir, "a b"), "config.toml")
    assert_equal(write_new(config, "text", NoBetween()), Configured.WRITTEN)
    assert_equal(_text(config), "text")
    assert_equal(lstat(config).value().mode, 0o600)
    assert_equal(write_new(config, "other", NoBetween()), Configured.KEPT)
    assert_equal(_text(config), "text")
    assert_equal(len(list_names(join(dir, "a b"))), 1)


# Proves a write that fails says so and leaves nothing: a temporary file name that is a directory fails the write, a directory
# that cannot be made (a file where it goes) fails it, and a name too long to link fails the link and removes the temporary file.
# Catches a failure swallowed, or a temporary file left behind.
def test_a_write_that_fails_is_an_error_and_leaves_no_temporary_file() raises:
    var dir = scratch(test_tmpdir(), "mac_write_fails")
    var in_the_way = join(dir, ".hostkeeper-mac-config." + String(getpid()) + ".tmp")
    mkdir(in_the_way)
    _ = _new_error(join(dir, "config.toml"))
    assert_true(lstat(in_the_way).value().kind == lstat(dir).value().kind)
    var file = scratch(test_tmpdir(), "mac_write_fails_dir")
    write_atomic(file, "plain", Span(_bytes("x")))
    _ = _new_error(join(join(file, "plain"), "config.toml"))
    var long = scratch(test_tmpdir(), "mac_write_fails_link")
    var name = String()
    for _ in range(300):
        name += "n"
    _ = _new_error(join(long, name))
    assert_equal(len(list_names(long)), 0)


# Proves `replace` makes a file 0644 where none is, leaves one that holds the bytes with that mode (and its owner) alone, and
# writes again one that holds other bytes of the same length, other bytes, or the bytes with another mode. Catches a rewrite at
# every start, or a stale file kept.
def test_replace_writes_what_differs_and_leaves_what_is_the_same() raises:
    var dir = scratch(test_tmpdir(), "mac_write_replace")
    var target = join(join(dir, "etc"), "file.toml")
    assert_equal(replace(target, Span(_bytes("abc")), geteuid(), "t"), Rendered.WRITTEN)
    assert_equal(lstat(target).value().mode, 0o644)
    assert_equal(replace(target, Span(_bytes("abc")), geteuid(), "t"), Rendered.UNCHANGED)
    assert_equal(replace(target, Span(_bytes("abd")), geteuid(), "t"), Rendered.WRITTEN)
    assert_equal(_text(target), "abd")
    assert_equal(replace(target, Span(_bytes("abcd")), geteuid(), "t"), Rendered.WRITTEN)
    chmod(target, 0o600)
    assert_equal(replace(target, Span(_bytes("abcd")), geteuid(), "t"), Rendered.WRITTEN)
    assert_equal(lstat(target).value().mode, 0o644)
    assert_equal(replace(target, Span(_bytes("abcd")), geteuid() + 1, "t"), Rendered.WRITTEN)
    assert_equal(len(list_names(join(dir, "etc"))), 1)


# Proves `replace` refuses a directory at the target as not a file, names an I/O failure (a path under a file, a temporary file
# name that is a directory), and removes a temporary file a killed start left. Catches a directory replaced or a failure that does not
# name its cause.
def test_replace_refuses_what_is_not_a_file_and_names_what_fails() raises:
    var dir = scratch(test_tmpdir(), "mac_write_replace_fails")
    mkdir(join(dir, "etc"))
    var target = join(join(dir, "etc"), "file.toml")
    mkdir(target)
    var refused = _replace_error(target, "x")
    assert_true(refused.not_a_file)
    assert_equal(String(refused), "not a regular file")
    var under = join(join(dir, "etc"), "plain")
    write_atomic(join(dir, "etc"), "plain", Span(_bytes("x")))
    var failed = _replace_error(join(under, "file.toml"), "x")
    assert_false(failed.not_a_file)
    assert_true(String(failed).byte_length() > 0)
    var other = scratch(test_tmpdir(), "mac_write_replace_temp")
    var in_the_way = join(other, ".hostkeeper-test." + String(getpid()) + ".tmp")
    mkdir(in_the_way)
    write_atomic(in_the_way, "inside", Span(_bytes("x")))
    var blocked = _replace_error(join(other, "file.toml"), "x")
    assert_false(blocked.not_a_file)
    var left = scratch(test_tmpdir(), "mac_write_replace_left")
    write_atomic(left, ".hostkeeper-test." + String(getpid()) + ".tmp", Span(_bytes("stale")))
    assert_equal(replace(join(left, "file.toml"), Span(_bytes("abc")), geteuid(), "hostkeeper-test"), Rendered.WRITTEN)
    assert_equal(len(list_names(left)), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
