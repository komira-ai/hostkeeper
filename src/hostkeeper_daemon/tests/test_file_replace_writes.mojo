# =============================================================================
# test_file_replace_writes.mojo -- a file made to hold given bytes at mode 0644 and a given owner by renaming a new file over it:
# when it is left alone, when it is replaced, what is refused, how a failure ends, and the directories made for it.
# =============================================================================
#
# The port, at the level of `replace` itself, of the rules crates/hostkeeper-daemon/src/facts_file_tests.rs runs through the facts
# file: `a_file_of_the_wrong_mode_or_owner_is_replaced` (the same bytes with another mode or owner are written again, the file
# ends 0644) and `a_directory_at_the_path_is_refused_and_the_generation_stays` (a directory is refused and left); test_facts_file.mojo
# runs the facts file's own. The Rust has no test of the directory a target is made in, which `_parent` and `_make_dirs` are the
# Mojo port's own code for, nor of a leftover or an unmakeable temporary file of `replace`, so those assert what the code does.
# Deviations from the Rust: a file that is not owned by `owner` is replaced by a file this process owns (no `chown`; as in the
# Rust, `replace` never changes an owner), so the owner is compared and not made; a failure of the temporary file is made with a name
# whose directory is not there, and one that cannot be removed with a directory of that name.
# Not ported: the Mac's rendered files (step H29).
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError, chmod, list_names, lstat, mkdir_p, read_text, symlink, write_private

from hostkeeper_daemon._sys import getpid
from hostkeeper_daemon.file_replace import Rendered, Replace, _make_dirs, _parent, replace
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime TEMPORARY = "hk-replace-test"


# The permission bits of `path`, not followed.
def _mode(path: String) raises -> Int:
    var found = lstat(path)
    assert_true(Bool(found), msg=path + " is there")
    return Int(found.value().mode) & 0o7777


# The user id that owns `path`.
def _owner(path: String) raises -> UInt32:
    var found = lstat(path)
    assert_true(Bool(found), msg=path + " is there")
    return found.value().uid


# What `replace` did to `target`; the test fails when it was refused.
def _replaced(target: String, text: String, owner: UInt32) raises -> Int:
    try:
        return replace(target, text.as_bytes(), owner, TEMPORARY).kind
    except e:
        raise Error("replace was refused: " + String(e))


# Why `replace` stopped at `target`; the test fails when it did not.
def _refused(target: String, text: String, owner: UInt32, temporary: String) raises -> Replace:
    try:
        _ = replace(target, text.as_bytes(), owner, temporary)
    except e:
        return e.copy()
    raise Error("replace did not stop")


# Proves `_parent` is the directory a path is in: the part before the last slash with trailing slashes dropped, `.` for a bare
# name and `/` for a name directly below the root or the root itself. Catches an empty parent, which would make the temporary file
# in the process's own directory by a path of "".
def test_parent_is_the_directory_the_path_is_in() raises:
    assert_equal(_parent("/a/b/c"), "/a/b")
    assert_equal(_parent("a/b"), "a")
    assert_equal(_parent("a/b//"), "a")
    assert_equal(_parent("file"), ".")
    assert_equal(_parent("/file"), "/")
    assert_equal(_parent("/"), "/")


# Proves `_make_dirs` makes every missing directory at exactly 0755, leaves one that is there as it is, and refuses a file and a
# dangling link where a directory belongs with `File exists` (errno 17). Catches a mode that follows the umask, a directory made
# over a link, or a file taken for a directory.
def test_make_dirs_makes_each_directory_0755_and_refuses_what_is_not_one() raises:
    var scratch = Scratch.new("replace-make-dirs")
    var top = scratch.join("top")
    mkdir_p(top)
    chmod(top, 0o711)
    var deep = scratch.join("top/a/b")
    _make_dirs(deep)
    assert_equal(_mode(deep), 0o755)
    assert_equal(_mode(scratch.join("top/a")), 0o755)
    assert_equal(_mode(top), 0o711)
    _make_dirs(deep)

    var file = scratch.join("file")
    write_private(file, String("x").as_bytes())
    var failed = IoError.other("not failed")
    try:
        _make_dirs(file)
    except e:
        failed = e.copy()
    assert_equal(failed, IoError.os(17))

    var dangling = scratch.join("dangling")
    symlink(scratch.join("nowhere"), dangling)
    var linked = IoError.other("not failed")
    try:
        _make_dirs(dangling)
    except e:
        linked = e.copy()
    assert_equal(linked, IoError.os(17))
    assert_equal(read_text(file), "x")
    _ = scratch^


# Proves a target in directories that are not there is made with them, holds the bytes at mode 0644 (whatever the umask) and
# leaves no temporary file in its directory. Catches a file made at the umask's mode, or a temporary file left behind.
def test_a_new_file_is_written_0644_with_its_directories_and_no_temporary_file() raises:
    var scratch = Scratch.new("replace-new")
    var owner = _owner(scratch.path)
    var target = scratch.join("one/two/file")
    assert_equal(_replaced(target, "hello", owner), Rendered.WRITTEN)
    assert_equal(read_text(target), "hello")
    assert_equal(_mode(target), 0o644)
    assert_equal(_mode(scratch.join("one/two")), 0o755)
    var names = list_names(scratch.join("one/two"))
    assert_equal(len(names), 1)
    assert_equal(names[0], "file")
    _ = scratch^


# Proves a file of the right owner and mode that already holds the bytes is left alone (`UNCHANGED`, not rewritten), and that one
# that holds other bytes, other bytes of the same length, the wrong mode or another owner is replaced. Catches a compare that
# stops at the length or at the first byte, or a mode or owner that is not looked at.
def test_a_file_that_holds_the_bytes_is_left_and_any_other_is_replaced() raises:
    var scratch = Scratch.new("replace-compare")
    var owner = _owner(scratch.path)
    var target = scratch.join("file")
    assert_equal(_replaced(target, "abcd", owner), Rendered.WRITTEN)
    assert_equal(_replaced(target, "abcd", owner), Rendered.UNCHANGED)

    assert_equal(_replaced(target, "abcdef", owner), Rendered.WRITTEN)
    assert_equal(read_text(target), "abcdef")
    assert_equal(_replaced(target, "abcdez", owner), Rendered.WRITTEN)
    assert_equal(read_text(target), "abcdez")
    assert_equal(_replaced(target, "abc", owner), Rendered.WRITTEN)
    assert_equal(read_text(target), "abc")

    chmod(target, 0o600)
    assert_equal(_replaced(target, "abc", owner), Rendered.WRITTEN)
    assert_equal(_mode(target), 0o644)
    assert_equal(_replaced(target, "abc", owner), Rendered.UNCHANGED)

    assert_equal(_replaced(target, "abc", owner + 1), Rendered.WRITTEN)
    assert_equal(read_text(target), "abc")
    assert_equal(len(list_names(scratch.path)), 1)
    _ = scratch^


# Proves a link or a directory at the target is refused with "something other than a file is at its path" and left as it was,
# and that a link's own target is not written through. Catches a write that follows the link or replaces a directory.
def test_a_link_or_a_directory_at_the_target_is_refused_and_left() raises:
    var scratch = Scratch.new("replace-not-a-file")
    var owner = _owner(scratch.path)
    var real = scratch.join("real")
    write_private(real, String("keep").as_bytes())
    var link = scratch.join("link")
    symlink(real, link)
    var refused = _refused(link, "new", owner, TEMPORARY)
    assert_equal(refused.kind, Replace.NOT_A_FILE)
    assert_equal(String(refused), "something other than a file is at its path")
    assert_equal(refused, Replace.not_a_file())
    assert_equal(read_text(real), "keep")
    var linked = lstat(link)
    assert_true(Bool(linked))
    assert_true(linked.value().kind == FileKind.SYMLINK)

    var dir = scratch.join("dir")
    mkdir_p(dir)
    var over_dir = _refused(dir, "new", owner, TEMPORARY)
    assert_equal(over_dir.kind, Replace.NOT_A_FILE)
    assert_true(lstat(dir).value().kind == FileKind.DIRECTORY)
    _ = scratch^


# Proves a temporary file an earlier run left under the name this run uses is removed and replaced, not an error. Catches a
# `create_new` that fails on the leftover.
def test_a_leftover_temporary_file_is_replaced() raises:
    var scratch = Scratch.new("replace-leftover")
    var owner = _owner(scratch.path)
    var leftover = scratch.join("." + TEMPORARY + "." + String(getpid()) + ".tmp")
    write_private(leftover, String("stale").as_bytes())
    var target = scratch.join("file")
    assert_equal(_replaced(target, "fresh", owner), Rendered.WRITTEN)
    assert_equal(read_text(target), "fresh")
    var names = list_names(scratch.path)
    assert_equal(len(names), 1)
    assert_equal(names[0], "file")
    _ = scratch^


comptime _UNLINK_OF_A_DIRECTORY: Int = 1 if CompilationTarget.is_macos() else 21
"""What unlinking a directory fails with: `EPERM` on a Mac, `EISDIR` on Linux."""


# Proves a leftover that cannot be removed (a directory of the temporary file's name) is the error `Is a directory` (errno 21; a Mac says
# errno 1) and
# that nothing is written. Catches a failure to remove that is dropped, which would write over a directory's name.
def test_a_leftover_that_cannot_be_removed_fails_the_replace() raises:
    var scratch = Scratch.new("replace-leftover-dir")
    var owner = _owner(scratch.path)
    var leftover = scratch.join("." + TEMPORARY + "." + String(getpid()) + ".tmp")
    mkdir_p(leftover)
    var target = scratch.join("file")
    var failed = _refused(target, "x", owner, TEMPORARY)
    assert_equal(failed.kind, Replace.IO)
    assert_equal(failed.error, IoError.os(_UNLINK_OF_A_DIRECTORY))
    assert_equal(String(failed), String(IoError.os(_UNLINK_OF_A_DIRECTORY)))
    assert_false(Bool(lstat(target)))
    assert_true(lstat(leftover).value().kind == FileKind.DIRECTORY)
    _ = scratch^


# Proves a temporary file that cannot be made (its name leads into a directory that is not there) fails the replace with that
# error, leaves nothing and does not touch an existing target. Catches a failure that leaves the target half written or is
# reported as a file that is not one.
def test_a_temporary_file_that_cannot_be_made_fails_the_replace_and_keeps_the_target() raises:
    var scratch = Scratch.new("replace-cannot-make")
    var owner = _owner(scratch.path)
    var target = scratch.join("file")
    write_private(target, String("old").as_bytes())
    chmod(target, 0o644)
    var failed = _refused(target, "new", owner + 1, "missing-dir/x")
    assert_equal(failed.kind, Replace.IO)
    assert_equal(failed.error, IoError.os(2))
    assert_equal(String(failed), String(IoError.os(2)))
    assert_equal(read_text(target), "old")
    var names = list_names(scratch.path)
    assert_equal(len(names), 1)
    assert_equal(names[0], "file")
    _ = scratch^


# Proves the two errors compare as the Rust's do: a refusal equals a refusal whatever its placeholder, an I/O failure equals one
# with the same error only. Catches an equality that takes two different failures for the same one.
def test_the_replace_errors_compare_by_kind_and_error() raises:
    assert_true(Replace.not_a_file() == Replace.not_a_file())
    assert_true(Replace.io(IoError.os(2)) == Replace.io(IoError.os(2)))
    assert_true(Replace.io(IoError.os(2)) != Replace.io(IoError.os(13)))
    assert_true(Replace.io(IoError.os(2)) != Replace.not_a_file())
    assert_true(Rendered(Rendered.WRITTEN) != Rendered(Rendered.UNCHANGED))
    assert_true(Rendered(Rendered.WRITTEN) == Rendered(Rendered.WRITTEN))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
