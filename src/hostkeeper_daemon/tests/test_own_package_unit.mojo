# =============================================================================
# test_own_package_unit.mojo -- the rules of hostkeeper's own package that need no host.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-daemon/src/own_package_tests.rs, all three:
# a_package_version_is_the_release_with_or_without_a_revision,
# the_switch_is_left_to_the_new_binary_for_a_native_version_or_host and
# a_version_is_any_entry_but_the_links_seals_and_leftovers.
#
# Not ported: none.
#
# Deviations from the Rust: `deferred` takes a `Bool` (a `target.json` was read) for the Rust's `Option<&Target>`, as the library's does;
# the scratch directory is the harness's `Scratch`; a directory that cannot be read is a file, whose listing raises an `IoError`.
# =============================================================================

from hostkeeper_placed.store import InstalledEntry, PlacedRecord
from hostkeeper_steps._sys import mkdir
from std.testing import TestSuite, assert_false, assert_true

from hostkeeper_daemon.own_package_rules import at_version, deferred, has_version
from hostkeeper_daemon_health.testing_scratch import Scratch


# Writes the empty file `path`.
def _touch(path: String) raises:
    with open(path, "w") as f:
        f.write("")


# Whether `has_version(dir)` raises an error.
def _has_version_fails(dir: String) -> Bool:
    try:
        _ = has_version(dir)
    except:
        return True
    return False


# Proves the version the package manager shows is the release that runs with or without a Debian revision, and not a release that
# merely starts with its text. Catches a prefix match that takes `1.2.30`, `1.2.3+b1` or the empty text for `1.2.3`.
def test_a_package_version_is_the_release_with_or_without_a_revision() raises:
    assert_true(at_version("1.2.3", "1.2.3"))
    assert_true(at_version("1.2.3-1", "1.2.3"))
    assert_true(at_version("1.2.3-0ubuntu2", "1.2.3"))
    var others: List[String] = ["1.2.30", "1.2.3+b1", "1.2", "11.2.3", ""]
    for other in others:
        assert_false(at_version(other, "1.2.3"), other)


# Proves the switch of an update of hostkeeper is left to its new binary for a native version, and on a host where hostkeeper runs from
# its native package whatever the version; a version with no `target.json` on a host that records no installer of hostkeeper is not left
# to it. Catches an archive update handed to a binary that does not switch, or a native host switched by the old one.
def test_the_switch_is_left_to_the_new_binary_for_a_native_version_or_host() raises:
    var unrecorded = PlacedRecord()
    var moved = PlacedRecord()
    moved.put_installed("hostkeeper", InstalledEntry.new("apt"))
    assert_false(deferred(False, unrecorded))
    assert_true(deferred(True, unrecorded))
    assert_true(deferred(False, moved))
    assert_true(deferred(True, moved))


# Proves a service directory holds a version when any entry is not a link, a seal or a stage's leftover; a missing directory holds none,
# and one that cannot be read (a file) is an error. Catches a link, a seal or a leftover counted as a version, a missing directory
# taken as a failure, or an unreadable one taken as empty.
def test_a_version_is_any_entry_but_the_links_seals_and_leftovers() raises:
    var scratch = Scratch.new("own_has_version")
    var dir = scratch.join("hostkeeper")
    assert_false(has_version(dir))
    mkdir(dir)
    var names: List[String] = ["current", "previous", "1.0.0.seal", ".stage-x"]
    for name in names:
        _touch(dir + "/" + name)
    assert_false(has_version(dir))
    mkdir(dir + "/1.0.0")
    assert_true(has_version(dir))
    var file = scratch.join("a-file")
    _touch(file)
    assert_true(_has_version_fails(file))
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
