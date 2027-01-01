# =============================================================================
# test_files.mojo -- a config is written only when it is absent.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/tests/bootstrap/files.rs (all eleven tests, under the same names). The tests' scratch
# directories are those of komira's `runtime_paths`; the process's own user owns every file.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_bootstrap.files import (
    Between,
    FileError,
    Written,
    write_if_absent,
    write_if_absent_with,
    write_private,
)
from hostkeeper_bootstrap.testing import exists, mode_of, read, repeat, write_mode
from hostkeeper_package._sys import getpid
from hostkeeper_steps._sys import chmod, join, list_names, mkdir_p, symlink, unlink, write_atomic
from hostkeeper_steps.fakes import keeps_mode_bits, scratch
from libc.process_calls import geteuid


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "bootstrap_files_" + name)


def _put(path: String, text: String) raises:
    var cut = path.rfind("/").or_else(-1)
    write_atomic(String(path[byte=:cut]), String(path[byte = cut + 1 :]), text.as_bytes())


# Proves an absent file is made whole with the given mode, in a directory made for it with mode 0755, and no temporary file is left.
# Catches a file written with the umask's mode, a missing parent, or a temporary file left beside it.
def test_an_absent_file_is_written_with_its_mode() raises:
    var dir = _dir("new")
    var folder = join(dir, "etc/hostkeeper")
    var path = join(folder, "hostkeeper.toml")
    assert_true(write_if_absent(path, "text\n", 0o600) == Written.MADE)
    assert_equal(read(path), "text\n")
    assert_equal(mode_of(path), 0o600)
    assert_equal(mode_of(folder), 0o755)
    assert_equal(len(list_names(folder)), 1)


# Proves a file that is there is kept byte for byte: the trust root never changes on a reinstall. Catches a reinstall that rewrites
# the operator's config.
def test_an_existing_file_is_kept_unchanged() raises:
    var dir = _dir("kept")
    var path = join(dir, "hostkeeper.toml")
    _put(path, "the operator's own\n")
    assert_true(write_if_absent(path, "other\n", 0o600) == Written.KEPT)
    assert_equal(read(path), "the operator's own\n")


# Proves a link or a directory at the path is refused and left as it is, never written through. Catches a config written through a
# link an attacker placed.
def test_a_link_or_a_directory_is_refused_and_left() raises:
    var dir = _dir("link")
    var target = join(dir, "target")
    _put(target, "elsewhere\n")
    var link = join(dir, "link.toml")
    symlink(target, link)
    var refused = False
    try:
        _ = write_if_absent(link, "x\n", 0o600)
    except e:
        refused = e.kind == FileError.NOT_A_FILE
    assert_true(refused)
    assert_equal(read(target), "elsewhere\n")
    var folder = join(dir, "folder.toml")
    mkdir_p(folder)
    var refused_folder = False
    try:
        _ = write_if_absent(folder, "x\n", 0o600)
    except e:
        refused_folder = e.kind == FileError.NOT_A_FILE
    assert_true(refused_folder)
    assert_true(exists(folder))


# Proves a directory that cannot be made and a file that cannot be made are errors that name the path. Catches an error that does not
# say which path failed.
def test_io_failures_name_the_path() raises:
    var dir = _dir("io")
    var file = join(dir, "a-file")
    _put(file, "x")
    var under = join(file, "sub/x.toml")
    var kind = -1
    var text = String()
    try:
        _ = write_if_absent(under, "x\n", 0o600)
    except e:
        kind = e.kind
        text = String(e)
    assert_equal(kind, FileError.IO)
    assert_true("a-file" in text)
    # A name so long that the temporary file's name (a few bytes longer) is refused.
    var long = join(dir, repeat("x", 250))
    var long_kind = -1
    try:
        _ = write_if_absent(long, "x\n", 0o600)
    except e:
        long_kind = e.kind
    assert_equal(long_kind, FileError.IO)
    assert_false(exists(long))


# Proves a temporary file that cannot be made is an error and nothing is written: a directory in the temporary file's own name stands
# for a writer that raced. Catches a config written after the temporary file failed.
def test_a_blocked_temporary_file_is_an_error_and_nothing_is_written() raises:
    var dir = _dir("blocked")
    var path = join(dir, "hostkeeper.toml")
    mkdir_p(join(dir, ".hostkeeper.toml.bootstrap-" + String(getpid())))
    var kind = -1
    try:
        _ = write_if_absent(path, "x\n", 0o600)
    except e:
        kind = e.kind
    assert_equal(kind, FileError.IO)
    assert_false(exists(path))


struct _Appears(Between, Copyable, Movable):
    """Writes the file that appears at the path between the temporary file and the link."""

    var path: String
    var text: String

    def __init__(out self, path: String, text: String):
        self.path = path.copy()
        self.text = text.copy()

    def between(self):
        try:
            _put(self.path, self.text)
        except:
            pass


struct _DirAppears(Between, Copyable, Movable):
    var path: String

    def __init__(out self, path: String):
        self.path = path.copy()

    def between(self):
        try:
            mkdir_p(self.path)
        except:
            pass


struct _EmptyTheDirectory(Between, Copyable, Movable):
    """Removes every file of a directory, the temporary file among them."""

    var dir: String

    def __init__(out self, dir: String):
        self.dir = dir.copy()

    def between(self):
        try:
            for name in list_names(self.dir):
                unlink(join(self.dir, name))
        except:
            pass


# Proves a file that appears after the check and before the link is kept, not replaced, and the temporary file is removed. Catches a
# racing writer's file being replaced, or the temporary file left behind.
def test_a_file_that_appears_meanwhile_is_kept() raises:
    var dir = _dir("race")
    var path = join(dir, "hostkeeper.toml")
    var written = write_if_absent_with(path, "ours\n", 0o600, _Appears(path, "theirs\n"))
    assert_true(written == Written.KEPT)
    assert_equal(read(path), "theirs\n")
    assert_equal(len(list_names(dir)), 1)


# Proves what appears meanwhile is judged as a file at the path always is: a directory is refused. Catches a directory that appears
# after the check being taken for a kept file.
def test_a_directory_that_appears_meanwhile_is_refused() raises:
    var dir = _dir("race_dir")
    var path = join(dir, "hostkeeper.toml")
    var kind = -1
    try:
        _ = write_if_absent_with(path, "ours\n", 0o600, _DirAppears(path))
    except e:
        kind = e.kind
    assert_equal(kind, FileError.NOT_A_FILE)


# Proves a link that fails for any other reason than a file being there is an error naming the path, and nothing is written (the
# temporary file is taken away before the link). Catches a failed link reported as success.
def test_a_failed_link_is_an_error_and_leaves_nothing() raises:
    var dir = _dir("link_fails")
    var path = join(dir, "hostkeeper.toml")
    var kind = -1
    try:
        _ = write_if_absent_with(path, "ours\n", 0o600, _EmptyTheDirectory(dir))
    except e:
        kind = e.kind
    assert_equal(kind, FileError.IO)
    assert_false(exists(path))


# Proves a file that is there but writable by its group or others is not trusted, and is left. Catches a loose config being kept.
def test_a_kept_file_others_can_write_is_refused() raises:
    var dir = _dir("writable")
    var path = join(dir, "hostkeeper.toml")
    write_mode(path, "loose\n", 0o666)
    var kind = -1
    var text = String()
    try:
        _ = write_if_absent(path, "x\n", 0o600)
    except e:
        kind = e.kind
        text = String(e)
    assert_equal(kind, FileError.WRITABLE)
    assert_equal(text, path + " is writable by its group or others; it is not trusted")
    assert_equal(read(path), "loose\n")


# Proves an absent private file is made 0600 with its bytes and one of the owner with mode 0600 is kept. Catches a private file
# written with another mode, or one that is there being replaced.
def test_a_private_file_is_made_0600_and_one_that_is_right_is_kept() raises:
    var dir = _dir("private")
    var path = join(dir, "Library/hostkeeper/update-account")
    var owner = geteuid()
    assert_true(write_private(path, "name=a\npassword=b\n", owner) == Written.MADE)
    assert_equal(read(path), "name=a\npassword=b\n")
    assert_equal(mode_of(path), 0o600)
    assert_true(write_private(path, "name=c\npassword=d\n", owner) == Written.KEPT)
    assert_equal(read(path), "name=a\npassword=b\n")


# Proves a private file of another owner or another mode is refused, naming the owner and mode found and the ones wanted, and left as it
# is. Catches a file the daemon's reader would refuse being kept or replaced.
def test_a_private_file_of_another_owner_or_mode_is_refused_and_left() raises:
    var dir = _dir("private_wrong")
    var path = join(dir, "update-account")
    var me = geteuid()
    write_mode(path, "theirs\n", 0o600)
    var other = me + 1
    var text = String()
    try:
        _ = write_private(path, "ours\n", other)
    except e:
        text = String(e)
    assert_equal(
        text,
        path
        + " is owned by uid "
        + String(me)
        + " with mode 0600, not by uid "
        + String(other)
        + " with mode 0600; it is not replaced",
    )
    var wrongs = List[Int]()
    wrongs.append(0o640)
    wrongs.append(0o400)
    wrongs.append(0o4600)
    # A file system that drops the setuid bit (a farm Mac does) cannot show that mode.
    var kept = keeps_mode_bits(dir, 0o4600)
    for wrong in wrongs:
        if wrong == 0o4600 and not kept:
            continue
        chmod(path, wrong)
        var seen = -1
        try:
            _ = write_private(path, "ours\n", me)
        except e:
            if e.kind == FileError.NOT_PRIVATE:
                seen = e.mode
        assert_equal(seen, wrong)
    assert_equal(read(path), "theirs\n")
    var folder = join(dir, "folder")
    mkdir_p(folder)
    var kind = -1
    try:
        _ = write_private(folder, "x\n", me)
    except e:
        kind = e.kind
    assert_equal(kind, FileError.NOT_A_FILE)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
