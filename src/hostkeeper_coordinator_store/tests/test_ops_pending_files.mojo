# =============================================================================
# test_ops_pending_files.mojo -- the marker file of the changes pending, in the cases the files make awkward.
# =============================================================================
#
# Written for the port, beside test_ops_pending.mojo: the Rust `ops_pending.rs` writes the marker with a plain file write; the
# Mojo port writes `<path>.new`, syncs it, renames it over the marker and syncs the directory, so the cases are a temporary file
# left by a crash, a marker that cannot be removed, a bare file name, and the text of a marker that records the epoch.
# =============================================================================

from runtime_paths import test_tmpdir
from std.os import makedirs, remove
from std.os.path import exists
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ops_pending import Marker, dir_of, marker_text
from hostkeeper_coordinator_store.ops_state import Exclusion, OpsState
from hostkeeper_coordinator_store.ops_store import OpsStore, Write, ops_on_fake


def _dir(name: String) raises -> String:
    var dir = test_tmpdir() + "/" + name
    makedirs(dir, exist_ok=True)
    return dir^


def _put(path: String, text: String) raises:
    with open(path, "w") as file:
        file.write(text)


def _raise_one(store: OpsStore[Fake], node: String) raises:
    var open = store.open_change(Write.AFTER_MEMORY)
    open.state.excluded.append(Exclusion(String("kbf"), node, String("disk replaced")))
    _ = store.land(open^, AuditEntry.new("operator", "exclude"))


# Proves: the directory of a marker's path is the text before its last slash, `.` for a bare name and `/` for the root's.
# Catches: a directory sync of an empty path, which fails and would be logged as a marker that could not be made.
def test_the_directory_of_a_path_is_what_is_before_its_last_slash() raises:
    assert_equal(dir_of("/var/lib/x/marker"), "/var/lib/x")
    assert_equal(dir_of("marker"), ".")
    assert_equal(dir_of("/marker"), "/")


# Proves: a marker lists the numbers pending and, when the backend has an epoch, that after them; none when it has none.
# Catches: an epoch left out of the marker, which a start-up check could then not compare with the database's.
def test_a_marker_lists_the_numbers_and_the_epoch_when_there_is_one() raises:
    var numbers: List[UInt64] = [41, 42]
    assert_equal(marker_text(numbers, Optional[UInt64]()), '{"unwritten":[41,42]}\n')
    assert_equal(marker_text(numbers, Optional[UInt64](9)), '{"unwritten":[41,42],"epoch":9}\n')


# Proves: a marker whose text is JSON but not an object lists nothing, as every other text that is not a marker does.
# Catches: a start-up check that takes an array for a marker and refuses to start on it.
def test_a_marker_that_is_not_an_object_lists_nothing() raises:
    var path = _dir("marker-array") + "/marker"
    _put(path, "[1,2]")
    assert_equal(Marker.read(path).value().kind, Marker.UNLISTED)
    remove(path)


# Proves: a temporary file left by a crash at the marker's `.new` name is cleared and the marker is made all the same; once the
# commit lands the marker and the temporary name are gone.
# Catches: a marker that is never made again because a file stands where its temporary file goes.
def test_a_temporary_file_left_behind_is_cleared_before_the_marker_is_written() raises:
    var dir = _dir("marker-stale-temp")
    var path = dir + "/marker"
    if exists(path):
        remove(path)
    _put(path + ".new", "left by a crash")
    var fake = Fake()
    fake.watch_file(path)
    var store = ops_on_fake(fake, OpsState()).with_marker(path)
    _raise_one(store, "n1")
    assert_equal(fake.watched()[0], '{"unwritten":[1]}\n')
    assert_false(exists(path))
    assert_false(exists(path + ".new"))
    assert_false(store.halt_unwritten())


# Proves: a marker that cannot be removed once the commit landed (a directory with something in it stands at its name) is logged
# and stays noted: the store still says a change is not written, so a start-up check does not take the host for settled.
# Catches: a marker forgotten that is still there, which the start-up check would read as an unfinished halt.
def test_a_marker_that_cannot_be_removed_stays_noted() raises:
    var dir = _dir("marker-is-directory")
    var path = dir + "/marker"
    makedirs(path, exist_ok=True)
    _put(path + "/inside", "x")
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState()).with_marker(path)
    _raise_one(store, "n1")
    assert_equal(fake.commits(), 1)
    assert_true(store.halt_unwritten())
    remove(path + "/inside")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
