# =============================================================================
# test_switch.mojo -- the switch of `current` and `previous`: `previous` first and `current` second, each a link made under
# a temporary name and renamed into place; a repeat after a crash writes only what is missing; anything at either link but
# a link to a version beside it is a path conflict and is left as it is.
# =============================================================================
#
# The port of crates/hostkeeper-placed/tests/switch.rs (a_switch_sets_previous_to_the_old_current_and_current_to_the_new,
# a_switch_repeated_after_a_crash_between_the_links_writes_only_what_is_missing,
# a_current_or_previous_that_is_not_a_link_is_a_path_conflict,
# a_current_or_previous_that_names_more_than_a_version_is_a_path_conflict, a_link_that_cannot_be_read_is_an_io_error,
# a_failed_write_of_a_switch_names_its_step_and_path, a_temporary_link_a_crash_left_is_replaced,
# temporary_names_stay_short_for_long_service_names, a_service_with_a_200_byte_name_switches_current) and of
# crates/hostkeeper-placed/tests/errors.rs (an_injected_read_failure_reaches_the_caller_as_an_io_error).
#
# `switch_current` takes the `ServiceName` and `Version` of `hostkeeper_config.names`. A placer is `Placer[F, U]` over a
# filesystem and a unit control; the rig's world gives `Placer[FaultFs, FakeUnitControl]`. No fixture file is read.
# =============================================================================

from hostkeeper_config.names import ServiceName, Version
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed._sys import list_names, mkdir_p, remove_tree, symlink, unlink
from hostkeeper_placed.error import Owner, PlacedError
from hostkeeper_placed.fakes import FakeUnitControl, FaultFs
from hostkeeper_placed.placer import MAX_SPELLED_OWNER, Placer, is_temporary, temporary_name
from hostkeeper_placed.rig import World, expect_list, fifo, lines, put

comptime PACKAGES = "/var/lib/hostkeeper/packages"


def _switch(placer: Placer[FaultFs, FakeUnitControl], service: String, to: String) raises -> Bool:
    return placer.switch_current(ServiceName.parse(service), Version.parse(to))


def _switch_err(placer: Placer[FaultFs, FakeUnitControl], service: String, to: String) raises -> Optional[PlacedError]:
    var name = ServiceName.parse(service)
    var version = Version.parse(to)
    try:
        _ = placer.switch_current(name, version)
    except e:
        return Optional[PlacedError](e.copy())
    return None


def _current_err(placer: Placer[FaultFs, FakeUnitControl], service: String) -> Optional[PlacedError]:
    try:
        _ = placer.current(service)
    except e:
        return Optional[PlacedError](e.copy())
    return None


def _previous_err(placer: Placer[FaultFs, FakeUnitControl], service: String) -> Optional[PlacedError]:
    try:
        _ = placer.previous(service)
    except e:
        return Optional[PlacedError](e.copy())
    return None


def _versions(world: World, name: String, versions: List[String]) raises:
    """Makes the directories of `versions` of `name` under the package directory."""
    for version in versions:
        mkdir_p(world.host(PACKAGES + "/" + name + "/" + version))


def _link(world: World, name: String, which: String) -> String:
    """The target of the link `which` of `name`, `-` when it is not a link."""
    var found = world.read_link(PACKAGES + "/" + name + "/" + which)
    if found:
        return found.value().copy()
    return String("-")


def _is_conflict(failed: Optional[PlacedError], path: String, owner: Owner) -> Bool:
    """Whether `failed` is a path conflict at `path` held by `owner`."""
    return (
        Bool(failed)
        and failed.value().kind == PlacedError.PATH_CONFLICT
        and failed.value().path == path
        and failed.value().owner == owner
    )


def _index(items: List[String], text: String) -> Int:
    """The place of `text` in `items`, -1 when it is not there."""
    for i in range(len(items)):
        if items[i] == text:
            return i
    return -1


def _repeat(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def test_a_switch_sets_previous_to_the_old_current_and_current_to_the_new() raises:
    """Proves the first switch makes `current` alone, the second makes `previous` the old `current` and `current` the new,
    each by a link renamed into place and `previous` first, and a repeat of either writes nothing. Catches a first switch
    that writes `previous` for a release that never ran, a later one that sets `previous` to anything but the version
    `current` named, and a repeat that writes again."""
    var world = World.new(test_tmpdir(), "switch_two")
    _versions(world, "tierstore", lines("1.4.2", "1.5.0"))
    var placer = world.placer()
    assert_false(Bool(placer.current("tierstore")))
    assert_false(Bool(placer.previous("tierstore")))

    assert_true(_switch(placer, "tierstore", "1.4.2"))
    assert_equal(_link(world, "tierstore", "current"), "1.4.2")
    assert_equal(_link(world, "tierstore", "previous"), "-")

    world.log.clear()
    assert_true(_switch(placer, "tierstore", "1.5.0"))
    assert_equal(_link(world, "tierstore", "previous"), "1.4.2")
    assert_equal(_link(world, "tierstore", "current"), "1.5.0")
    var tmp = PACKAGES + "/tierstore/.hk~tierstore~tmp"
    var dir = PACKAGES + "/tierstore"
    var writes = world.writes_text()
    var previous = _index(writes, 'Rename { from: "' + tmp + '", to: "' + dir + '/previous" }')
    var current = _index(writes, 'Rename { from: "' + tmp + '", to: "' + dir + '/current" }')
    assert_true(previous >= 0 and current >= 0 and previous < current, " | ".join(writes))
    assert_equal(placer.current("tierstore").value(), "1.5.0")
    assert_equal(placer.previous("tierstore").value(), "1.4.2")

    world.log.clear()
    assert_false(_switch(placer, "tierstore", "1.5.0"))
    assert_equal(len(world.writes_text()), 0)


def test_a_switch_repeated_after_a_crash_between_the_links_writes_only_what_is_missing() raises:
    """Proves a switch whose `current` write fails has made `previous`, the repeat on a healthy disk writes `current` alone
    (one rename), and a switch back to the version `previous` names sets `previous` to the one it leaves. Catches a repeat
    after a crash between the two links that rewrites a link already right."""
    var world = World.new(test_tmpdir(), "switch_crash")
    _versions(world, "a", lines("1.0.0", "2.0.0"))
    world.set_link("a", "current", "1.0.0")
    # Each link is three writes: the temporary link, the rename, the fsync of the directory.
    var failing = world.failing_at(4)
    var crashed = _switch_err(world.placer_on(failing), "a", "2.0.0")
    assert_true(Bool(crashed))
    assert_equal(crashed.value().kind, PlacedError.IO)
    assert_equal(crashed.value().op, "link")
    assert_equal(_link(world, "a", "previous"), "1.0.0")
    assert_equal(_link(world, "a", "current"), "1.0.0")

    world.log.clear()
    assert_true(_switch(world.placer(), "a", "2.0.0"))
    assert_equal(_link(world, "a", "current"), "2.0.0")
    assert_equal(_link(world, "a", "previous"), "1.0.0")
    var renames = 0
    for write in world.writes_text():
        if write.startswith("Rename"):
            renames += 1
    assert_equal(renames, 1, "previous was already right")

    assert_true(_switch(world.placer(), "a", "1.0.0"))
    assert_equal(_link(world, "a", "current"), "1.0.0")
    assert_equal(_link(world, "a", "previous"), "2.0.0")


def test_a_current_or_previous_that_is_not_a_link_is_a_path_conflict() raises:
    """Proves a regular file at `current`, a directory at `previous` and a pipe at `previous` are path conflicts naming the
    path and what holds it, and `switch_current` surfaces the first without writing. Catches `current` and `previous` read as
    versions when something else is there."""
    var world = World.new(test_tmpdir(), "switch_not_a_link")
    _versions(world, "tierstore", lines("1.5.0"))
    var placer = world.placer()
    var current = PACKAGES + "/tierstore/current"
    var previous = PACKAGES + "/tierstore/previous"

    put(world.host(current), "a file\n")
    assert_true(_is_conflict(_current_err(placer, "tierstore"), current, Owner.file()))
    world.log.clear()
    assert_true(_is_conflict(_switch_err(placer, "tierstore", "1.5.0"), current, Owner.file()))
    assert_equal(len(world.writes_text()), 0)

    unlink(world.host(current))
    world.set_link("tierstore", "current", "1.5.0")
    mkdir_p(world.host(previous))
    assert_true(_is_conflict(_previous_err(placer, "tierstore"), previous, Owner.directory()))


    remove_tree(world.host(previous))
    fifo(world.host(previous))
    assert_true(_is_conflict(_previous_err(placer, "tierstore"), previous, Owner.other()))


def test_a_current_or_previous_that_names_more_than_a_version_is_a_path_conflict() raises:
    """Proves a link whose target is outside the service directory, an absolute path to a local version directory, or a path
    inside a version is a path conflict of `Owner.link(target)` from `current`, `previous` and `switch_current`, which write
    nothing and keep the link. Catches `current` or `previous` taken as a version when its link names something else."""
    var current = PACKAGES + "/tierstore/current"
    var previous = PACKAGES + "/tierstore/previous"
    var names = lines("outside", "absolute", "inside")
    var targets = lines("../other/1.5.0", PACKAGES + "/tierstore/1.5.0", "1.5.0/bin")
    for i in range(3):
        var world = World.new(test_tmpdir(), "switch_link_target_" + names[i])
        _versions(world, "tierstore", lines("1.5.0"))
        world.set_link("tierstore", "current", targets[i])
        var placer = world.placer()
        world.log.clear()
        assert_true(_is_conflict(_current_err(placer, "tierstore"), current, Owner.link(targets[i])), names[i])
        assert_true(_is_conflict(_switch_err(placer, "tierstore", "1.5.0"), current, Owner.link(targets[i])), names[i])
        assert_equal(len(world.writes_text()), 0, names[i])
        assert_equal(world.read_link(current).value(), targets[i])
        assert_false(Bool(world.read_link(previous)))

    var world = World.new(test_tmpdir(), "switch_link_target_previous")
    _versions(world, "tierstore", lines("1.4.2"))
    world.set_link("tierstore", "current", "1.4.2")
    world.set_link("tierstore", "previous", "../other/1.4.2")
    var placer = world.placer()
    world.log.clear()
    assert_true(_is_conflict(_previous_err(placer, "tierstore"), previous, Owner.link("../other/1.4.2")))
    assert_true(_is_conflict(_switch_err(placer, "tierstore", "1.5.0"), previous, Owner.link("../other/1.4.2")))
    assert_equal(len(world.writes_text()), 0)


def test_a_link_that_cannot_be_read_is_an_io_error() raises:
    """Proves a failing `kind` of `current` is an Io error of `inspect` and a failing `read_link` one of `read the link`,
    each naming the link. Catches a read that fails reported as a link that is not there."""
    var world = World.new(test_tmpdir(), "switch_read")
    _versions(world, "a", lines("1.0.0"))
    world.set_link("a", "current", "1.0.0")
    var current = PACKAGES + "/a/current"
    var ops = lines("inspect", "read the link")
    for i in range(2):
        var flaky = FaultFs.new(world.root(), world.log).failing_read(UInt64(i + 1), False)
        var failed = _current_err(world.placer_on(flaky), "a")
        assert_true(Bool(failed))
        assert_equal(failed.value().kind, PlacedError.IO)
        assert_equal(failed.value().op, ops[i])
        assert_equal(failed.value().path, current)


def test_a_failed_write_of_a_switch_names_its_step_and_path() raises:
    """Proves the temporary link, the rename and the fsync of the directory each name their own step and path when they
    fail. Catches a write of a switch that names the wrong step or path."""
    var dir = PACKAGES + "/a"
    var tmp = dir + "/.hk~a~tmp"
    var ops = lines("link", "rename", "fsync")
    var paths = lines(tmp, tmp, dir)
    for i in range(3):
        var world = World.new(test_tmpdir(), "switch_step_" + String(i + 1))
        _versions(world, "a", lines("1.0.0"))
        var failing = world.failing_at(UInt64(i + 1))
        var failed = _switch_err(world.placer_on(failing), "a", "1.0.0")
        assert_true(Bool(failed))
        assert_equal(failed.value().kind, PlacedError.IO)
        assert_equal(failed.value().op, ops[i], "write " + String(i + 1))
        assert_equal(failed.value().path, paths[i], "write " + String(i + 1))


def test_a_temporary_link_a_crash_left_is_replaced() raises:
    """Proves a leftover at the temporary name is removed and the switch makes its links, leaving no temporary name behind,
    and a leftover that cannot be removed is the switch's error naming it. Catches a temporary link a crash left that blocks
    the next switch."""
    var world = World.new(test_tmpdir(), "switch_leftover")
    _versions(world, "a", lines("1.0.0"))
    symlink("0.9.0", world.host(PACKAGES + "/a/.hk~a~tmp"))
    assert_true(_switch(world.placer(), "a", "1.0.0"))
    assert_equal(_link(world, "a", "current"), "1.0.0")
    for name in list_names(world.host(PACKAGES + "/a")):
        assert_false(is_temporary(name), name)

    # A leftover that cannot be removed is the switch's error: the removal names it.
    var stuck = World.new(test_tmpdir(), "switch_leftover_stuck")
    _versions(stuck, "a", lines("1.0.0"))
    symlink("0.9.0", stuck.host(PACKAGES + "/a/.hk~a~tmp"))
    var failing = stuck.failing_at(1)
    var failed = _switch_err(stuck.placer_on(failing), "a", "1.0.0")
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.IO)
    assert_equal(failed.value().op, "remove")
    assert_equal(failed.value().path, PACKAGES + "/a/.hk~a~tmp")


def test_temporary_names_stay_short_for_long_service_names() raises:
    """Proves an owner of up to 64 bytes is spelled out in its temporary name and a longer one is named by a hash of 16
    hexadecimal digits (the FNV-1a hash of its bytes), every form is a temporary name, the same owner gets the same name and
    different owners different ones. Catches a temporary name that grows with the service name past a path component's 255
    bytes, or two long names sharing one temporary name."""
    assert_equal(temporary_name("tierstore"), ".hk~tierstore~tmp")
    assert_equal(MAX_SPELLED_OWNER, 64)
    var spelled = _repeat("s", MAX_SPELLED_OWNER)
    assert_equal(temporary_name(spelled), ".hk~" + spelled + "~tmp")
    var long = _repeat("s", MAX_SPELLED_OWNER + 1)
    var longest = _repeat("s", 255)
    var other = _repeat("s", 254) + "t"
    for owner in lines(long, longest, other):
        var name = temporary_name(owner)
        assert_equal(name.byte_length(), ".hk~#~tmp".byte_length() + 16, name)
        assert_true(name.startswith(".hk~#") and is_temporary(name), name)
        assert_equal(temporary_name(owner), name, "the same owner, the same name")
    assert_true(temporary_name(longest) != temporary_name(other))
    assert_true(temporary_name(long) != temporary_name(longest))
    assert_false(is_temporary("current"))
    assert_false(is_temporary(".hk~a"))
    assert_false(is_temporary("a~tmp"))
    assert_true(is_temporary(".hk~a~tmp"))


def test_the_hashed_temporary_name_is_the_fnv_1a_hash_of_the_owner() raises:
    """Proves the name of a long owner is `.hk~#<hash>~tmp` with the 64-bit FNV-1a hash (offset 0xcbf29ce484222325, prime
    0x100000001b3) of the owner's bytes written as 16 lowercase hexadecimal digits, so that two builds name the same link.
    Catches another hash, or a hash written in capitals or without its zeros."""
    var owner = _repeat("a", 65)
    var hash = UInt64(0xCBF29CE484222325)
    for _ in range(65):
        hash = (hash ^ UInt64(97)) * UInt64(0x100000001B3)
    var digits = String("0123456789abcdef")
    var text = String()
    for shift in range(15, -1, -1):
        var digit = Int((hash >> UInt64(shift * 4)) & UInt64(15))
        text += String(digits[byte=digit : digit + 1])
    assert_equal(temporary_name(owner), ".hk~#" + text + "~tmp")


def test_a_service_with_a_200_byte_name_switches_current() raises:
    """Proves `current` of a 200-byte service switches, `previous` first. Catches a switch that fails for a long service name
    because its temporary link name is too long for the file system."""
    var world = World.new(test_tmpdir(), "switch_long_service")
    var name = _repeat("s", 200)
    _versions(world, name, lines("1.0.0", "2.0.0"))
    world.set_link(name, "current", "1.0.0")
    assert_true(_switch(world.placer(), name, "2.0.0"))
    assert_equal(_link(world, name, "current"), "2.0.0")
    assert_equal(_link(world, name, "previous"), "1.0.0")


def test_an_injected_read_failure_reaches_the_caller_as_an_io_error() raises:
    """Proves a first read that fails turns `Placer.current` into an Io error naming the link, and a once-failing fault lets
    the next call succeed with none. Catches a failing read that is not an error of the placer's own read."""
    var world = World.new(test_tmpdir(), "switch_read_placer")
    var failing = FaultFs.new(world.root(), world.log).failing_read(1, False)
    var placer = world.placer_on(failing)
    var failed = _current_err(placer, "tierstore")
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.IO)
    assert_equal(failed.value().path, PACKAGES + "/tierstore/current")
    assert_false(Bool(placer.current("tierstore")), "the next read passes")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
