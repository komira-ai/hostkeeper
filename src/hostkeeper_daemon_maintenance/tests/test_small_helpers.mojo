# =============================================================================
# test_small_helpers.mojo -- small private helpers of the package, asserted at their edges: the parent of a path, the split of a
# probe file's path, the byte comparison of versions, the word of an unknown kind, and the comparison and printing of a kind state.
# =============================================================================
#
# Tests:
#   test_parent_of_a_path  -- trailing slashes are ignored, a bare name has parent ".", a path under the root has parent "/", the
#       root and the empty path have none. Catches a parent of "/a" given as "".
#   test_probe_path_is_split_into_directory_and_name  -- "name" is (".", "name"), "/name" is ("/", "name"), "/a/b" is ("/a",
#       "b"). Catches a file under the root written to the current directory.
#   test_byte_comparison_orders_a_prefix_first  -- a prefix is less than the longer text, longer is greater, equal is 0, the
#       first differing byte decides. Catches a prefix ordered after its extension.
#   test_an_unknown_kind_has_no_name  -- a kind outside 1..6 names nothing. Catches a name invented for it.
#   test_kind_states_compare_by_tag_and_boot  -- states with different tags, the same tag and different boots, and equal ones;
#       a reboot under way without a boot prints None. Catches a boot left out of the comparison.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps.clock import BootId

from hostkeeper_daemon_maintenance.hook_params import Kind
from hostkeeper_daemon_maintenance.hook_ports import KindState
from hostkeeper_daemon_maintenance.hook_store import _parent_of
from hostkeeper_daemon_maintenance.probe_file import _split
from hostkeeper_daemon_maintenance.versions import _compare_bytes


def test_parent_of_a_path() raises:
    assert_equal(_parent_of("/a/b/").value(), "/a")
    assert_equal(_parent_of("name").value(), ".")
    assert_equal(_parent_of("/name").value(), "/")
    assert_equal(_parent_of("/a//b").value(), "/a")
    assert_equal(_parent_of("//name").value(), "/")
    assert_false(Bool(_parent_of("/")))
    assert_false(Bool(_parent_of("")))


def test_probe_path_is_split_into_directory_and_name() raises:
    var bare = _split("name")
    assert_equal(bare[0], ".")
    assert_equal(bare[1], "name")
    var rooted = _split("/name")
    assert_equal(rooted[0], "/")
    assert_equal(rooted[1], "name")
    var deep = _split("/a/b")
    assert_equal(deep[0], "/a")
    assert_equal(deep[1], "b")


def test_byte_comparison_orders_a_prefix_first() raises:
    assert_equal(_compare_bytes("ab", "abc"), -1)
    assert_equal(_compare_bytes("abc", "ab"), 1)
    assert_equal(_compare_bytes("abc", "abc"), 0)
    assert_equal(_compare_bytes("abd", "abc"), 1)
    assert_equal(_compare_bytes("abb", "abc"), -1)


def test_an_unknown_kind_has_no_name() raises:
    assert_equal(Kind(99).name(), "")


def test_kind_states_compare_by_tag_and_boot() raises:
    var a = BootId.uuid("the test's boot id", "11111111-1111-1111-1111-111111111111")
    var b = BootId.uuid("the test's boot id", "22222222-2222-2222-2222-222222222222")
    assert_true(KindState.pending() != KindState.applied())
    assert_true(KindState.reboot_under_way(a.copy()) != KindState.reboot_under_way(b^))
    assert_true(KindState.reboot_under_way(a.copy()) == KindState.reboot_under_way(a.copy()))
    assert_true(KindState.pending() != KindState.reboot_under_way(a^))
    assert_equal(String(KindState(KindState.REBOOT_UNDER_WAY, None)), "RebootUnderWay { boot: None }")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
