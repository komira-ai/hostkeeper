# =============================================================================
# test_layout_paths.mojo -- the path arithmetic of the state directories: the parent of a path as `Path::parent` cuts it, the join
# of a bare name, and the making of every missing parent.
# =============================================================================
#
# The port of the parts of crates/hostkeeper-daemon/src/layout.rs that std's `Path` does in Rust (`parent`, `join`) and
# `DirBuilder::recursive`; tests/state_dirs.rs reaches them only with absolute paths without a doubled or trailing slash
# (test_state_dirs.mojo). These tests reach the other spellings.
#
# Not ported: none. Deviation: the Mojo cuts the paths by hand, so each spelling a host's config can give is pinned.
# =============================================================================

from libc.path_calls import FileKind
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.layout import _join_path, _make_all, _parent
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_steps._sys import join, lstat


def _is_dir(path: String) raises -> Bool:
    var found = lstat(path)
    return Bool(found) and found.value().kind == FileKind.DIRECTORY


# Proves the parent of a path drops trailing slashes before and after the cut: `/a/b/` and `/a/b//` have the parent `/a`, `/a//b`
# has `/a` (the doubled slash is not a part), `/ab` has the root, the root has itself, and a path of two or more characters with no
# slash has the empty parent. Catches a state directory written with a trailing slash that puts the hooks directory inside it, and a
# doubled slash that makes an empty part.
def test_the_parent_of_a_path_is_cut_as_path_parent_cuts_it() raises:
    assert_equal(_parent("/a/b"), "/a")
    assert_equal(_parent("/a/b/"), "/a")
    assert_equal(_parent("/a/b//"), "/a")
    assert_equal(_parent("/a//b"), "/a")
    assert_equal(_parent("/ab"), "/")
    assert_equal(_parent("/"), "/")
    assert_equal(_parent("ab"), "")
    assert_equal(_parent("ab/cd"), "ab")


# Proves a name joined to an empty directory is the bare name, and to any other the path below it. Catches a hooks directory
# `/hooks` made at the root for a state directory that is a bare name.
def test_a_name_joined_to_an_empty_directory_is_bare() raises:
    assert_equal(_join_path("", "hooks"), "hooks")
    assert_equal(_join_path("/var/lib/updater", "hooks"), "/var/lib/updater/hooks")


# Proves the making of missing parents makes every one, leaves what is there, and makes nothing for the empty path. Catches a
# recursion that stops at the first missing parent or tries to make the empty path.
def test_every_missing_parent_is_made_and_the_empty_path_makes_nothing() raises:
    var scratch = Scratch.new("layout-make-all")
    var deep = scratch.join("one/two/three")
    _make_all(deep, 0o755)
    assert_true(_is_dir(scratch.join("one")))
    assert_true(_is_dir(scratch.join("one/two")))
    assert_true(_is_dir(deep))
    _make_all(deep, 0o755)
    assert_true(_is_dir(deep))

    _make_all("", 0o755)
    assert_false(Bool(lstat(join(scratch.path, "three"))))
    assert_true(scratch.path.byte_length() > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
