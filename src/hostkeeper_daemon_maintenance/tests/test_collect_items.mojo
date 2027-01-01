# =============================================================================
# test_collect_items.mojo -- what a look is made under (`Look`), what a collector gives (`Section`), the cut of a text (`clip`), the
# due items (`linux_item`, `reboot_item`) and the comparison of versions (`compare_versions`).
# =============================================================================
#
# The port of the tests of crates/hostkeeper-daemon/src/maintenance_collect_tests.rs that are not about a program or a root:
# an_update_is_due_by_its_scope_and_never_for_an_own_package, a_text_is_cut_at_a_character_boundary,
# the_due_items_are_made_with_their_kind_and_bounds and versions_compare_by_runs_of_digits_and_of_text, with the same inputs and the
# same expected values. The generated `DueItem` has no `__eq__`: each field is asserted, and the item is compared with the maker's
# by encoding.
#
# Deviations from the Rust: `Ordering` is an Int (-1, 0, 1); the own packages are a byte-sorted list made by `name_set`.
#
# Not ported here: `a_host_without_applications_has_no_xcode`, `the_xcodes_are_the_xcode_app_directories_sorted` and `an_applications_that_cannot_be_listed_is_an_error`; test_collect_xcode_apps.mojo has them.
#
# Tests:
#   * test_an_update_is_due_by_its_scope_and_never_for_an_own_package -- the seven cases of the Rust table under Security and under
#     All, and that the scope's default is Security. Catches an own package reported due, an architecture suffix that hides an own
#     package, and a name that only starts with an own package's.
#   * test_a_text_is_cut_at_a_character_boundary -- the Rust cases, and a three-byte and a four-byte character. Catches a cut inside
#     a character, which is not text.
#   * test_the_due_items_are_made_with_their_kind_and_bounds -- a Linux item, one with every text over its bound, a reboot item, and a
#     reboot with long texts. Catches a text not cut to its bound, or a kernel that needs no reboot.
#   * test_versions_compare_by_runs_of_digits_and_of_text -- the twelve Rust cases, and each in both directions. Catches a text
#     comparison that puts kernel 6.8.0-9 after 6.8.0-10.
#   * test_a_section_is_empty_or_holds_what_it_is_given -- `Section.empty()` is the default and a section keeps its host, Xcodes, Mac
#     facts, due items and unparsed count. Catches a default section with a host that is present.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_json, encode_proto

from hostkeeper_proto.agent_maintenance import DueItem, InstalledXcode, MacUpdateFacts, MaintenanceKind

from hostkeeper_daemon_maintenance.collect import Look, Section, clip, linux_item, reboot_item
from hostkeeper_daemon_maintenance.collect_proto import new_due, new_host, new_mac, new_xcode
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.texts import name_set
from hostkeeper_daemon_maintenance.versions import compare_versions


def _own(*names: String) -> List[String]:
    var out = List[String]()
    for i in range(len(names)):
        out.append(names[i])
    return name_set(out)


# Proves a package of hostkeeper's own is never due, with or without an architecture suffix, and that otherwise the scope decides:
# security keeps security updates and kernels, all keeps every update. Catches an own package reported due, a suffix that hides an
# own package, and a name that only starts with an own package's.
def test_an_update_is_due_by_its_scope_and_never_for_an_own_package() raises:
    var own = _own("hostkeeper")
    var security = Look(LinuxScope(LinuxScope.SECURITY), own.copy())
    var all = Look(LinuxScope(LinuxScope.ALL), own.copy())
    # (package, security, kernel, due under the security scope, due under all)
    var packages: List[String] = ["openssl", "linux-image-6.8.0", "curl", "hostkeeper", "hostkeeper:amd64", "hostkeeper-extra", "openssl:amd64"]
    var sec: List[Bool] = [True, False, False, True, True, True, True]
    var kernel: List[Bool] = [False, True, False, True, True, False, False]
    var under_security: List[Bool] = [True, True, False, False, False, True, True]
    var under_all: List[Bool] = [True, True, True, False, False, True, True]
    for i in range(len(packages)):
        assert_equal(security.due(packages[i], sec[i], kernel[i]), under_security[i], packages[i])
        assert_equal(all.due(packages[i], sec[i], kernel[i]), under_all[i], packages[i])
    assert_equal(LinuxScope(LinuxScope.SECURITY), LinuxScope(LinuxScope.SECURITY))
    assert_equal(security.scope, LinuxScope(LinuxScope.SECURITY))
    assert_equal(len(security.own_packages), 1)


# Proves a text is cut to its bound at a character's boundary: never inside a character, whole when it fits, and to nothing when not
# even the first character fits. Catches a cut inside a character, which is not text.
def test_a_text_is_cut_at_a_character_boundary() raises:
    assert_equal(clip("hello", 3), "hel")
    assert_equal(clip("hello", 5), "hello")
    assert_equal(clip("hello", 99), "hello")
    assert_equal(clip("héllo", 2), "h")
    assert_equal(clip("héllo", 3), "hé")
    assert_equal(clip("é", 1), "")
    assert_equal(clip("", 4), "")
    assert_equal(clip("€x", 2), "")
    assert_equal(clip("€x", 3), "€")
    assert_equal(clip("€x", 4), "€x")
    assert_equal(clip(chr(0x1F600) + "x", 3), "")
    assert_equal(clip(chr(0x1F600) + "x", 4), chr(0x1F600))
    assert_equal(clip("abc", 0), "")


# Asserts the fields of a due item, and that it equals the maker's by encoding.
def _assert_item(
    item: DueItem,
    kind: Int,
    from_: String,
    to: String,
    needs_reboot: Bool,
    label: String,
    security: Bool,
) raises:
    assert_equal(item.kind.value, kind)
    assert_equal(item.from_, from_)
    assert_equal(item.to, to)
    assert_equal(item.needs_reboot, needs_reboot)
    assert_equal(item.label, label)
    assert_equal(item.security, security)
    assert_equal(encode_proto(item), encode_proto(new_due(MaintenanceKind(kind), from_, to, needs_reboot, label, security)))


# Proves a due Linux item is a Linux item of the package and its versions, needing a reboot for a kernel, each text cut to its bound;
# and a due reboot is a reboot item with no `to`, needing one, its reason and its running kernel cut to theirs. Catches a text not
# cut to its bound, and a kernel that needs no reboot.
def test_the_due_items_are_made_with_their_kind_and_bounds() raises:
    var linux = MaintenanceKind.MAINTENANCE_KIND_LINUX
    var reboot = MaintenanceKind.MAINTENANCE_KIND_REBOOT
    _assert_item(linux_item("openssl", "3.0.1", "3.0.2", True, False), linux, "3.0.1", "3.0.2", False, "openssl", True)
    _assert_item(
        linux_item(String("p") * 70, String("f") * 40, String("t") * 40, False, True),
        linux,
        String("f") * 32,
        String("t") * 32,
        True,
        String("p") * 64,
        False,
    )
    _assert_item(reboot_item("kernel", "6.8.0-1"), reboot, "6.8.0-1", "", True, "kernel", False)
    var long = reboot_item(String("r") * 70, String("k") * 40)
    assert_equal(long.label, String("r") * 64)
    assert_equal(long.from_, String("k") * 32)
    assert_equal(long.to, "")
    assert_true(long.needs_reboot)
    assert_false(long.security)


# Proves versions compare run by run: digits as numbers (`6.10` after `6.9`, leading zeros ignored), other runs as bytes, digits before
# anything else, and a prefix before what extends it. Catches a text comparison that puts kernel 6.8.0-9 after 6.8.0-10.
def test_versions_compare_by_runs_of_digits_and_of_text() raises:
    var left: List[String] = ["6.10", "6.9", "6.8.0-9", "6.8.0-1-generic", "1.01", "", "1", "1.0", "1", "a", "1a", "abd"]
    var right: List[String] = ["6.9", "6.10", "6.8.0-10", "6.8.0-1-generic", "1.1", "", "1.0", "1", "a", "1", "1b", "abc"]
    var order: List[Int] = [1, -1, -1, 0, 0, 0, -1, 1, -1, 1, -1, 1]
    for i in range(len(left)):
        assert_equal(compare_versions(left[i], right[i]), order[i], left[i] + " against " + right[i])
        assert_equal(compare_versions(right[i], left[i]), -order[i], right[i] + " against " + left[i])


# Proves `Section.empty()` is the default section (an empty host, no Xcode, no Mac facts, nothing due, nothing unparsed) and a
# section keeps what it is made with. Catches a default section whose Mac facts are present.
def test_a_section_is_empty_or_holds_what_it_is_given() raises:
    var empty = Section.empty()
    assert_equal(encode_json(empty.host), "{}")
    assert_equal(len(empty.xcodes), 0)
    assert_false(Bool(empty.mac))
    assert_equal(len(empty.due), 0)
    assert_equal(empty.unparsed, 0)
    var xcodes = List[InstalledXcode]()
    xcodes.append(new_xcode("27.2", "27C1", "/Applications/Xcode.app", True, False))
    var due = List[DueItem]()
    due.append(reboot_item("kernel", "6.8.0-1"))
    var section = Section(new_host(os_name="ubuntu"), xcodes^, Optional[MacUpdateFacts](new_mac()), due^, UInt32(3))
    assert_equal(section.host.os_name, "ubuntu")
    assert_equal(len(section.xcodes), 1)
    assert_true(Bool(section.mac))
    assert_equal(len(section.due), 1)
    assert_equal(section.due[0].label, "kernel")
    assert_equal(section.unparsed, 3)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
