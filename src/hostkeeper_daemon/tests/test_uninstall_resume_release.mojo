# =============================================================================
# test_uninstall_resume_release.mojo -- an uninstall of a service whose `current` release is not what was verified: each way the
# release can be unreadable refuses the order before anything changes.
# =============================================================================
#
# The port of the refusals of `current_release` in crates/hostkeeper-daemon/src/uninstall.rs: a manifest that cannot be read, a
# seal that is not a seal, a tree that cannot be sealed, a hook the sealed tree does not hold, and a tree with a file others may
# write. The Rust tests of the file (tests/uninstall.rs) run the two that tests/uninstall.rs names (a seal that is missing and a
# tree that is not the one sealed); the other five are tests of their own here.
#
# Deviations from the Rust: a package is put on the host with `running` and damaged by the test (its `target.json`, its seal, its
# tree), then sealed again where the test means the tree to differ from the verified one only in what the check names. A release
# that is refused ends the order `release_unreadable` with the text of the first check that failed; the tests compare the token and
# that nothing changed (no tombstone, no stop, no hook), not the words of the checks, which belong to their own tests.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import chmod, join, symlink, unlink_if_there, write_private

from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.target import TARGET_FILE
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import d, uninstall_order
from hostkeeper_daemon.testing_versions import hook_path


def _replace(path: String, text: String) raises:
    """The file `path` holding `text`, whatever it held (a sealed file is read-only)."""
    _ = unlink_if_there(path)
    write_private(path, text.as_bytes())


def _assert_refused_unreadable(farm: StdHost) raises:
    """The uninstall of `web` is refused `release_unreadable`, with a text, before anything changed: no tombstone, no unit stopped,
    no hook run."""
    var reply = farm.daemon().order(uninstall_order("web", 1))
    assert_true(reply.kind == Reply.REFUSED, String(reply))
    assert_true(reply.refusal() == Optional(Refusal.RELEASE_UNREADABLE), String(reply))
    assert_true(reply.detail.byte_length() > 0, "the refusal says why")
    assert_equal(len(farm.rig.placed_record().tombstone_services()), 0)
    assert_equal(len(farm.launcher.stops()), 0)
    assert_equal(len(farm.launcher.additive_runs()), 0)


# Proves a release whose `target.json` cannot be read is refused: the manifest of the version comes from it, so a file that is not
# the JSON of an entry ends the uninstall `release_unreadable` before a tombstone is written. Catches an uninstall that begins for
# a release whose manifest it cannot read.
def test_a_release_whose_manifest_cannot_be_read_is_refused() raises:
    var farm = StdHost.new("uninstall-resume-manifest")
    farm.running("web", "1.0.0")
    _replace(join(farm.version_dir("web", "1.0.0"), String(TARGET_FILE)), "{")
    _assert_refused_unreadable(farm)
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a release whose seal is not a seal is refused: the seal file holds text that does not parse, so the tree cannot be
# compared with it and the uninstall ends `release_unreadable`, nothing changed. Catches a release taken as verified when its seal
# cannot be read as one.
def test_a_release_whose_seal_does_not_parse_is_refused() raises:
    var farm = StdHost.new("uninstall-resume-seal")
    farm.running("web", "1.0.0")
    _replace(join(farm.packages_dir, "web/1.0.0.seal"), "not a seal")
    _assert_refused_unreadable(farm)
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a release whose tree cannot be sealed is refused: a link beside `tree/`, which a sealed version never holds, leaves the
# tree with no digest, and the uninstall ends `release_unreadable`, nothing changed. Catches a release run from a tree that holds
# what the seal's walk refuses.
def test_a_release_whose_tree_cannot_be_sealed_is_refused() raises:
    var farm = StdHost.new("uninstall-resume-unsealable")
    farm.running("web", "1.0.0")
    symlink("tree", join(farm.version_dir("web", "1.0.0"), "stray"))
    _assert_refused_unreadable(farm)
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a release whose hook is not in its tree is refused though the tree is the one sealed: the hook the manifest names is
# removed and the version sealed again, so the digest agrees and the check of the hook is what fails; the order ends
# `release_unreadable`, no hook runs. Catches a hook looked for outside the sealed tree, or a missing hook that is run.
def test_a_release_whose_hook_is_missing_from_the_sealed_tree_is_refused() raises:
    var farm = StdHost.new("uninstall-resume-hook")
    farm.running("web", "1.0.0")
    _ = unlink_if_there(join(farm.version_dir("web", "1.0.0"), "tree/" + hook_path("web")))
    farm.seal("web", "1.0.0", d())
    _assert_refused_unreadable(farm)
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a release with built-in steps is checked all the same: a manifest with no hook command runs nothing from the tree, but a
# file in it that others may write is refused (the version is sealed again with it, so the digest agrees), and the uninstall ends
# `release_unreadable`, nothing changed. Catches a built-in release that skips the checks of its tree.
def test_a_built_in_release_whose_tree_others_may_write_is_refused() raises:
    var farm = StdHost.new("uninstall-resume-builtin")
    var text = manifest_text("web", "1.0.0").replace('command = ["bin/hook", "update-hook"]', "command = []")
    farm.add_with("web", "1.0.0", text)
    farm.link("web", "current", "1.0.0")
    var stray = join(farm.version_dir("web", "1.0.0"), "tree/stray")
    _replace(stray, "x")
    chmod(stray, 0o666)
    farm.seal("web", "1.0.0", d())
    _assert_refused_unreadable(farm)
    _ = farm.state  # the host's directory goes with its last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
