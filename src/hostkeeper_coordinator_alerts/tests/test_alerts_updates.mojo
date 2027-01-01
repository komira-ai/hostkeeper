# =============================================================================
# test_alerts_updates.mojo -- the alert `updates_due` (updates.mojo): the hosts whose last maintenance report has something due, counted
# by host group.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_updates_tests.rs (5 of 9: hosts_with_updates_due_are_counted_in_one_alert_for_each_
# group, hosts_in_no_group_give_one_alert_that_says_so, a_host_without_a_report_or_a_group_read_counts_nothing, due_items_left_out_of_
# the_list_still_count, the_alert_goes_out_as_updates_due_with_its_group), each over `updates_due` and a `Due` in place of `derive`.
#
# Not ported here: the_alert_clears_when_the_next_beats_report_nothing_due (the book and its log: test_alerts_observe_more.mojo),
# the_row_key_holds_the_group_in_the_service_column (the rows: test_alerts_rowless.mojo), alerts_list_answers_the_updates_due_of_the_
# coordinators_fleet and alerts_list_counts_each_due_host_in_its_recorded_group (`Alerts.List`: test_alerts_observe_more.mojo; the
# second's counting by the recorded group is asserted here over `groups_of_reports` and `due_facts`).
#
# New: `test_a_group_that_allows_a_major_macos_upgrade_counts_it`, `test_the_groups_of_the_reports_are_those_the_enrollment_records`,
# `test_a_coordinator_that_holds_no_group_reads_none`, `test_the_facts_of_the_alert_name_the_groups_that_allow_a_major_upgrade_and_the_macs_xcode_is_due_on`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import DueItem, MaintenanceKind, MaintenanceReport
from hostkeeper_proto.operator import AlertKind, AlertSeverity
from hostkeeper_wire import HostId, Platform

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_maintenance.maintenance import Kept
from hostkeeper_coordinator_maintenance.testing_calls import (
    GROUP,
    HostDue,
    MaintRig,
    batch_policy,
    hosts,
    linux,
    linux_reboot,
    macos,
    none,
    report_of,
)

from hostkeeper_coordinator_alerts.alerts import Alert, Observed, Said, Subject, alert_proto
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.updates import Due, due_facts, groups_of_reports, updates_due

comptime UNIX: UInt64 = 1_800_000_000


def _report(due: Int, left_out: UInt32) -> MaintenanceReport:
    """A report that lists `due` due items and says `left_out` more were left out."""
    var out = report_of(none())
    for _ in range(due):
        out.due.append(DueItem(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX), String(), String(), False, String("pkg"), False))
    out.due_left_out = left_out
    return out^


struct _World(Movable):
    """A fleet and the reports kept of its hosts."""

    var fleet: Fleet
    var due: Due

    def __init__(out self):
        self.fleet = Fleet(0, QUIET_START)
        self.due = Due()

    def host(mut self, name: String, report: Optional[MaintenanceReport]) raises:
        """The host `name` heard at 0, its kept report `report`."""
        self.fleet.note_node(HostId.parse(name), Node("daemon", Platform.LINUX_X86_64, 0))
        if report:
            self.due.kept.keep(HostId.parse(name), Kept(report.value().copy()))

    def groups(mut self, pairs: List[List[String]]):
        """The enrollment store puts each host of `pairs` (host, group) in its group."""
        var held = SMap[String]()
        for i in range(len(pairs)):
            held.put(pairs[i][0], pairs[i][1])
        self.due.groups = Optional[SMap[String]](held^)


def _pair(host: String, group: String) -> List[String]:
    var out = List[String]()
    out.append(host.copy())
    out.append(group.copy())
    return out^


def _alert(group: String, message: String) -> Alert:
    return Alert(Subject.of(Kind.UPDATES_DUE, group=group), message, Said())


def _same(found: List[Alert], want: List[Alert]) -> Bool:
    if len(found) != len(want):
        return False
    for i in range(len(found)):
        if found[i] != want[i]:
            return False
    return True


# Proves: hosts with updates due are counted in one alert for each host group, in group order, each with the exact count and text,
# "1 host" for one and "N hosts" for more; a host whose report lists nothing due is not counted, and a group with only such hosts has no
# alert.
# Catches: a count that folds two groups, a plural for one host, a host with nothing due counted, and groups out of order.
def test_hosts_with_updates_due_are_counted_in_one_alert_for_each_group() raises:
    var world = _World()
    world.host("d1", Optional[MaintenanceReport](_report(2, 0)))
    world.host("d2", Optional[MaintenanceReport](_report(2, 0)))
    world.host("d3", Optional[MaintenanceReport](_report(2, 0)))
    world.host("d4", Optional[MaintenanceReport](_report(0, 0)))
    var first = List[List[String]]()
    first.append(_pair("d1", "mac-ci"))
    first.append(_pair("d2", "mac-ci"))
    first.append(_pair("d3", "linux-ci"))
    first.append(_pair("d4", "mac-ci"))
    world.groups(first)
    var want = List[Alert]()
    want.append(_alert("linux-ci", "Updates due on 1 host of linux-ci"))
    want.append(_alert("mac-ci", "Updates due on 2 hosts of mac-ci"))
    assert_true(_same(updates_due(world.fleet, world.due), want))
    var second = List[List[String]]()
    second.append(_pair("d1", "mac-ci"))
    second.append(_pair("d2", "mac-ci"))
    second.append(_pair("d3", "mac-ci"))
    second.append(_pair("d4", "linux-ci"))
    world.groups(second)
    var one = List[Alert]()
    one.append(_alert("mac-ci", "Updates due on 3 hosts of mac-ci"))
    assert_true(_same(updates_due(world.fleet, world.due), one))


# Proves: hosts the enrollment store puts in no group are counted in one alert that says so, apart from the alert of the group the
# other hosts are in; a coordinator that holds no group counts every host in none.
# Catches: hosts of no group folded into a named group, or dropped.
def test_hosts_in_no_group_give_one_alert_that_says_so() raises:
    var world = _World()
    for name in ["d1", "d2", "d3"]:
        world.host(String(name), Optional[MaintenanceReport](_report(1, 0)))
    var pairs = List[List[String]]()
    pairs.append(_pair("d1", ""))
    pairs.append(_pair("d2", ""))
    pairs.append(_pair("d3", "mac-ci"))
    world.groups(pairs)
    var want = List[Alert]()
    want.append(_alert("", "Updates due on 2 hosts in no host group"))
    want.append(_alert("mac-ci", "Updates due on 1 host of mac-ci"))
    assert_true(_same(updates_due(world.fleet, world.due), want))
    var alone = _World()
    alone.host("d1", Optional[MaintenanceReport](_report(1, 0)))
    var one = List[Alert]()
    one.append(_alert("", "Updates due on 1 host in no host group"))
    assert_true(_same(updates_due(alone.fleet, alone.due), one))


# Proves: a host that keeps no report counts nothing, and a due host the groups read before the fleet do not name (its first report came
# in between the two reads) is not counted, rather than counted in no group, until they name it.
# Catches: a host with no report counted, and a host missing from the groups counted in none.
def test_a_host_without_a_report_or_a_group_read_counts_nothing() raises:
    var world = _World()
    world.host("d1", Optional[MaintenanceReport]())
    world.host("d2", Optional[MaintenanceReport](_report(1, 0)))
    var none_held = List[Alert]()
    none_held.append(_alert("", "Updates due on 1 host in no host group"))
    assert_true(_same(updates_due(world.fleet, world.due), none_held))
    var named = List[List[String]]()
    named.append(_pair("d1", "mac-ci"))
    world.groups(named)
    assert_equal(len(updates_due(world.fleet, world.due)), 0)
    var both = List[List[String]]()
    both.append(_pair("d1", "mac-ci"))
    both.append(_pair("d2", "mac-ci"))
    world.groups(both)
    var want = List[Alert]()
    want.append(_alert("mac-ci", "Updates due on 1 host of mac-ci"))
    assert_true(_same(updates_due(world.fleet, world.due), want))


# Proves: a report that lists no due item but says some were left out counts as due, and a report that lists none and left none out
# does not.
# Catches: a report of items left out that counts nothing, and one with nothing due that counts.
def test_due_items_left_out_of_the_list_still_count() raises:
    var left = _World()
    left.host("d1", Optional[MaintenanceReport](_report(0, 3)))
    var want = List[Alert]()
    want.append(_alert("", "Updates due on 1 host in no host group"))
    assert_true(_same(updates_due(left.fleet, left.due), want))
    var empty = _World()
    empty.host("d1", Optional[MaintenanceReport](_report(0, 0)))
    assert_equal(len(updates_due(empty.fleet, empty.due)), 0)


# Proves: a major upgrade of macOS counts as due only in a group whose `macos_major` is true; another due item counts in any.
# Catches: a major upgrade of macOS counted in a group that does not allow it.
def test_a_group_that_allows_a_major_macos_upgrade_counts_it() raises:
    var major = _report(0, 0)
    major.due.append(DueItem(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS), String("26.1"), String("27.0"), False, String("macOS 27"), False))
    var world = _World()
    world.host("d1", Optional[MaintenanceReport](major^))
    var pairs = List[List[String]]()
    pairs.append(_pair("d1", "mac-ci"))
    world.groups(pairs)
    assert_equal(len(updates_due(world.fleet, world.due)), 0)
    _ = world.due.macos_major.add("mac-ci")
    assert_equal(len(updates_due(world.fleet, world.due)), 1)


# Proves: a host the coordinator finds `xcode` due on counts even when its report lists nothing due.
# Catches: the Xcode facts read by nothing.
def test_a_host_xcode_is_due_on_counts_without_a_due_item() raises:
    var world = _World()
    world.host("d1", Optional[MaintenanceReport]())
    _ = world.due.xcode.add("d1")
    var want = List[Alert]()
    want.append(_alert("", "Updates due on 1 host in no host group"))
    assert_true(_same(updates_due(world.fleet, world.due), want))


# Proves: the alert goes out as kind `UPDATES_DUE` with severity `WARNING`, the group in `host_group` and no host or service.
# Catches: the kind wired to another's value, or the group left out of the answer.
def test_the_alert_goes_out_as_updates_due_with_its_group() raises:
    var sent = alert_proto(Observed(_alert("mac-ci", "Updates due on 2 hosts of mac-ci"), UNIX))
    assert_equal(sent.kind.value, AlertKind.ALERT_KIND_UPDATES_DUE)
    assert_equal(sent.severity.value, AlertSeverity.ALERT_SEVERITY_WARNING)
    assert_equal(sent.host_group, "mac-ci")
    assert_equal(sent.host_id, "")
    assert_equal(sent.service, "")
    assert_equal(sent.message, "Updates due on 2 hosts of mac-ci")
    assert_equal(Kind.UPDATES_DUE.log_token(), "updates_due")


# Proves: the groups of the reports are the group the enrollment store records for each heard host that keeps a report, the empty name
# for an enrolled host in none, and a host that keeps no report is left out.
# Catches: a host's group read from the wrong record, a host with no report in the groups, a host in none missing.
def test_the_groups_of_the_reports_are_those_the_enrollment_records() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("g1", linux()), HostDue("g2", linux())))
    rig.farm.world.enroll("n1")
    rig.hear("n1", True, linux())
    rig.farm.world.enroll("n2")
    rig.hear("n2", False, linux())
    var held = groups_of_reports(rig.farm.world.rig.c.core, rig.farm.world.enrolled, rig.kept)
    assert_true(Bool(held))
    ref groups = held.value()
    assert_equal(len(groups), 3)
    assert_equal(groups.get("g1").value(), String(GROUP))
    assert_equal(groups.get("g2").value(), String(GROUP))
    assert_equal(groups.get("n1").value(), "")
    assert_false(Bool(groups.get("n2")))


# Proves: a coordinator that holds no host group reads no groups, whatever its hosts report.
# Catches: every host counted in the group of the enrollment store while the coordinator holds none.
def test_a_coordinator_that_holds_no_group_reads_none() raises:
    var rig = MaintRig()
    rig.hear("n1", True, linux())
    assert_false(Bool(groups_of_reports(rig.farm.world.rig.c.core, rig.farm.world.enrolled, rig.kept)))


# Proves: the facts of the alert name the groups whose table allows a major upgrade of macOS, the hosts the groups are read for, and
# the reports kept; a group that does not allow it is not named.
# Catches: the groups' tables read for the wrong group, or the kept reports left out of the facts.
def test_the_facts_of_the_alert_name_the_groups_that_allow_a_major_upgrade_and_the_macs_xcode_is_due_on() raises:
    var rig = MaintRig()
    rig.put_group("major", batch_policy(1, 0, macos_major=True))
    rig.member("major", "m1")
    rig.hear("m1", True, macos())
    rig.put_group("plain", batch_policy(1, 0))
    rig.member("plain", "p1")
    rig.hear("p1", True, linux_reboot())
    var facts = due_facts(rig.farm.world.rig.c.core, rig.farm.world.enrolled, rig.farm.xcode, rig.kept)
    assert_true(facts.macos_major.contains("major"))
    assert_false(facts.macos_major.contains("plain"))
    assert_equal(facts.groups.value().get("m1").value(), "major")
    assert_equal(facts.groups.value().get("p1").value(), "plain")
    assert_true(Bool(facts.kept.get(HostId.parse("m1"))))
    assert_equal(len(facts.xcode), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
