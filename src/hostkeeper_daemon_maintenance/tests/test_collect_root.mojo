# =============================================================================
# test_collect_root.mojo -- `HostRoot`, the directory a collector reads the host's absolute paths under (`/` on a host).
# =============================================================================
#
# The port of the four root tests of crates/hostkeeper-daemon/src/maintenance_collect_tests.rs (a_root_places_the_hosts_paths_under_it,
# a_root_reads_files_and_tells_a_missing_one_from_an_unreadable_one, a_root_tells_what_is_there,
# a_root_lists_the_directories_of_a_directory; same files, same expected texts), with the links and `is_dir` the Mojo port adds.
# Every directory is below the test's temporary directory.
#
# Deviations from the Rust: `dirs_in` gives the names byte-sorted (the Rust's order is the directory's, "in no order", and its test
# sorts); `is_file` and `is_dir` follow links as `Path::is_file` and `Path::is_dir` do.
#
# Tests:
#   * test_a_root_places_the_hosts_paths_under_it -- the host's root is `/`; a root at a directory puts a path under it with a leading
#     slash, none or several. Catches a path that escapes the root through a leading slash.
#   * test_a_root_reads_files_and_tells_a_missing_one_from_an_unreadable_one -- a file reads as text, a missing one fails with the
#     host's path and `No such file or directory (os error 2)`, `read_if_there` gives none for it and still fails for a directory
#     (`Is a directory (os error 21)`). Catches a missing file read as empty, or a directory read as missing.
#   * test_a_root_tells_what_is_there -- a file, a directory, a dangling link and nothing, for `exists`, `is_file` and `is_dir`; a link to
#     a file is a file and a link to a directory a directory. Catches a dangling link that does not exist, and a link not followed.
#   * test_a_root_lists_the_directories_of_a_directory -- the subdirectories alone, byte-sorted, a link to a directory among them and
#     files and dangling links not; a missing directory and a file fail with the host's path. Catches a file listed as a directory.
#   * test_roots_compare_by_their_directory -- equal for the same directory, unequal for another and for the host's. Catches an
#     equality on identity.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_steps._sys import join, mkdir_p, symlink, write_atomic
from hostkeeper_steps.fakes import scratch as make_scratch

from hostkeeper_daemon_maintenance.collect_root import HostRoot


def _dir(name: String) raises -> String:
    return make_scratch(test_tmpdir(), name)


def _put(dir: String, path: String, text: String) raises:
    """The file `path` (relative to `dir`) with `text`, its directory made."""
    var at = path.rfind("/").or_else(-1)
    var parent = join(dir, String(path[byte = 0:at]))
    mkdir_p(parent)
    write_atomic(parent, String(path[byte = at + 1 :]), text.as_bytes())


def _read_failure(root: HostRoot, path: String) -> String:
    try:
        _ = root.read(path)
    except e:
        return e.copy()
    return String("<read>")


def _there_failure(root: HostRoot, path: String) -> String:
    try:
        _ = root.read_if_there(path)
    except e:
        return e.copy()
    return String("<read>")


def _dirs_failure(root: HostRoot, path: String) -> String:
    try:
        _ = root.dirs_in(path)
    except e:
        return e.copy()
    return String("<listed>")


# Proves the host's own root is `/`, and a root at a directory holds the host's absolute paths under it, with a leading slash, none or
# several. Catches a path that escapes the root through a leading slash.
def test_a_root_places_the_hosts_paths_under_it() raises:
    assert_equal(HostRoot.host().path("/etc/os-release"), "/etc/os-release")
    var root = HostRoot.at("/srv/fixture")
    assert_equal(root.path("/etc/os-release"), "/srv/fixture/etc/os-release")
    assert_equal(root.path("etc"), "/srv/fixture/etc")
    assert_equal(root.path("//etc"), "/srv/fixture/etc")


# Proves a root reads a file as text, and a file that is not there fails with the host's path, where `read_if_there` says none for it
# and still fails for a file it cannot read (a directory). Catches a missing file read as empty, or a directory read as missing.
def test_a_root_reads_files_and_tells_a_missing_one_from_an_unreadable_one() raises:
    var dir = _dir("collect_root_read")
    mkdir_p(join(dir, "etc/dir"))
    _put(dir, "etc/os-release", "ID=debian\n")
    var root = HostRoot.at(dir)
    assert_equal(root.read("/etc/os-release"), "ID=debian\n")
    var there = root.read_if_there("/etc/os-release")
    assert_true(Bool(there))
    assert_equal(there.value(), "ID=debian\n")
    assert_equal(_read_failure(root, "/etc/missing"), "/etc/missing could not be read: No such file or directory (os error 2)")
    assert_false(Bool(root.read_if_there("/etc/missing")))
    assert_equal(_there_failure(root, "/etc/dir"), "/etc/dir could not be read: Is a directory (os error 21)")
    assert_equal(_read_failure(root, "/etc/dir"), "/etc/dir could not be read: Is a directory (os error 21)")


# Proves a root tells what is there: a file is a file, a directory is there and no file, a link that dangles is there and neither, a
# link to a file is a file, a link to a directory is a directory, and nothing is none of them. Catches a dangling link that does not
# exist, and a link not followed.
def test_a_root_tells_what_is_there() raises:
    var dir = _dir("collect_root_exists")
    _put(dir, "usr/bin/tool", "")
    symlink("gone", join(dir, "usr/bin/dangling"))
    symlink("tool", join(dir, "usr/bin/to-file"))
    symlink("../bin", join(dir, "usr/bin/to-dir"))
    var root = HostRoot.at(dir)
    assert_true(root.exists("/usr/bin/tool") and root.is_file("/usr/bin/tool") and not root.is_dir("/usr/bin/tool"))
    assert_true(root.exists("/usr/bin") and not root.is_file("/usr/bin") and root.is_dir("/usr/bin"))
    assert_true(root.exists("/usr/bin/dangling") and not root.is_file("/usr/bin/dangling") and not root.is_dir("/usr/bin/dangling"))
    assert_true(root.exists("/usr/bin/to-file") and root.is_file("/usr/bin/to-file") and not root.is_dir("/usr/bin/to-file"))
    assert_true(root.exists("/usr/bin/to-dir") and not root.is_file("/usr/bin/to-dir") and root.is_dir("/usr/bin/to-dir"))
    assert_true(not root.exists("/usr/bin/none") and not root.is_file("/usr/bin/none") and not root.is_dir("/usr/bin/none"))


# Proves the directories of a directory are its subdirectories alone (files and dangling links are skipped, a link to a directory is
# one), byte-sorted, and a directory that cannot be read, or is no directory, fails with the host's path. Catches a file listed as a
# directory.
def test_a_root_lists_the_directories_of_a_directory() raises:
    var dir = _dir("collect_root_dirs")
    mkdir_p(join(dir, "lib/modules/6.8.0-2"))
    mkdir_p(join(dir, "lib/modules/6.8.0-1"))
    _put(dir, "lib/modules/modules.dep", "")
    symlink("gone", join(dir, "lib/modules/dangling"))
    symlink("6.8.0-1", join(dir, "lib/modules/linked"))
    var root = HostRoot.at(dir)
    var names = root.dirs_in("/lib/modules")
    assert_equal(len(names), 3)
    assert_equal(names[0], "6.8.0-1")
    assert_equal(names[1], "6.8.0-2")
    assert_equal(names[2], "linked")
    assert_equal(_dirs_failure(root, "/lib/none"), "/lib/none could not be read: No such file or directory (os error 2)")
    assert_equal(_dirs_failure(root, "/lib/modules/modules.dep"), "/lib/modules/modules.dep could not be read: Not a directory (os error 20)")


# Proves two roots are equal when they are at the same directory and unequal otherwise, and the host's is not a root at a directory.
# Catches an equality on identity.
def test_roots_compare_by_their_directory() raises:
    assert_true(HostRoot.at("/srv/a") == HostRoot.at("/srv/a"))
    assert_true(HostRoot.at("/srv/a") != HostRoot.at("/srv/b"))
    assert_true(HostRoot.host() == HostRoot.host())
    assert_true(HostRoot.host() != HostRoot.at("/srv/a"))
    assert_false(HostRoot.host() == HostRoot.at("/srv/a"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
