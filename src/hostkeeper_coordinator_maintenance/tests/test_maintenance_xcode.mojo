# =============================================================================
# test_maintenance_xcode.mojo -- whether `xcode` is due on a Mac, and what the plan of a Mac carries (maintenance_xcode.mojo).
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/maintenance_xcode_tests.rs that need only the plan and the fleet's kept
# reports: the_plan_keeps_the_newest_and_removes_only_older_own_directories, a_plan_of_no_kept_release_is_empty, and the due item and the
# order of the tests that drive the service: a_mac_lacking_a_release_is_due_only_once_the_store_holds_it,
# a_group_keeping_no_xcode_and_a_linux_host_are_never_due_one, a_default_xcode_select_does_not_name_is_due (each at `due_of`),
# an_xcode_item_past_the_listed_bound_is_counted_left_out (at `add_due`), and the_store_keeps_each_release_a_mac_reports_installed
# (the installed set the kept reports make, then the prune over it).
# Not ported here (they need `Hosts.Get`, `Alerts.List`, `Maintenance.Schedule` or the heartbeat): the service halves of the due tests
# (what `Hosts.Get` shows, which is step H11's; the alert `updates_due`, in the alerts package's test_alerts_updates.mojo; the
# `nothing_due` refusal, in test_maintenance_schedule_refusals.mojo; the turn `Schedule` stores, in test_maintenance_schedule.mojo); the
# order tests are test_decide_maintenance_order.mojo.
# New: a_default_names_a_version_the_kept_releases_have_or_none, check_order_is_the_one_entry_alone,
# the_due_item_is_only_of_a_mac_whose_report_is_kept, a_report_lists_no_more_than_the_bound_and_counts_the_rest_at_most_to_the_top.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import DueItem, InstalledXcode, MaintenanceKind, MaintenanceReport

from hostkeeper_wire import Platform

from hostkeeper_decide.fleet import id_of
from hostkeeper_decide.host import Node

from hostkeeper_coordinator_store.policy_maintenance import Maintenance, XcodeDefault

from hostkeeper_coordinator_xcode.testing_service import Farm, pruned_reason
from hostkeeper_coordinator_xcode.testing_store import archive
from hostkeeper_coordinator_xcode.xcode_keep import prune_xcode_store
from hostkeeper_coordinator_xcode.xcode_store import Archive

from hostkeeper_daemon_maintenance.collect_proto import new_due, new_report

from hostkeeper_coordinator_maintenance.maintenance import Kept
from hostkeeper_coordinator_maintenance.maintenance_xcode import (
    add_due,
    check_order,
    due_of,
    entry_of,
    plan,
    xcodes_installed,
)
from hostkeeper_coordinator_maintenance.testing_decide import Basis, mac_report


def _installed(version: String, build: String, selected: Bool, foreign: Bool) -> InstalledXcode:
    """An Xcode a Mac reports installed: in its own directory, `Xcode-<version>.app`, or, when `foreign`, in `Xcode.app`."""
    var path = "/Applications/Xcode-" + version + ".app"
    if foreign:
        path = "/Applications/Xcode.app"
    return InstalledXcode(version, build, path, selected, foreign)


def _keeping(keep: UInt32, var default: XcodeDefault = XcodeDefault()) -> Maintenance:
    """The maintenance table of a group keeping `keep` Xcodes with the default `default`."""
    var out = Maintenance()
    out.xcode_keep = keep
    out.xcode_default = default^
    return out^


def _due_text(item: Optional[DueItem]) -> String:
    """The due item as `<from>><to> <label>`, or `none`."""
    if not item:
        return String("none")
    var value = item.value().copy()
    return value.from_ + ">" + value.to + " " + value.label


def _versions(archives: List[Archive]) -> String:
    var out = String()
    for i in range(len(archives)):
        out += String(archives[i].id.version) + " "
    return out^


def _five() raises -> List[Archive]:
    var out = List[Archive]()
    out.append(archive("26.4", "26E50", "a"))
    out.append(archive("27.2", "27B52", "b"))
    out.append(archive("25.0", "25A00", "c"))
    out.append(archive("27.1", "27A10", "d"))
    out.append(archive("26.0", "26A00", "e"))
    return out^


# Proves: of five releases held, a group keeping two keeps the two newest (whatever order the store lists them in); a Mac with the
# newest installed but the second missing is due to the second; a kept release installed only in a foreign directory, or in its own
# directory with another build, is not installed (so due), and neither is removed; installed versions older than every kept release go,
# oldest first, each once. Catches: a keep that takes the oldest archives or the store's listing order; a foreign Xcode counted as
# the release (the daemon installs its own beside it); a removal of a kept version because its build differs.
def test_the_plan_keeps_the_newest_and_removes_only_older_own_directories() raises:
    var archives = _five()
    var table = _keeping(2)

    var first = List[InstalledXcode]()
    first.append(_installed("27.2", "27B52", True, False))
    var missing_second = plan(table, archives, first)
    assert_equal(_versions(missing_second.kept), "27.2 27.1 ")
    assert_equal(missing_second.kept[0].sha256, archives[1].sha256)
    assert_equal(missing_second.kept[1].sha256, archives[3].sha256)
    assert_equal(missing_second.default.value().sha256, archives[1].sha256)
    assert_equal(_due_text(missing_second.due), "27.2>27.1 27A10")

    var second = List[InstalledXcode]()
    second.append(_installed("27.2", "27B52", True, True))
    second.append(_installed("27.1", "27A11", False, False))
    second.append(_installed("26.4", "26E50", False, False))
    second.append(_installed("25.0", "25A00", False, False))
    second.append(_installed("26.4", "26E50", False, False))
    second.append(_installed("26.0", "26A00", False, True))
    var foreign = plan(table, archives, second)
    assert_equal(_due_text(foreign.due), "27.2>27.2 27B52")
    assert_equal(len(foreign.remove), 2)
    assert_equal(foreign.remove[0], "25.0")
    assert_equal(foreign.remove[1], "26.4")
    assert_equal(foreign.due.value().kind.value, MaintenanceKind.MAINTENANCE_KIND_XCODE)
    assert_false(foreign.due.value().needs_reboot)
    assert_false(foreign.due.value().security)


# Proves: a group keeping more releases than the store holds keeps every one held; a group keeping none, or a store holding none,
# plans nothing (no entry, no removal, no default, nothing due), so its order carries no Xcode. Catches: a plan of a group that
# leaves Xcode alone that still removes or switches an Xcode.
def test_a_plan_of_no_kept_release_is_empty() raises:
    var archives = List[Archive]()
    archives.append(archive("27.1", "27A10", "a"))
    archives.append(archive("27.2", "27B52", "b"))
    var old = List[InstalledXcode]()
    old.append(_installed("20.0", "20A00", True, False))
    var all = plan(_keeping(4), archives, old)
    assert_equal(_versions(all.kept), "27.2 27.1 ")
    assert_equal(len(all.remove), 1)
    assert_equal(all.remove[0], "20.0")

    assert_true(plan(_keeping(0), archives, old).is_empty())
    assert_true(plan(_keeping(2), List[Archive](), old).is_empty())
    assert_false(Bool(plan(_keeping(2), List[Archive](), old).order()))
    assert_false(all.is_empty())


# Proves: two archives of one release (one version and build) are kept in the order of their digests. Catches: a keep whose choice
# between two builds of the same release depends on the order the store lists them in.
def test_archives_of_one_release_are_kept_by_digest() raises:
    var archives = List[Archive]()
    archives.append(archive("27.2", "27B52", "b"))
    archives.append(archive("27.2", "27B52", "a"))
    var kept = plan(_keeping(2), archives, List[InstalledXcode]()).kept.copy()
    assert_equal(kept[0].sha256, "a" * 64)
    assert_equal(kept[1].sha256, "b" * 64)


# Proves: the order of a plan carries the entries of the kept releases newest first (version, build, size and SHA-256), the versions
# to remove and the default; a default that names a version a kept release has is that release, and one no kept release has
# leaves `xcode-select` alone. Catches: an order that names every archive, or a default the store does not keep, which no run
# could satisfy.
def test_a_default_names_a_version_the_kept_releases_have_or_none() raises:
    var archives = List[Archive]()
    archives.append(archive("27.1", "27A10", "a"))
    archives.append(archive("27.2", "27B52", "b"))
    var named = plan(_keeping(2, XcodeDefault.of_version_text("27.1")), archives, List[InstalledXcode]())
    assert_equal(named.default.value().sha256, archives[0].sha256)
    var order = named.order().value().copy()
    assert_equal(len(order.entries), 2)
    assert_equal(order.entries[0].sha256, archives[1].sha256)
    assert_equal(order.entries[0].size, 5)
    assert_equal(order.entries[1].version, "27.1")
    assert_equal(order.default.value(), "27.1")

    var none = plan(_keeping(1, XcodeDefault.of_version_text("27.0")), archives, List[InstalledXcode]())
    assert_false(Bool(none.default))
    assert_false(Bool(none.order().value().default))


# Proves: the order of a check is the one archive's entry alone, with nothing to remove and no default. Catches: a check that asks
# the daemon to remove or select an Xcode.
def test_check_order_is_the_one_entry_alone() raises:
    var held = archive("27.2", "27B52", "b")
    var order = check_order(held)
    assert_equal(len(order.entries), 1)
    assert_equal(order.entries[0].version, "27.2")
    assert_equal(order.entries[0].build, "27B52")
    assert_equal(order.entries[0].sha256, held.sha256)
    assert_equal(len(order.remove), 0)
    assert_false(Bool(order.default))
    assert_equal(entry_of(held).size, held.size)


def _mac_beat(xcodes: List[InstalledXcode]) -> MaintenanceReport:
    return mac_report(xcodes)


def _due_on(platform: Platform, xcodes: List[InstalledXcode], table: Maintenance, archives: List[Archive]) raises -> String:
    """The item due on a host of `platform` reporting `xcodes`."""
    var b = Basis()
    b.hear("m1", _mac_beat(xcodes), platform=platform)
    var id = b.fleet.node_ids()[0].copy()
    return _due_text(due_of(b.fleet.node(id).value(), b.kept.get(id), table, archives))


# Proves: a Mac of a group keeping one Xcode that runs 27.1, which the store holds, has nothing of Xcode due; once the store holds
# 27.2 the Mac is due from 27.1 to 27.2 (its build the label); a newer release the Mac lacks makes nothing due until the store holds
# it. Catches: a coordinator that leaves `xcode` to the daemon's report, which never lists one, so no Mac is ever offered a new Xcode;
# or one that reads the release list rather than the store.
def test_a_mac_lacking_a_release_is_due_only_once_the_store_holds_it() raises:
    var archives = List[Archive]()
    archives.append(archive("27.1", "27A10", "a"))
    var running = List[InstalledXcode]()
    running.append(_installed("27.1", "27A10", True, False))
    assert_equal(_due_on(Platform.DARWIN_ARM64, running, _keeping(1), archives), "none")
    archives.append(archive("27.2", "27B52", "b"))
    assert_equal(_due_on(Platform.DARWIN_ARM64, running, _keeping(1), archives), "27.1>27.2 27B52")


# Proves: in a group whose `xcode_keep` is 0 a Mac with no Xcode at all is never due one, whatever the store holds; a Linux host of a
# group that keeps Xcode, reporting none, is never due one either; nor is a Mac whose report the coordinator keeps none of. Catches:
# a due check that reads the store without the group's `xcode_keep`, which would offer Xcode to every Mac of a group that leaves Xcode
# alone, one that does not ask the platform, or one that reads a Mac it has no report of.
def test_a_group_keeping_no_xcode_and_a_linux_host_are_never_due_one() raises:
    var archives = List[Archive]()
    archives.append(archive("27.2", "27B52", "b"))
    assert_equal(_due_on(Platform.DARWIN_ARM64, List[InstalledXcode](), _keeping(0), archives), "none")
    assert_equal(_due_on(Platform.LINUX_X86_64, List[InstalledXcode](), _keeping(1), archives), "none")
    assert_equal(_due_on(Platform.DARWIN_ARM64, List[InstalledXcode](), _keeping(1), archives), ">27.2 27B52")


# Proves: a Mac heard with no report kept is due nothing, though its group keeps Xcode and the store holds the release.
# Catches: a due check that treats a missing report as a Mac that reports no Xcode.
def test_the_due_item_is_only_of_a_mac_whose_report_is_kept() raises:
    var archives = List[Archive]()
    archives.append(archive("27.2", "27B52", "b"))
    var node = Node("storage", Platform.DARWIN_ARM64, 0)
    assert_equal(_due_text(due_of(node, Optional[Kept](), _keeping(1), archives)), "none")


# Proves: a Mac that holds both kept releases and selects the newest is not due; the group's `xcode_default` moved to 27.1 makes it
# due from 27.2 to 27.1; the Mac reporting 27.1 selected is not due again; and `latest` once more makes it due back to 27.2. A
# default no kept release has (27.0, with one release kept) leaves `xcode-select` alone: nothing due. Catches: a due check that looks
# only for missing releases, so a moved default is never applied, or one that orders a default the store does not keep, which no run
# could satisfy.
def test_a_default_xcode_select_does_not_name_is_due() raises:
    var archives = List[Archive]()
    archives.append(archive("27.1", "27A10", "a"))
    archives.append(archive("27.2", "27B52", "b"))
    var on_27_2 = List[InstalledXcode]()
    on_27_2.append(_installed("27.1", "27A10", False, False))
    on_27_2.append(_installed("27.2", "27B52", True, False))
    var on_27_1 = List[InstalledXcode]()
    on_27_1.append(_installed("27.1", "27A10", True, False))
    on_27_1.append(_installed("27.2", "27B52", False, False))
    var mac = Platform.DARWIN_ARM64

    assert_equal(_due_on(mac, on_27_2, _keeping(2), archives), "none")
    assert_equal(_due_on(mac, on_27_2, _keeping(2, XcodeDefault.of_version_text("27.1")), archives), "27.2>27.1 27A10")
    assert_equal(_due_on(mac, on_27_1, _keeping(2, XcodeDefault.of_version_text("27.1")), archives), "none")
    assert_equal(_due_on(mac, on_27_1, _keeping(2), archives), "27.1>27.2 27B52")
    assert_equal(_due_on(mac, on_27_2, _keeping(1, XcodeDefault.of_version_text("27.0")), archives), "none")


# Proves: a Mac whose report already lists the 12 items a report holds is shown its Xcode item as one more left out, the 12 listed
# unchanged; a report that lists fewer takes the item into its list; a count at the top stays there. Catches: a shown report that
# breaks the bound of 12 listed items its readers rely on, or a count that wraps.
def test_a_report_lists_no_more_than_the_bound_and_counts_the_rest_at_most_to_the_top() raises:
    var report = new_report()
    var due = new_due(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_XCODE), "27.1", "27.2", False, "27B52", False)
    add_due(report, due.copy())
    assert_equal(len(report.due), 1)
    assert_equal(report.due_left_out, 0)
    for n in range(11):
        add_due(report, new_due(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS), "", "", False, "item-" + String(n), False))
    assert_equal(len(report.due), 12)
    add_due(report, due.copy())
    assert_equal(len(report.due), 12)
    assert_equal(report.due_left_out, 1)
    assert_equal(report.due[0].to, "27.2")
    assert_equal(report.due[11].label, "item-10")
    report.due_left_out = UInt32.max
    add_due(report, due^)
    assert_equal(report.due_left_out, UInt32.max)


# Proves: the releases the hosts report installed are the ids of every kept report of the fleet, each by version and build, in its
# own directory or not, sorted, each once, and an Xcode whose version is not a version number names no release; a host with a node
# and no kept report adds none. The store keeps each of them when it prunes: with one Xcode kept by the group and the store holding
# 27.1, 27.2 and 27.3, a Mac that reports 27.1 installed has the prune leave exactly 27.3 and 27.1 and audit the removal of 27.2 alone,
# and a Mac that reports 27.2 in `Xcode.app` keeps it too. Catches: a coordinator whose installed set stays empty though its Macs
# report their Xcodes, so the prune removes from the store the release a Mac is running once it falls out of the newest `xcode_keep`.
def test_the_store_keeps_each_release_a_mac_reports_installed() raises:
    var farm = Farm()
    var oldest = farm.add("27.1", "27A10")
    var middle = farm.add("27.2", "27B52")
    var newest = farm.add("27.3", "27C30")
    farm.group_keeping("alpha", 1)
    var b = Basis()
    b.fleet.note_node(id_of("m0"), Node("storage", Platform.DARWIN_ARM64, 0))
    var one = List[InstalledXcode]()
    one.append(_installed("27.1", "27A10", True, False))
    b.hear("m1", _mac_beat(one), platform=Platform.DARWIN_ARM64)
    var installed = xcodes_installed(b.fleet, b.kept)
    assert_equal(len(installed), 1)
    assert_equal(String(installed[0].version), "27.1")
    assert_equal(installed[0].build, "27A10")
    var gone = prune_xcode_store(farm.world.rig.c.core, farm.xcode, installed)
    assert_equal(len(gone), 1)
    assert_equal(gone[0], middle.sha256)
    var held = farm.held()
    assert_equal(len(held), 2)
    assert_equal(held[0], newest.sha256)
    assert_equal(held[1], oldest.sha256)
    var removals = farm.removals()
    assert_equal(len(removals), 1)
    assert_equal(removals[0].reason.value(), pruned_reason(middle))

    var again = farm.add("27.2", "27B52")
    var many = List[InstalledXcode]()
    many.append(_installed("27.2", "27B52", True, True))
    many.append(_installed("27.1", "27A10", False, False))
    many.append(_installed("Xcode-beta", "27D5", False, True))
    b.hear("m1", _mac_beat(many), platform=Platform.DARWIN_ARM64)
    b.hear("m2", new_report(), platform=Platform.DARWIN_ARM64)
    var two = xcodes_installed(b.fleet, b.kept)
    assert_equal(len(two), 2)
    assert_equal(String(two[0].version), "27.1")
    assert_equal(String(two[1].version), "27.2")
    assert_equal(len(prune_xcode_store(farm.world.rig.c.core, farm.xcode, two)), 0)
    var after = farm.held()
    assert_equal(len(after), 3)
    assert_equal(after[1], again.sha256)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
