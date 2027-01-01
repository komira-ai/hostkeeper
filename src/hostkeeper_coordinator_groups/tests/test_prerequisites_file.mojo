# =============================================================================
# test_prerequisites_file.mojo -- the host prerequisites file: its rules and refusals, its size bound, and its reload.
# =============================================================================
#
# Ports `a_file_of_groups_is_read_as_their_sets`, `a_linux_group_of_the_six_packages_is_read_and_an_unknown_name_still_refused`,
# `a_file_with_no_groups_is_read_and_lists_none`, `a_file_that_breaks_a_rule_is_refused_naming_the_flag_the_group_and_the_place`,
# `text_that_is_not_toml_is_refused`, `any_mode_is_read_and_the_size_is_bounded`, `a_file_that_cannot_be_read_is_refused_without_its_path`,
# `a_handle_without_a_file_has_nothing_to_reload`, `a_changed_file_is_applied_and_an_unchanged_one_is_not` and
# `a_file_that_is_refused_on_reload_keeps_the_sets_in_use` of crates/hostkeeper-coordinator/src/prerequisites_tests.rs.
# Differences: the file's modes 0644 and 0666 are not set (the package has no `chmod`; the file is read whatever its mode, which no
# test of this package varies), and the lines the reload logs are not read (the logger has no capture here), so
# `a_changed_file_is_applied_and_an_unchanged_one_is_not` and `a_file_that_is_refused_on_reload_keeps_the_sets_in_use` assert the
# `Reload` and the sets in use alone. The text of a file that is not TOML is komira's parser's, so the refusal is asserted to start
# with the flag and "not TOML: ".
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.prerequisites import digest as wire_digest

from hostkeeper_coordinator_groups.prerequisites import (
    HostPrerequisites,
    PrerequisitesError,
    Reload,
    Set,
    parse,
    MAX_FILE_BYTES,
)
from hostkeeper_coordinator_groups.testing_prerequisites import EMPTY_DIGEST, XCODE, Scratch, group, listed, names

comptime _FLAG = "--host-prerequisites-file: "
comptime _KNOWN = "crun, fuse3, ipmitool, nftables, uidmap, xcode-command-line-tools, xfsprogs"


def _refusal(text: String) -> String:
    """What `parse` of `text` refuses with, or `ok` when it reads."""
    try:
        _ = parse(text)
    except why:
        return String(why)
    return String("ok")


def _in_group(why: String) -> String:
    return String(_FLAG, "host group mac-build: ", why)


# Proves: a file of two groups, one with the known prerequisite and one with none, is read as the sets of those groups, each digest
# the one the daemon computes (`hostkeeper_wire.prerequisites.digest`); a group the file does not name has no set.
# Catches: a name lost, a digest of another rule than the daemon's.
def test_a_file_of_groups_is_read_as_their_sets() raises:
    var sets = parse(group("mac-build", names(XCODE)) + group("web", List[String]()))
    assert_equal(len(sets), 2)
    assert_true(sets.get("mac-build").value() == Set(names(XCODE)))
    assert_equal(sets.get("mac-build").value().digest, wire_digest(names(XCODE)))
    assert_equal(len(sets.get("web").value().names), 0)
    assert_equal(sets.get("web").value().digest, EMPTY_DIGEST)
    assert_false(Bool(sets.get("other")))


# Proves: a Linux group naming each of the six distribution packages this release knows, in the order of their names, is read as its
# set with the daemon's digest; and a name one letter off one of them (`crun3`), or a package this release does not know
# (`podman`), is still refused, naming the group, the place and the names it knows.
# Catches: a new name the coordinator refuses (its group could never be sent it), or a refusal of unknown names lost with the new
# vocabulary.
def test_a_linux_group_of_the_six_packages_is_read_and_an_unknown_name_still_refused() raises:
    var linux = names("crun", "fuse3", "ipmitool", "nftables", "uidmap", "xfsprogs")
    var sets = parse(group("linux-build", linux))
    assert_true(sets.get("linux-build").value().names == linux)
    assert_equal(sets.get("linux-build").value().digest, wire_digest(linux))
    for i in range(len(linux)):
        var one = parse(group("linux-build", names(linux[i])))
        assert_true(one.get("linux-build").value().names == names(linux[i]))
    for unknown in names("crun3", "podman"):
        assert_equal(
            _refusal(group("linux-build", names("crun", unknown))),
            String(
                _FLAG,
                "host group linux-build: prerequisite 2 is not a prerequisite this release knows (it knows ",
                _KNOWN,
                ")",
            ),
        )


# Proves: a file with no `host-groups` table, an empty one and an empty `[host-groups]` table all name no group: they are read, and
# a handle over them is given a file but lists nothing.
# Catches: an empty file refused, so that an operator who has not chosen a prerequisite yet cannot start the coordinator with the flag.
def test_a_file_with_no_groups_is_read_and_lists_none() raises:
    for text in names("", "# nothing yet\n", "[host-groups]\n"):
        assert_equal(len(parse(text)), 0)
    var dir = Scratch()
    var held = HostPrerequisites.from_file(dir.write("host-prerequisites.toml", ""))
    assert_true(held.is_given())
    assert_false(Bool(held.set_of("mac-build")))
    dir.finish()


# Proves: the file's refusals say, exactly, which rule is broken, name the flag, the group and the name's place, and for a name this
# release does not know the names it knows: a top-level key that is not `host-groups`, `host-groups` that is not a table, a group name
# that is not one, an entry that is not a table, a key of an entry other than `prerequisites`, no `prerequisites`, `prerequisites`
# that is not an array, an element that is not a string, an element that is not a known name, more than 16 names, a name twice.
# Catches: a refusal that gives the reader nothing to find the line by, and a rule of the file that is not checked.
def test_a_file_that_breaks_a_rule_is_refused_naming_the_flag_the_group_and_the_place() raises:
    var x = String(XCODE)
    assert_equal(
        _refusal(String('[tokens]\nname = "', x, '"\n')),
        String(_FLAG, 'the key "tokens" is not known; the file holds only host-groups'),
    )
    assert_equal(
        _refusal('host-groups = ["mac-build"]\n'), String(_FLAG, "host-groups is not a table of host groups")
    )
    assert_equal(
        _refusal(group("Mac-build", names(x))),
        String(
            _FLAG,
            '"Mac-build" is not a host group name (1 to 32 bytes of a-z, 0-9 and -, starting with a letter, not ending with - or holding --)',
        ),
    )
    assert_equal(
        _refusal(String('[host-groups]\nmac-build = ["', x, '"]\n')), _in_group("it is not a table holding prerequisites")
    )
    assert_equal(
        _refusal(String('[host-groups.mac-build]\nprerequisites = []\nkeys = ["', x, '"]\n')),
        _in_group('the key "keys" is not known; it holds only prerequisites'),
    )
    assert_equal(
        _refusal("[host-groups.mac-build]\n"),
        _in_group("prerequisites is missing (write prerequisites = [] for none)"),
    )
    assert_equal(
        _refusal(String('[host-groups.mac-build]\nprerequisites = "', x, '"\n')),
        _in_group("prerequisites is not an array of strings"),
    )
    assert_equal(
        _refusal(String('[host-groups.mac-build]\nprerequisites = ["', x, '", 7]\n')),
        _in_group("prerequisite 2 is not a string"),
    )
    assert_equal(
        _refusal(group("mac-build", names(x, "homebrew"))),
        _in_group(String("prerequisite 2 is not a prerequisite this release knows (it knows ", _KNOWN, ")")),
    )
    assert_equal(
        _refusal(group("mac-build", listed(x, 17))), _in_group("17 prerequisites, more than the 16 a set may hold")
    )
    assert_equal(_refusal(group("mac-build", names(x, x))), _in_group("prerequisite 2 is prerequisite 1 again"))


# Proves: text that is not TOML is refused naming the flag and that it is not TOML.
# Catches: a file of another format read as empty.
def test_text_that_is_not_toml_is_refused() raises:
    var said = _refusal("host-groups.mac-build = [\n")
    assert_true(said.startswith(String(_FLAG, "not TOML: ")))


# Proves: the file is a plain file read whatever its content: one of exactly the largest size, 64 KiB, is read while one byte more
# is refused naming its size; neither message names the path.
# Catches: a size bound off by one.
def test_any_mode_is_read_and_the_size_is_bounded() raises:
    var dir = Scratch()
    var rest = MAX_FILE_BYTES - 1
    var path = dir.write("host-prerequisites.toml", "#" + String("x") * rest)
    _ = HostPrerequisites.from_file(path)
    path = dir.write("host-prerequisites.toml", "#" + String("x") * (rest + 1))
    var said = String()
    try:
        _ = HostPrerequisites.from_file(path)
    except why:
        said = String(why)
    assert_equal(said, String(_FLAG, "65537 bytes, more than the 65536 the file may hold"))
    dir.finish()


# Proves: a path that is a directory is refused as not a regular file, a path that does not exist and a file that is not UTF-8 are
# refused with what reading them said, each naming the flag and never the path.
# Catches: a directory read as a file, and a refusal that leaves out the flag or shows the path.
def test_a_file_that_cannot_be_read_is_refused_without_its_path() raises:
    var dir = Scratch()
    var bytes = List[UInt8]()
    bytes.append(UInt8(0xFF))
    bytes.append(UInt8(0xFE))
    var damaged = dir.write_bytes("bytes.toml", bytes)
    var paths = List[String]()
    paths.append(dir.dir.copy())
    paths.append(dir.path("absent.toml"))
    paths.append(damaged.copy())
    var wanted = List[String]()
    wanted.append(String(_FLAG, "not a regular file"))
    wanted.append(String(_FLAG, "No such file or directory (os error 2)"))
    wanted.append(String(_FLAG, "stream did not contain valid UTF-8"))
    for i in range(len(paths)):
        var said = String()
        try:
            _ = HostPrerequisites.from_file(paths[i])
        except why:
            said = String(why)
        assert_equal(said, wanted[i])
        assert_false(dir.dir in said)
    dir.finish()


# Proves: a handle with no file reloads as unchanged, lists no set for any group, and is not given a file.
# Catches: a reload of a coordinator started without the flag that reads or logs anything.
def test_a_handle_without_a_file_has_nothing_to_reload() raises:
    var held = HostPrerequisites()
    assert_false(held.is_given())
    assert_true(held.reload() == Reload.UNCHANGED)
    assert_false(Bool(held.set_of("mac-build")))


# Proves: a reload of a file that holds the sets in use is unchanged; a file whose sets changed is applied, and the new set is the
# one listed from then on.
# Catches: a change that is not picked up, and a reload that reports a change when there is none.
def test_a_changed_file_is_applied_and_an_unchanged_one_is_not() raises:
    var dir = Scratch()
    var held = HostPrerequisites.from_file(dir.write("host-prerequisites.toml", group("mac-build", List[String]())))
    assert_true(held.reload() == Reload.UNCHANGED)
    _ = dir.write("host-prerequisites.toml", group("mac-build", names(XCODE)) + group("web", List[String]()))
    assert_true(held.reload() == Reload.APPLIED)
    assert_true(held.set_of("mac-build").value().names == names(XCODE))
    assert_true(Bool(held.set_of("web")))
    dir.finish()


# Proves: a file that is refused after a change, a file that is gone and a file that is not TOML each reload as rejected and leave
# the sets in use; the file made right again is applied.
# Catches: a bad edit that takes every host group's prerequisites away.
def test_a_file_that_is_refused_on_reload_keeps_the_sets_in_use() raises:
    var dir = Scratch()
    var held = HostPrerequisites.from_file(dir.write("host-prerequisites.toml", group("mac-build", names(XCODE))))
    var before = held.set_of("mac-build").value().copy()
    _ = dir.write("host-prerequisites.toml", group("mac-build", names(XCODE, XCODE)))
    assert_true(held.reload() == Reload.REJECTED)
    assert_true(held.set_of("mac-build").value() == before)
    _ = dir.write("host-prerequisites.toml", "[host-groups")
    assert_true(held.reload() == Reload.REJECTED)
    dir.delete("host-prerequisites.toml")
    assert_true(held.reload() == Reload.REJECTED)
    assert_true(held.set_of("mac-build").value() == before)
    _ = dir.write("host-prerequisites.toml", group("mac-build", List[String]()))
    assert_true(held.reload() == Reload.APPLIED)
    assert_equal(len(held.set_of("mac-build").value().names), 0)
    dir.finish()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
