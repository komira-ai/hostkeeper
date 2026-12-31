# =============================================================================
# test_tree_unit.mojo -- a repository package's unit files in its extracted tree, and the links
# a unit's `[Install]` section asks for (packages-native.md section 10.2).
# =============================================================================
#
# The port of the first four tests of crates/hostkeeper-install/tests/tree.rs
# (`unit_file_finds_a_regular_file_in_either_directory`, `install_links_follow_wanted_by_and_required_by`,
# `install_links_follow_an_empty_assignment_and_ignore_other_sections` and
# `install_links_skip_a_target_that_is_not_a_unit_name`), under their names, over scratch trees.
# The rest of that file is in test_tree_enable.mojo. The Rust `BTreeSet<String>` that `install_links`
# answers is a `List[String]` sorted by bytes, each link once. `unit_file` answers an
# `Optional[String]`.
#
# New in the Mojo port: `UNIT_DIRS`, and a unit file that is a link to a directory.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, join, mkdir_p, symlink, write_private
from hostkeeper_steps.fakes import scratch

from hostkeeper_install.repository_tree import UNIT_DIRS, install_links, unit_file


def _parent(path: String) -> String:
    var at = path.rfind("/").or_else(-1)
    var out = String()
    var bytes = path.as_bytes()
    for i in range(at):
        out += chr(Int(bytes[i]))
    return out^


def _tree(name: String) raises -> String:
    """The root of an empty tree in a new scratch directory."""
    var root = join(scratch(test_tmpdir(), "tree_unit_" + name), "tree")
    mkdir_p(root)
    return root^


def _file(root: String, rel: String, text: String, mode: Int) raises:
    var path = join(root, rel)
    mkdir_p(_parent(path))
    var bytes = List[UInt8]()
    bytes.extend(text.as_bytes())
    write_private(path, Span(bytes))
    chmod(path, mode)


def _links(unit: String, text: String) -> List[String]:
    return install_links(unit, text)


def _assert_links(got: List[String], *want: String) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


# Proves `unit_file` finds a regular file in `usr/lib/systemd/system` first and
# `lib/systemd/system` next, and nothing for a link, a directory or a missing unit.
# Catches a unit that is found through a link (a package pointing outside its tree), a directory
# taken for a unit, or the two directories tried in the other order.
def test_unit_file_finds_a_regular_file_in_either_directory() raises:
    var root = _tree("unit_file")
    _file(root, "usr/lib/systemd/system/a.service", "x", 0o644)
    _file(root, "lib/systemd/system/b.service", "x", 0o644)
    _file(root, "usr/lib/systemd/system/both.service", "x", 0o644)
    _file(root, "lib/systemd/system/both.service", "y", 0o644)
    symlink("a.service", join(root, "usr/lib/systemd/system/link.service"))
    mkdir_p(join(root, "usr/lib/systemd/system/dir.service"))
    assert_equal(unit_file(root, "a.service").value(), "usr/lib/systemd/system/a.service")
    assert_equal(unit_file(root, "b.service").value(), "lib/systemd/system/b.service")
    assert_equal(unit_file(root, "both.service").value(), "usr/lib/systemd/system/both.service")
    assert_false(Bool(unit_file(root, "link.service")))
    assert_false(Bool(unit_file(root, "dir.service")))
    assert_false(Bool(unit_file(root, "missing.service")))
    assert_equal(len(UNIT_DIRS()), 2)
    assert_equal(UNIT_DIRS()[0], "usr/lib/systemd/system")
    assert_equal(UNIT_DIRS()[1], "lib/systemd/system")


# Proves `WantedBy=` gives a `<target>.wants/<unit>` link and `RequiredBy=` a
# `<target>.requires/<unit>` link, several targets on one line or on several lines give one
# each, and a unit with no `[Install]` gives none.
# Catches a link of the wrong kind, a target on a second line that is lost, and a link for a
# unit that asks for none.
def test_install_links_follow_wanted_by_and_required_by() raises:
    var unit = "mdm.service"
    _assert_links(
        _links(
            unit,
            "[Unit]\nDescription=x\n[Service]\nExecStart=/x\n[Install]\nWantedBy=multi-user.target\n",
        ),
        "multi-user.target.wants/mdm.service",
    )
    _assert_links(
        _links(unit, "[Install]\nRequiredBy=multi-user.target\n"),
        "multi-user.target.requires/mdm.service",
    )
    _assert_links(
        _links(
            unit,
            "[Install]\nWantedBy=multi-user.target timers.target\nWantedBy=default.target\nRequiredBy=network-online.target\n",
        ),
        "default.target.wants/mdm.service",
        "multi-user.target.wants/mdm.service",
        "network-online.target.requires/mdm.service",
        "timers.target.wants/mdm.service",
    )
    _assert_links(
        _links(
            unit,
            "[Install]\n  WantedBy = multi-user.target  \nAlias=x.service\nAlso=y.service\nnot an assignment\n",
        ),
        "multi-user.target.wants/mdm.service",
    )
    assert_equal(len(_links(unit, "[Service]\nExecStart=/x\n")), 0)
    assert_equal(len(_links(unit, "")), 0)


# Proves an empty assignment drops the targets before it (as systemd reads it), later ones
# still count, and a target named outside `[Install]` is ignored.
# Catches a unit that is enabled where systemd would leave it off, and a key of another section
# that is read as the install section's.
def test_install_links_follow_an_empty_assignment_and_ignore_other_sections() raises:
    var unit = "mdm.service"
    assert_equal(len(_links(unit, "[Install]\nWantedBy=multi-user.target\nWantedBy=\n")), 0)
    _assert_links(
        _links(unit, "[Install]\nWantedBy=multi-user.target\nWantedBy=\nWantedBy=timers.target\n"),
        "timers.target.wants/mdm.service",
    )
    _assert_links(
        _links(unit, "[Install]\nWantedBy=multi-user.target\nRequiredBy=timers.target\nRequiredBy=\n"),
        "multi-user.target.wants/mdm.service",
    )
    assert_equal(
        len(_links(unit, "[Unit]\nWantedBy=multi-user.target\n[Service]\nRequiredBy=timers.target\n")), 0
    )
    _assert_links(
        _links(unit, "[Install]\nWantedBy=multi-user.target\n[Other]\nWantedBy=timers.target\n"),
        "multi-user.target.wants/mdm.service",
    )
    _assert_links(
        _links(
            unit,
            "[Install]\nWantedBy=multi-user.target\n[Unit]\n[Install]\nRequiredBy=timers.target\n",
        ),
        "multi-user.target.wants/mdm.service",
        "timers.target.requires/mdm.service",
    )


# Proves a target that is not a unit name (no dot, a slash, an odd byte, 256 bytes) yields no
# link and no refusal, the good targets beside it still link, and one of 255 bytes is accepted.
# Catches a target with a slash that names a path out of the directory, and a bound that is off
# by one.
def test_install_links_skip_a_target_that_is_not_a_unit_name() raises:
    var long = String("a") * 249 + ".target"
    var keys = List[String]()
    var targets = List[String]()
    keys.append("WantedBy")
    targets.append("nodot")
    keys.append("WantedBy")
    targets.append("a/timers.target")
    keys.append("RequiredBy")
    targets.append("bad name.timer,x")
    keys.append("WantedBy")
    targets.append("é.target")
    keys.append("RequiredBy")
    targets.append("../x.target")
    keys.append("WantedBy")
    targets.append(long)
    for i in range(len(keys)):
        var text = "[Install]\n" + keys[i] + "=" + targets[i] + "\nWantedBy=multi-user.target\n"
        var found = _links("mdm.service", text)
        _assert_links(found, "multi-user.target.wants/mdm.service")
    var at_bound = String("a") * 248 + ".target"
    assert_equal(at_bound.byte_length(), 255)
    assert_equal(len(_links("mdm.service", "[Install]\nWantedBy=" + at_bound + "\n")), 1)


# New in the Mojo port. Proves a link is listed once however often its target is named, and the
# links are in the byte order of their names. Catches a duplicate in the set a link is written
# from.
def test_install_links_are_unique_and_in_byte_order() raises:
    _assert_links(
        _links(
            "a.service",
            # Spelled in parts so that no dotted unit name stands alone in one string.
            "[Install]\nWantedBy=b" + ".target b" + ".target\nWantedBy=a" + ".target\nRequiredBy=a" + ".target\n",
        ),
        "a.target.requires/a.service",
        "a.target.wants/a.service",
        "b.target.wants/a.service",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
