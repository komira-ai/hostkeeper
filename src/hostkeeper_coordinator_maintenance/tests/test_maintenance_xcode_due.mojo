# =============================================================================
# test_maintenance_xcode_due.mojo -- the `xcode` item shown on a host, and the Macs it is due on (maintenance_xcode.mojo).
# =============================================================================
#
# Ports, at `show_xcode_due` and `xcode_due_hosts` (over the fleet, the kept reports, the groups' tables and a store in a scratch
# directory), the halves of the Rust tests that read what `Hosts.Get` shows and what the alert `updates_due` counts:
# a_mac_lacking_a_release_is_due_only_once_the_store_holds_it, a_group_keeping_no_xcode_and_a_linux_host_are_never_due_one,
# a_default_xcode_select_does_not_name_is_due (the shown item and the hosts it is due on), an_xcode_item_past_the_listed_bound_is_counted_left_out
# and the store half of a_turn_with_xcode_waits_while_the_store_cannot_be_read (no item is shown while the store cannot be read).
# Not ported here: `Hosts.Get` itself (step H11's) and `Alerts.List` itself (the alerts package's test_alerts_updates.mojo and
# test_alerts_observe_more.mojo). The `nothing_due` refusal of `Schedule` and the turn it stores are in
# test_maintenance_schedule_refusals.mojo and test_maintenance_schedule.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto

from hostkeeper_proto.agent_maintenance import InstalledXcode, MaintenanceKind, MaintenanceReport
from hostkeeper_proto.operator import Host

from hostkeeper_wire import Platform

from hostkeeper_decide.fleet import id_of
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_store.policy_maintenance import Maintenance

from hostkeeper_coordinator_xcode.testing_service import Farm
from hostkeeper_coordinator_xcode.testing_store import remove_tree

from hostkeeper_daemon_maintenance.collect_proto import new_due

from hostkeeper_coordinator_maintenance.maintenance_xcode import show_xcode_due, xcode_due_hosts
from hostkeeper_coordinator_maintenance.testing_decide import Basis, mac_report


def _tables(group: String, keep: UInt32) -> SMap[Maintenance]:
    var out = SMap[Maintenance]()
    var table = Maintenance()
    table.xcode_keep = keep
    out.put(group, table^)
    return out^


def _host(id: String, group: String, report: Optional[MaintenanceReport]) raises -> Host:
    """A host of `Hosts.Get` with the report `report` (none: no report shown)."""
    var out = decode_proto[Host](List[UInt8]())
    out.node_id = id.copy()
    out.host_group = group.copy()
    out.maintenance = report.copy()
    return out^


def _shown(host: Host) -> String:
    """The due items of the host's report as `<from>><to> <label>`, separated by a semicolon."""
    var out = String()
    if not host.maintenance:
        return String("no report")
    for i in range(len(host.maintenance.value().due)):
        var item = host.maintenance.value().due[i].copy()
        out += item.from_ + ">" + item.to + " " + item.label + ";"
    return out^


def _running_27_1() -> List[InstalledXcode]:
    var out = List[InstalledXcode]()
    out.append(InstalledXcode("27.1", "27A10", "/Applications/Xcode-27.1.app", True, False))
    return out^


def _basis() raises -> Basis:
    """A fleet of the Mac `m1` running 27.1, the Mac `m2` running nothing, and the Linux host `l1`, each with its report kept."""
    var b = Basis()
    b.hear("m1", mac_report(_running_27_1()), platform=Platform.DARWIN_ARM64)
    b.hear("m2", mac_report(List[InstalledXcode]()), platform=Platform.DARWIN_ARM64)
    b.hear("l1", mac_report(List[InstalledXcode]()), platform=Platform.LINUX_X86_64)
    return b^


# Proves: each host shown with a report, when it is a Mac of the fleet whose group keeps Xcode and whose store holds a release it
# lacks, is shown the item; a host with no report, one whose id is no host id or no host of the fleet, a Linux host, a Mac of a group
# the tables do not name (every default: none kept) and a Mac that lacks nothing are shown none; a report that lists 12 items counts
# the item as one more left out. Catches: an item shown on a Linux host or on a host the coordinator has no report of, or one that
# breaks the bound of 12 listed items.
def test_the_item_is_shown_on_each_mac_that_lacks_a_release_and_no_other_host() raises:
    var farm = Farm()
    _ = farm.add("27.1", "27A10")
    _ = farm.add("27.2", "27B52")
    var b = _basis()
    var report = Optional[MaintenanceReport](mac_report(List[InstalledXcode]()))
    var hosts = List[Host]()
    hosts.append(_host("m1", "web", report))
    hosts.append(_host("m2", "web", report))
    hosts.append(_host("l1", "web", report))
    hosts.append(_host("m3", "web", report))
    hosts.append(_host("Not A Host", "web", report))
    hosts.append(_host("m1", "other", report))
    hosts.append(_host("m1", "web", Optional[MaintenanceReport]()))
    show_xcode_due(farm.xcode, b.fleet, b.kept, _tables("web", 1), hosts)
    assert_equal(_shown(hosts[0]), "27.1>27.2 27B52;")
    assert_equal(_shown(hosts[1]), ">27.2 27B52;")
    assert_equal(_shown(hosts[2]), "")
    assert_equal(_shown(hosts[3]), "")
    assert_equal(_shown(hosts[4]), "")
    assert_equal(_shown(hosts[5]), "")
    assert_equal(_shown(hosts[6]), "no report")

    var full = mac_report(List[InstalledXcode]())
    for n in range(12):
        full.due.append(new_due(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS), "", "", False, "item-" + String(n), False))
    var crowded = List[Host]()
    crowded.append(_host("m1", "web", Optional[MaintenanceReport](full^)))
    show_xcode_due(farm.xcode, b.fleet, b.kept, _tables("web", 1), crowded)
    assert_equal(len(crowded[0].maintenance.value().due), 12)
    assert_equal(crowded[0].maintenance.value().due_left_out, 1)


# Proves: no item is shown while the store cannot be read, nor when no host is shown with a report; once the store can be read the
# item is shown. Catches: an item shown from what the store held before it was lost, or a store read for a list that needs none.
def test_no_item_is_shown_while_the_store_cannot_be_read() raises:
    var farm = Farm()
    _ = farm.add("27.2", "27B52")
    var b = _basis()
    var hosts = List[Host]()
    hosts.append(_host("m2", "web", Optional[MaintenanceReport](mac_report(List[InstalledXcode]()))))
    remove_tree(farm.dir)
    show_xcode_due(farm.xcode, b.fleet, b.kept, _tables("web", 1), hosts)
    assert_equal(_shown(hosts[0]), "")
    var bare = List[Host]()
    bare.append(_host("m2", "web", Optional[MaintenanceReport]()))
    show_xcode_due(farm.xcode, b.fleet, b.kept, _tables("web", 1), bare)
    assert_equal(_shown(bare[0]), "no report")


# Proves: the hosts `xcode` is due on are the Macs of the fleet with a kept report whose group (read from the enrollment) keeps a
# release they lack; a Mac of the fleet with no kept report (`m0`), a Mac in a group that keeps none (`m2` in `bare`) and a Linux
# host of a group that keeps one (`l1`) are not among them; none while the coordinator holds no host group, and none while the store
# cannot be read. Catches: the alert `updates_due` counting a Linux host or a Mac
# of a group that leaves Xcode alone, or a coordinator with no groups that counts every Mac.
def test_the_hosts_xcode_is_due_on_are_the_macs_whose_group_keeps_a_release_they_lack() raises:
    var farm = Farm()
    _ = farm.add("27.1", "27A10")
    _ = farm.add("27.2", "27B52")
    var b = _basis()
    b.fleet.note_node(id_of("m0"), Node("storage", Platform.DARWIN_ARM64, 0))
    farm.world.enrolled.enroll("m1", "storage", "web")
    farm.world.enrolled.enroll("m2", "storage", "bare")
    farm.world.enrolled.enroll("l1", "storage", "web")
    var tables = _tables("web", 1)
    tables.put("bare", Maintenance())
    var due = xcode_due_hosts(farm.xcode, farm.world.enrolled, b.fleet, b.kept, tables)
    assert_equal(len(due), 1)
    assert_equal(due[0].as_str(), "m1")

    assert_equal(len(xcode_due_hosts(farm.xcode, farm.world.enrolled, b.fleet, b.kept, SMap[Maintenance]())), 0)
    remove_tree(farm.dir)
    assert_equal(len(xcode_due_hosts(farm.xcode, farm.world.enrolled, b.fleet, b.kept, tables)), 0)


# Proves: a Mac enrolled in no group is read in the group of no name, whose table is every default (none kept): not due. Catches: a
# Mac in no group read in a group of the tables.
def test_a_mac_in_no_group_is_due_nothing() raises:
    var farm = Farm()
    _ = farm.add("27.2", "27B52")
    var b = _basis()
    assert_equal(len(xcode_due_hosts(farm.xcode, farm.world.enrolled, b.fleet, b.kept, _tables("web", 1))), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
