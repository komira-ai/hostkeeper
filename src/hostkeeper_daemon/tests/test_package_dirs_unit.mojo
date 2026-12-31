# =============================================================================
# test_package_dirs_unit.mojo -- the parts of the start's setting of package directory modes that the start cannot reach.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-daemon/src/package_dirs_tests.rs, both:
# a_directory_that_cannot_be_listed_is_a_failure_with_no_entries and
# an_entry_gone_or_below_a_file_is_left_alone_or_a_failure.
#
# Not ported: none.
#
# Deviations from the Rust: the scratch directory is the harness's `Scratch`; `io::ErrorKind` is `IoError.kind`
# (`IoError.NOT_FOUND`, `IoError.NOT_A_DIRECTORY`); a `Set` is a `DirSet`, whose `set` is a list of `ModeSet`, compared entry by entry.
# =============================================================================

from hostkeeper_install.version import SERVICE_MODE
from hostkeeper_steps._sys import IoError, chmod, mkdir, symlink
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.package_dirs import DirSet, give, close, set_version, subdirs
from hostkeeper_daemon_health.testing_scratch import Scratch


# Writes the file `path` with `text`.
def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


# Proves a directory that cannot be listed is kept as a failure with why (not found) and has no entries, and one that can be listed
# gives its entries in name order with no failure. Catches a directory that cannot be listed passing unsaid, or stopping the walk.
def test_a_directory_that_cannot_be_listed_is_a_failure_with_no_entries() raises:
    var scratch = Scratch.new("package_dirs_list")
    var gone = scratch.join("gone")
    var done = DirSet()

    assert_equal(len(subdirs(gone, done)), 0)
    assert_equal(len(done.failed), 1)
    assert_equal(done.failed[0].path, gone)
    assert_equal(done.failed[0].error.kind, IoError.NOT_FOUND)

    var names: List[String] = ["b", "a"]
    for name in names:
        mkdir(scratch.join(name))
    var listed = DirSet()
    var found = subdirs(scratch.path, listed)
    assert_equal(len(found), 2)
    assert_equal(found[0], scratch.join("a"))
    assert_equal(found[1], scratch.join("b"))
    assert_equal(len(listed.failed), 0)
    _ = scratch^


# Proves an entry gone since its service was listed and a link are left as they are with nothing said, a file its group or others can
# read (a seal, 0644) is closed to its owner (0600) and one already closed is left, and a version path below a file is a failure with
# why (not a directory); a directory that is not there is not given a mode and is no failure. Catches an entry that changed between the
# listing and its look passing as a failure, one that cannot be looked at passing unsaid, or a file in a service directory left readable
# by other users.
def test_an_entry_gone_or_below_a_file_is_left_alone_or_a_failure() raises:
    var scratch = Scratch.new("package_dirs_entries")
    var service = scratch.join("svc")
    mkdir(service)
    var file = service + "/1.0.0.seal"
    _put(file, "{}")
    chmod(file, 0o644)
    symlink("1.0.0", service + "/current")

    var done = DirSet()
    var entries: List[String] = ["gone", "current", "1.0.0.seal"]
    for entry in entries:
        set_version(service, service + "/" + entry, done)
    assert_equal(len(done.set), 1, "the seal written 0644 is closed")
    assert_equal(done.set[0].path, file)
    assert_equal(done.set[0].mode, 0o600)
    assert_equal(len(done.failed), 0)
    var closed = DirSet()
    set_version(service, file, closed)
    assert_equal(len(closed.set), 0, "a closed file is left as it is")

    set_version(service, file + "/below", closed)
    assert_equal(len(closed.failed), 1)
    assert_equal(closed.failed[0].path, file + "/below")
    assert_equal(closed.failed[0].error.kind, IoError.NOT_A_DIRECTORY)

    var absent = DirSet()
    assert_true(not give(service + "/gone", SERVICE_MODE, absent))
    assert_true(not close(service + "/gone", absent))
    assert_true(len(absent.set) == 0 and len(absent.failed) == 0)
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
