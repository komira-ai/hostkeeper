# =============================================================================
# test_archive_repair.mojo -- the start's repair of a dangling unit link: a link in the unit directory into the package
# directory of a service the daemon runs natively, whose target is gone.
# =============================================================================
#
# The port of crates/hostkeeper-placed/tests/archive.rs (the_start_removes_a_dangling_link_into_a_native_services_package_dir,
# a_target_below_a_file_is_gone_and_a_prefix_of_a_name_is_not_the_service, the_start_with_nothing_dangling_reloads_nothing,
# the_repairs_failures_are_errors).
#
# `remove_dangling_unit_links` is a free function of `hostkeeper_placed.archive` taking the placer and the services (a
# `List[String]`, read as a set). The links it removed are given in the order of their names. No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed._sys import mkdir_p, remove_tree, symlink
from hostkeeper_placed.archive import remove_dangling_unit_links
from hostkeeper_placed.error import PlacedError
from hostkeeper_placed.fakes import FakeUnitControl, FaultFs
from hostkeeper_placed.placer import Placer
from hostkeeper_placed.rig import World, expect_list, lines, put, there

comptime PACKAGES = "/var/lib/hostkeeper/packages"
comptime UNIT = "/etc/systemd/system/hostkeeper.service"


def _unit_target(service: String, file: String) -> String:
    return PACKAGES + "/" + service + "/current/units/" + file


def _parent(path: String) -> String:
    return String(path[byte = 0 : path.rfind("/").or_else(-1)])


def _link(world: World, target: String, at: String) raises:
    """Makes a link at the host path `at` whose target is `target`, written as it is."""
    mkdir_p(world.host(_parent(at)))
    symlink(target, world.host(at))


def _file(world: World, at: String, text: String) raises:
    """Writes a regular file at the host path `at`."""
    mkdir_p(world.host(_parent(at)))
    put(world.host(at), text)


def _repair_err(placer: Placer[FaultFs, FakeUnitControl], services: List[String]) -> Optional[PlacedError]:
    try:
        _ = remove_dangling_unit_links(placer, services)
    except e:
        return Optional[PlacedError](e.copy())
    return None


def test_the_start_removes_a_dangling_link_into_a_native_services_package_dir() raises:
    """Proves the start removes a link into a native service's package directory whose target is gone (absolute or written
    relative), reloads, and leaves every other link and file of the unit directory alone: a link whose target resolves, an
    operator's link elsewhere, another service's link, a regular file. Catches a host the move left with a dangling unit
    link staying broken across restarts."""
    var world = World.new(test_tmpdir(), "repair")
    var resolving = "/etc/systemd/system/hello-a.service"
    var operator = "/etc/systemd/system/custom.service"
    var foreign = "/etc/systemd/system/web.service"
    var regular = "/etc/systemd/system/local.service"
    var relative = "/etc/systemd/system/hk-relative.service"
    # A version directory that holds the unit `hello-a.service`, which `current` names.
    _file(world, PACKAGES + "/hostkeeper/0.1.245/units/hello-a.service", "[Service]\n")
    world.set_link("hostkeeper", "current", "0.1.245")
    _link(world, _unit_target("hostkeeper", "hostkeeper.service"), UNIT)
    _link(world, _unit_target("hostkeeper", "hello-a.service"), resolving)
    _link(world, "/opt/units/custom.service", operator)
    _link(world, _unit_target("web", "web.service"), foreign)
    _file(world, regular, "[Service]\n")
    _link(world, "../../../var/lib/hostkeeper/packages/hostkeeper/current/units/gone.service", relative)
    world.log.clear()

    var removed = remove_dangling_unit_links(world.placer(), lines("hostkeeper"))

    expect_list(removed, lines(relative, UNIT))
    assert_false(there(world.host(UNIT)))
    assert_false(there(world.host(relative)))
    for kept in lines(resolving, operator, foreign, regular):
        assert_true(there(world.host(kept)), kept)
    expect_list(world.unit_calls_text(), lines("DaemonReload"))


def test_a_target_below_a_file_is_gone_and_a_prefix_of_a_name_is_not_the_service() raises:
    """Proves a target whose directory is a file is as gone as one whose file is missing, and a service whose name only
    starts another's (`hostkeeper-pxe` for `hostkeeper`) is not that service. Catches a dangling link judged by a part of its
    target."""
    var world = World.new(test_tmpdir(), "repair_edges")
    var below_file = "/etc/systemd/system/a.service"
    var longer_name = "/etc/systemd/system/b.service"
    _file(world, PACKAGES + "/hostkeeper/current", "not a directory")
    _link(world, _unit_target("hostkeeper", "a.service"), below_file)
    _link(world, _unit_target("hostkeeper-pxe", "b.service"), longer_name)

    var removed = remove_dangling_unit_links(world.placer(), lines("hostkeeper"))

    expect_list(removed, lines(below_file))
    assert_true(there(world.host(longer_name)))


def test_the_start_with_nothing_dangling_reloads_nothing() raises:
    """Proves a start that finds nothing dangling removes and reloads nothing, and a unit directory that is not there has no
    links and is no error. Catches a reload with nothing removed, and a missing unit directory read as an error."""
    var world = World.new(test_tmpdir(), "repair_nothing")
    _link(world, _unit_target("web", "web.service"), "/etc/systemd/system/web.service")
    world.log.clear()

    var removed = remove_dangling_unit_links(world.placer(), lines("hostkeeper"))
    expect_list(removed, List[String]())
    assert_equal(len(world.unit_calls_text()), 0)
    assert_equal(len(world.writes_text()), 0)

    remove_tree(world.host("/etc/systemd"))
    expect_list(remove_dangling_unit_links(world.placer(), lines("hostkeeper")), List[String]())


def test_the_repairs_failures_are_errors() raises:
    """Proves a removal that fails, a reload that fails, a target that cannot be inspected and a unit directory that is a
    file are each an error naming what failed (`remove`, the units' error, `inspect` with the target, `list`). Catches the
    repair's failures passed over."""
    var world = World.new(test_tmpdir(), "repair_fails")
    var target = _unit_target("hostkeeper", "hostkeeper.service")
    _link(world, target, UNIT)

    var fs = world.failing_at(1)
    var removal = _repair_err(world.placer_on(fs), lines("hostkeeper"))
    assert_true(Bool(removal))
    assert_equal(removal.value().kind, PlacedError.IO)
    assert_equal(removal.value().op, "remove")
    assert_true(there(world.host(UNIT)))

    var units = FakeUnitControl.new(world.log)
    units.fail_reload()
    var reload = _repair_err(Placer.new(world.roots, world.fs, units), lines("hostkeeper"))
    assert_true(Bool(reload))
    assert_equal(reload.value().kind, PlacedError.UNITS)
    assert_false(there(world.host(UNIT)))

    # The fourth read is the inspection of the link's target, after the list, the inspection of the link and its read.
    _link(world, target, UNIT)
    var reads = FaultFs.new(world.root(), world.log).failing_read(4, True)
    var inspect = _repair_err(world.placer_on(reads), lines("hostkeeper"))
    assert_true(Bool(inspect))
    assert_equal(inspect.value().kind, PlacedError.IO)
    assert_equal(inspect.value().op, "inspect")
    assert_equal(inspect.value().path, target)
    assert_true(there(world.host(UNIT)))

    remove_tree(world.host("/etc/systemd/system"))
    _file(world, "/etc/systemd/system", "not a directory")
    var listing = _repair_err(world.placer(), lines("hostkeeper"))
    assert_true(Bool(listing))
    assert_equal(listing.value().kind, PlacedError.IO)
    assert_equal(listing.value().op, "list")


def test_a_service_given_twice_or_unknown_changes_nothing() raises:
    """Proves the services are a set: a name given twice removes a link once, and a service that is not given is not
    repaired. Catches a link removed twice (an error on the second removal) or a service repaired that was not asked."""
    var world = World.new(test_tmpdir(), "repair_set")
    var mine = "/etc/systemd/system/mine.service"
    var yours = "/etc/systemd/system/yours.service"
    _link(world, _unit_target("hostkeeper", "mine.service"), mine)
    _link(world, _unit_target("other", "yours.service"), yours)

    var removed = remove_dangling_unit_links(world.placer(), lines("hostkeeper", "hostkeeper"))

    expect_list(removed, lines(mine))
    assert_true(there(world.host(yours)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
