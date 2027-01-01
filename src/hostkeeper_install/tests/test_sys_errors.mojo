# =============================================================================
# test_sys_errors.mojo -- how the package's file layer (`_sys`) reports a call that fails: each wrapper raises the `IoError` of the
# operating-system error number the call ended with, and a text that names no number is the package's own error.
# =============================================================================
#
# New in the Mojo port: `_sys` is the port's own layer over komira's `libc`, where the Rust uses `std::fs`; the cases are the
# errors `std::fs` returns for the same calls (`NotFound`, `NotADirectory`, `AlreadyExists`, a bad descriptor).
#
# Deviations from the Rust: none; there is no Rust test to differ from.
#
# Not ported: nothing.
#
# No fixture file is read.
# =============================================================================

from libc.at_calls import OpenFlags
from libc.owned_fd import OwnedFd
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.fakes import scratch

from hostkeeper_install._sys import (
    chmod_fd,
    dup,
    from_text,
    fsync,
    fstat_fd,
    join,
    lchown,
    lock_try,
    lock_wait,
    lstat_in,
    mkdir_mode,
    mkfifo,
    open_path,
    unlink_in,
    write_fd,
)
from hostkeeper_install.fakes_apt_verbs import write_text

comptime _ENOENT = 2
comptime _EBADF = 9
comptime _EEXIST = 17
comptime _ENOTDIR = 20


def _bad_fd() -> OwnedFd:
    """A descriptor that is open nowhere: every call on it ends `EBADF`."""
    return OwnedFd(Int32(-1))


# Proves a text that ends `(errno <n>)` is the error of that number and any other text is the package's own error with that
# text. Catches a komira error text read as another number, or a text with no number given a number.
def test_a_text_names_its_error_number_or_is_the_packages_own() raises:
    var os = from_text("write x: no such file (errno 2)")
    assert_equal(os.errno, _ENOENT)
    assert_equal(os.kind, IoError.NOT_FOUND)
    var own = from_text("the file system said no")
    assert_equal(own.errno, 0)
    assert_equal(own.message, "the file system said no")
    assert_equal(from_text("(errno 12x)").errno, 0)
    assert_equal(from_text("errno 7)").errno, 0)


# Proves a name below a file, and a name that is not there, fail with their own numbers when looked at or unlinked through an
# open directory. Catches a name below a file taken for a name that is not there.
def test_a_name_below_a_file_or_a_missing_name_fails_through_an_open_directory() raises:
    var dir = scratch(test_tmpdir(), "sys-dir-fd")
    write_text(join(dir, "plain"), "x")
    var fd = open_path(dir, OpenFlags.READ_ONLY)
    var below = 0
    try:
        _ = lstat_in(fd, "plain/inner")
    except e:
        below = e.errno
    assert_equal(below, _ENOTDIR)
    var missing = 0
    try:
        unlink_in(fd, "absent", False)
    except e:
        missing = e.errno
    assert_equal(missing, _ENOENT)


# Proves a call on a descriptor that is not open fails with `EBADF`: the permission change, the file facts, the sync, both locks
# and the duplicate. Catches a failure of the operating system being taken for a success.
def test_a_descriptor_that_is_not_open_fails_every_call_on_it() raises:
    var seen = List[Int]()
    try:
        chmod_fd(_bad_fd(), 0o600)
    except e:
        seen.append(e.errno)
    try:
        _ = fstat_fd(_bad_fd())
    except e:
        seen.append(e.errno)
    try:
        fsync(_bad_fd())
    except e:
        seen.append(e.errno)
    try:
        lock_wait(_bad_fd())
    except e:
        seen.append(e.errno)
    try:
        _ = dup(_bad_fd())
    except e:
        seen.append(e.errno)
    assert_equal(len(seen), 5)
    for errno in seen:
        assert_equal(errno, _EBADF)
    var tried = False
    try:
        _ = lock_try(_bad_fd())
        tried = True
    except e:
        assert_false(String(e.message).byte_length() == 0)
    assert_false(tried)


# Proves a write to a file open for reading fails and says so. Catches a write that fails being taken for a success.
def test_a_write_to_a_descriptor_open_for_reading_fails() raises:
    var dir = scratch(test_tmpdir(), "sys-write")
    var path = join(dir, "plain")
    write_text(path, "x")
    var fd = open_path(path, OpenFlags.READ_ONLY)
    var failed = False
    try:
        write_fd(fd, "more".as_bytes(), path)
    except:
        failed = True
    assert_true(failed)


# Proves a link-change of a path that is not there, a directory made below a missing one and a FIFO made where something is or
# below a missing directory fail with their numbers. Catches such a call taken for a success.
def test_a_change_or_a_new_entry_at_a_path_that_cannot_take_it_fails() raises:
    var dir = scratch(test_tmpdir(), "sys-paths")
    var chown = 0
    try:
        lchown(join(dir, "absent"), 0, 0)
    except e:
        chown = e.errno
    assert_equal(chown, _ENOENT)
    var made = 0
    try:
        _ = mkdir_mode(join(join(dir, "absent"), "inner"), 0o755)
    except e:
        made = e.errno
    assert_equal(made, _ENOENT)
    var below = 0
    try:
        mkfifo(join(join(dir, "absent"), "pipe"), 0o600)
    except e:
        below = e.errno
    assert_equal(below, _ENOENT)
    mkfifo(join(dir, "pipe"), 0o600)
    var twice = 0
    try:
        mkfifo(join(dir, "pipe"), 0o600)
    except e:
        twice = e.errno
    assert_equal(twice, _EEXIST)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
