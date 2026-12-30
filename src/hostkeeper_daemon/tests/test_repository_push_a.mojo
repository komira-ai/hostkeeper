# =============================================================================
# test_repository_push_a.mojo -- the repository sets the coordinator pushes: files already in place are adopted, and a directory
# that differs, is missing or is a file is replaced by the set's files.
# =============================================================================
#
# The port of the first eight tests of crates/hostkeeper-daemon/src/repository_push_tests.rs:
# files_already_in_place_are_adopted_without_a_write, the_sink_reports_a_set_it_adopted,
# the_held_scripts_files_are_what_a_set_for_komira_renders, a_differing_directory_is_replaced_whole,
# a_missing_directory_and_parent_are_made, a_file_where_the_directory_belongs_is_replaced,
# files_the_loader_refuses_are_not_adopted and a_directory_with_a_file_missing_or_changed_is_replaced.
# The rest are test_repository_push_b.mojo, test_repository_push_c.mojo and test_repository_push_hook.mojo.
#
# The Rust `#[cfg_attr(not(target_os = "linux"), ignore)]` of the replacing tests is not carried: these run on Linux.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_release.registry_files import HostFile, render
from hostkeeper_steps._sys import chmod, join, lstat, read_file, unlink, write_private

from hostkeeper_daemon.link_seam import RepositoriesReport, RepositoryRefusal
from hostkeeper_daemon.repository_shared import Applied
from hostkeeper_daemon.testing_assert import lines
from hostkeeper_daemon.testing_mirror_push import assert_strs, bytes_of, exists, mode_of, put_file, strs, text_of
from hostkeeper_daemon.testing_mirror_push_rig import Rig, SHAPE_LIVE_FILE, komira, komira_files


# Proves a live directory that already holds the set's files byte for byte (what the held script wrote) is adopted: nothing is
# written (the directory and each file keep their inode and modification time), the set is in force, and its entries are in
# use.
# Catches an adoption that rewrites files that are already right, or one that does not put the entries in use.
def test_files_already_in_place_are_adopted_without_a_write() raises:
    var rig = Rig.new("push_adopt")
    var set = komira(3, 1)
    rig.place(render(set.entries, rig.live, rig.mirror()))
    var before = List[Int]()
    for name in komira_files():
        var meta = lstat(join(rig.live, name)).value()
        before.append(meta.inode)
        before.append(meta.mtime_ns)
    var dir = lstat(rig.live).value().inode
    assert_equal(rig.push.apply_set(set), Applied.adopted())
    var after = List[Int]()
    for name in komira_files():
        var meta = lstat(join(rig.live, name)).value()
        after.append(meta.inode)
        after.append(meta.mtime_ns)
    assert_true(before == after)
    assert_equal(lstat(rig.live).value().inode, dir)
    assert_false(exists(rig.staging()))
    assert_strs(rig.in_use(), strs("komira-stable", "komira-testing"))


# Proves the sink takes the files already in place as the set in force, says so in the log, and reports the set's generation
# and digest.
# Catches a report that names the wrong generation or digest, or an adoption the log does not say.
def test_the_sink_reports_a_set_it_adopted() raises:
    var rig = Rig.new("push_sink_adopt")
    var set = komira(6, 1)
    rig.place(render(set.entries, rig.live, rig.mirror()))
    rig.push.apply(set)
    assert_true(rig.push.report() == RepositoriesReport(6, set.digest, Optional[RepositoryRefusal]()))
    assert_strs(
        lines(rig.log), strs("repositories generation 6: the files already in place are in force")
    )


def _named(files: List[HostFile], name: String) -> Optional[String]:
    for file in files:
        if file.name == name:
            return Optional[String](text_of(file.bytes))
    return None


# Proves the held script's own files are the files adopted: the rendering for komira, written as the script does, is taken as it
# is.
# Catches a rendering that drifts from what the held script writes, which would make every host rewrite its files.
def test_the_held_scripts_files_are_what_a_set_for_komira_renders() raises:
    var rig = Rig.new("push_script")
    var set = komira(1, 2)
    var files = render(set.entries, rig.live, rig.mirror())
    var stable = _named(files, "komira-stable.sources")
    var testing = _named(files, "komira-testing.sources")
    assert_true(Bool(stable))
    assert_true(Bool(testing))
    assert_equal(stable.value(), _stanza(rig.live, "stable"))
    assert_equal(testing.value(), _stanza(rig.live, "testing"))


def _stanza(live: String, suite: String) -> String:
    return (
        "Types: deb\nURIs: https://repo.example.com/debian\nSuites: "
        + suite
        + "\nComponents: main\nSigned-By: "
        + live
        + "/komira.gpg\n"
    )


# Proves a live directory that differs (other bytes, a stray file) is replaced whole: the new files are there at 0644 in a
# directory at 0755, the stray is gone, no staging directory is left, and the entries in use are the set's.
# Catches a replacement that keeps a stray file, or leaves modes the loader refuses.
def test_a_differing_directory_is_replaced_whole() raises:
    var rig = Rig.new("push_replace")
    var old = komira(1, 1)
    rig.place(render(old.entries, rig.live, rig.mirror()))
    put_file(join(rig.live, "stray.sources"), "x")
    var set = komira(2, 2)
    assert_equal(rig.push.apply_set(set), Applied.written())
    assert_strs(rig.names(), komira_files())
    assert_true(read_file(join(rig.live, "komira.gpg")) == set.entries[0].keyring)
    for name in komira_files():
        assert_equal(mode_of(join(rig.live, name)), 0o644, name)
    assert_equal(mode_of(rig.live), 0o755)
    assert_false(exists(rig.staging()))
    assert_strs(rig.in_use(), strs("komira-stable", "komira-testing"))


# Proves a live directory that is not there is made: its parent is made too, and the set is written in place by a rename.
# Catches a first set on a host with no repository directory that fails or leaves its staging directory.
def test_a_missing_directory_and_parent_are_made() raises:
    var rig = Rig.new("push_absent")
    assert_false(exists(rig.live))
    assert_equal(rig.push.apply_set(komira(1, 1)), Applied.written())
    assert_strs(rig.names(), komira_files())
    assert_false(exists(rig.staging()))


# Proves a live path that is a file, not a directory, is replaced by the set, and the file is removed.
# Catches a set that is refused, or half written, because a file is where the directory belongs.
def test_a_file_where_the_directory_belongs_is_replaced() raises:
    var rig = Rig.shaped("push_file", SHAPE_LIVE_FILE)
    assert_equal(rig.push.apply_set(komira(1, 1)), Applied.written())
    assert_strs(rig.names(), komira_files())
    assert_false(exists(rig.staging()))


# Proves the same bytes with a file the loader refuses (writable by its group) are not adopted: the directory is replaced by
# files the loader takes.
# Catches an adoption that trusts file contents alone and leaves a keyring that is group-writable.
def test_files_the_loader_refuses_are_not_adopted() raises:
    var rig = Rig.new("push_unsound")
    var set = komira(1, 1)
    rig.place(render(set.entries, rig.live, rig.mirror()))
    chmod(join(rig.live, "komira.gpg"), 0o664)
    assert_equal(rig.push.apply_set(set), Applied.written())
    assert_equal(mode_of(join(rig.live, "komira.gpg")), 0o644)
    _ = rig.scratch.path  # the scratch directory goes with its last use: keep it until here


# Proves one file missing, or one file's bytes changed, is not adopted either.
# Catches an adoption of a directory that holds fewer files than the set, or other bytes in one of them.
def test_a_directory_with_a_file_missing_or_changed_is_replaced() raises:
    for change in range(2):
        var rig = Rig.new("push_partial_" + String(change))
        var set = komira(1, 1)
        rig.place(render(set.entries, rig.live, rig.mirror()))
        if change == 0:
            unlink(join(rig.live, "komira-testing.sources"))
        else:
            var changed = bytes_of("changed")
            write_private(join(rig.live, "komira-testing.sources"), Span(changed))
        assert_equal(rig.push.apply_set(set), Applied.written())
        assert_strs(rig.names(), komira_files())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
