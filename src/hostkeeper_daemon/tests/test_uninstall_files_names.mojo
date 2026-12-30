# =============================================================================
# test_uninstall_files_names.mojo -- the names in a directory an uninstall removes the files of: sorted, none for a directory that
# is gone, and an error for any other failure to list it.
# =============================================================================
#
# The port of `names` of crates/hostkeeper-daemon/src/uninstall.rs (lines 461 to 531). The Rust uninstall tests (ported in
# test_uninstall.mojo, test_uninstall_crash.mojo, test_uninstall_edges.mojo and test_uninstall_faults.mojo) reach it through the
# removal of a service's directories; a listing that fails for a reason other than a missing directory is reached by none of them.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_placed._sys import IoError
from hostkeeper_placed.fakes import FaultFs, Log
from hostkeeper_steps._sys import mkdir, write_private

from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon.uninstall_files import names


# Proves the names of a directory are its entries sorted, and a directory that is gone has none and is no error. Catches a missing
# directory ending the removal of a service whose files are already gone.
def test_a_directory_lists_its_names_and_a_missing_one_has_none() raises:
    var scratch = Scratch.new("uninstall-names")
    var fs = FaultFs.new(scratch.path, Log())
    mkdir(scratch.join("service"))
    write_private(scratch.join("service/b"), "x".as_bytes())
    write_private(scratch.join("service/a"), "x".as_bytes())
    var listed = names(fs, "/service")
    assert_equal(len(listed), 2)
    assert_equal(listed[0], "a")
    assert_equal(listed[1], "b")
    assert_equal(len(names(fs, "/no-such-service")), 0)
    _ = scratch^


# Proves a listing that fails for another reason than a missing directory is raised: a file where the directory belongs (not a
# directory), and a read the filesystem fails. Catches an uninstall that reads a directory it could not list as an empty one and
# removes the directory over files it did not see.
def test_a_listing_that_fails_for_another_reason_is_an_error() raises:
    var scratch = Scratch.new("uninstall-names-fail")
    var fs = FaultFs.new(scratch.path, Log())
    write_private(scratch.join("a-file"), "x".as_bytes())
    var not_a_directory = Optional[IoError]()
    try:
        _ = names(fs, "/a-file")
    except e:
        not_a_directory = Optional[IoError](e.copy())
    assert_true(Bool(not_a_directory), "a file was listed")
    assert_equal(not_a_directory.value().kind, IoError.NOT_A_DIRECTORY)

    var failing = FaultFs.new(scratch.path, Log()).failing_read(1, False)
    var injected = Optional[IoError]()
    try:
        _ = names(failing, "/")
    except e:
        injected = Optional[IoError](e.copy())
    assert_true(Bool(injected), "the failing read was listed")
    assert_equal(injected.value().kind, IoError.OTHER)
    assert_true("injected failure of read 1" in String(injected.value()), String(injected.value()))
    assert_equal(len(names(failing, "/")), 1, "only that read failed")
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
