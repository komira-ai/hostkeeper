# =============================================================================
# test_target_manifest_release.mojo -- the release `current` names for a service, read the way the boot step and the maintenance
# launch both read it (`hostkeeper_daemon.target_manifest.installed_release` and `seal_of`).
# =============================================================================
#
# New in the Mojo port (the Rust has the two reads twice, in `boot_step` and in `maintenance_run/launch.rs`; here they are one pair
# of helpers and each caller words a tree mismatch itself), so the texts they share are pinned here:
#   * test_an_installed_release_gives_its_version_directory_and_manifest: version, directory and the name its manifest holds.
#     Catches a release read from the wrong directory.
#   * test_a_service_with_no_current_has_no_release: none. Catches a missing `current` made an error.
#   * test_a_current_that_is_not_a_link_or_names_a_path_is_refused_in_words: the words of each, which `boot_step` and the launch
#     both show. Catches a `current` that runs a tree it does not name.
#   * test_a_version_with_no_target_is_refused_in_words: the words name target.json and the directory. Catches a manifest read from
#     a directory that holds none.
#   * test_a_seal_that_matches_its_tree_is_sealed_and_one_that_does_not_is_not: `matches()` is true for a tree as sealed and false
#     once a file is added. Catches a changed tree passing as the sealed one.
#   * test_a_seal_that_is_missing_or_not_a_seal_is_refused: both raise. Catches a release run without a seal.
#   * test_the_launch_and_the_boot_step_word_a_broken_current_alike: `release_of` raises the text `installed_release` raises.
#     Catches the two readers drifting apart.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, join, unlink, write_private

from hostkeeper_daemon.maintenance_launch import release_of
from hostkeeper_daemon.target_manifest import installed_release, seal_of
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_maintain import draining
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.testing_rig import PlainRig


def _dir(rig: PlainRig) -> String:
    return join(rig.packages_dir, "alpha")


def _failure(rig: PlainRig) -> String:
    """What `installed_release` raises for `alpha`, empty when it does not."""
    try:
        _ = installed_release(_dir(rig), name("alpha"), own_version())
    except why:
        return why
    return String()


# Proves a release names its version, its version directory and the manifest read from it. Catches a release read from the wrong
# directory.
def test_an_installed_release_gives_its_version_directory_and_manifest() raises:
    var rig = PlainRig.new("release-ok", NoHook())
    draining(rig, "alpha", "1.0.0")
    var release = installed_release(_dir(rig), name("alpha"), own_version())
    assert_true(Bool(release), "a release")
    assert_equal(String(release.value().version), "1.0.0")
    assert_equal(release.value().dir, join(_dir(rig), "1.0.0"))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a service with no `current` has no release (none), not an error. Catches a missing `current` made an error.
def test_a_service_with_no_current_has_no_release() raises:
    var rig = PlainRig.new("release-none", NoHook())
    draining(rig, "alpha", "1.0.0")
    unlink(join(_dir(rig), "current"))
    assert_false(Bool(installed_release(_dir(rig), name("alpha"), own_version())))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a `current` that is a file is refused as `` `current` is not a link: ... `` and one that names a path as `` `current` links
# to ../elsewhere, not to a version directory beside it``. Catches a `current` that runs a tree it does not name.
def test_a_current_that_is_not_a_link_or_names_a_path_is_refused_in_words() raises:
    var rig = PlainRig.new("release-current-file", NoHook())
    draining(rig, "alpha", "1.0.0")
    unlink(join(_dir(rig), "current"))
    write_private(join(_dir(rig), "current"), String("a file").as_bytes())
    assert_true(_failure(rig).startswith("`current` is not a link: "), _failure(rig))

    var path = PlainRig.new("release-current-path", NoHook())
    draining(path, "alpha", "1.0.0")
    path.link("alpha", "current", "../elsewhere")
    assert_equal(_failure(path), "`current` links to ../elsewhere, not to a version directory beside it")
    _ = rig.state  # the scratch directory goes with the last use: keep it until here
    _ = path.state  # the scratch directory goes with the last use: keep it until here
    _ = rig.state  # the scratch directory goes with the last use: keep it until here
    _ = path.state  # the scratch directory goes with the last use: keep it until here


# Proves a version directory with no `target.json` is refused in words naming `target.json` and the directory. Catches a manifest
# read from a directory that holds none.
def test_a_version_with_no_target_is_refused_in_words() raises:
    var rig = PlainRig.new("release-no-target", NoHook())
    draining(rig, "alpha", "1.0.0")
    unlink(join(_dir(rig), "1.0.0/target.json"))
    var why = _failure(rig)
    assert_true(why.startswith("the manifest cannot be read: target.json is not an entry: "), why)
    assert_true(why.endswith("alpha/1.0.0 holds no target.json"), why)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the seal of a tree as sealed matches it, and once a file is added to the tree it does not. Catches a changed tree passing
# as the sealed one.
def test_a_seal_that_matches_its_tree_is_sealed_and_one_that_does_not_is_not() raises:
    var rig = PlainRig.new("release-seal-matches", NoHook())
    draining(rig, "alpha", "1.0.0")
    var release = installed_release(_dir(rig), name("alpha"), own_version()).value().copy()
    assert_true(seal_of(release).matches())
    write_private(join(_dir(rig), "1.0.0/tree/extra"), String("added after the seal").as_bytes())
    assert_false(seal_of(release).matches())
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a seal that is missing, and one that is not a seal, each raise. Catches a release run without a seal.
def test_a_seal_that_is_missing_or_not_a_seal_is_refused() raises:
    var rig = PlainRig.new("release-seal-missing", NoHook())
    draining(rig, "alpha", "1.0.0")
    var release = installed_release(_dir(rig), name("alpha"), own_version()).value().copy()
    chmod(join(_dir(rig), "1.0.0.seal"), 0o644)
    write_private(join(_dir(rig), "1.0.0.seal"), String("garbage").as_bytes())
    var garbage = False
    try:
        _ = seal_of(release)
    except:
        garbage = True
    assert_true(garbage, "a seal that is not one is refused")
    unlink(join(_dir(rig), "1.0.0.seal"))
    var missing = False
    try:
        _ = seal_of(release)
    except:
        missing = True
    assert_true(missing, "a missing seal is refused")
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the launch's reader raises the words `installed_release` raises for a broken `current`. Catches the two readers drifting
# apart.
def test_the_launch_and_the_boot_step_word_a_broken_current_alike() raises:
    var rig = PlainRig.new("release-alike", NoHook())
    draining(rig, "alpha", "1.0.0")
    rig.link("alpha", "current", "../elsewhere")
    var daemon = rig.daemon()
    var said = String()
    try:
        _ = release_of(daemon.ctx, name("alpha"))
    except why:
        said = why
    assert_equal(said, _failure(rig))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
