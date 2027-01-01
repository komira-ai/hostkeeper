# =============================================================================
# test_alerts_mac_major.mojo -- the `updates_due` alert over a group's Mac, and the major macOS upgrade it counts only where the group
# allows one.
# =============================================================================
#
# Restores the `Alerts.List` half of crates/hostkeeper-coordinator/src/maintenance_mac_tests.rs::
# a_major_upgrade_is_shown_and_noticed_only_where_the_group_allows_it, over the group of the maintenance package's
# test_maintenance_mac_calls.mojo (a Linux host due an update and a Mac that reports what is due). Its `Hosts.Get` half is H11's.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.agent_maintenance import DueItem, MacUpdateFacts
from hostkeeper_proto.operator import AlertKind
from hostkeeper_wire import Platform

from hostkeeper_coordinator_maintenance.testing import clean_mac, mac_report, major_macos, minor_macos
from hostkeeper_coordinator_maintenance.testing_calls import GROUP, MaintRig, batch_policy, linux

from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.testing_observe import Station
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime MAC = "m1"
comptime LINUX_HOST = "l1"


def _noticed(macos_major: Bool, var due: List[DueItem]) raises -> List[String]:
    """The messages of the `updates_due` alerts of the group `GROUP` (a Linux host due an update, a Mac reporting `due`), whose
    `macos_major` says whether it allows a major upgrade."""
    var rig = MaintRig()
    rig.put_group(GROUP, batch_policy(2, 0, macos_major=macos_major))
    rig.member(GROUP, LINUX_HOST)
    rig.hear(LINUX_HOST, True, linux())
    rig.member(GROUP, MAC)
    var report = mac_report(Optional[MacUpdateFacts](clean_mac()))
    report.due = due^
    rig.hear_report(MAC, True, report^, Platform.DARWIN_ARM64)
    var station = Station()
    station.reads.kept = rig.kept.copy()
    var book = Book[NoRows](Thresholds())
    var listed = station.list(rig.farm.world, book)
    var out = List[String]()
    for i in range(len(listed.alerts)):
        if listed.alerts[i].kind.value == AlertKind.ALERT_KIND_UPDATES_DUE:
            out.append(listed.alerts[i].message.copy())
    return out^


def _items(*due: DueItem) -> List[DueItem]:
    var out = List[DueItem]()
    for one in due:
        out.append(one.copy())
    return out^


# Proves: the major upgrade a Mac reports is noticed only where the group's `macos_major` allows it: where it does not, a Mac whose only
# item due is the major upgrade is not counted (only the Linux host is), and one with a minor update beside it is; where it does, the Mac
# is counted with the major upgrade alone.
# Catches: a Mac noticed for a major upgrade in a group that has not allowed one, so its operators are offered an Update that `Schedule`
# refuses `nothing_due`.
def test_a_major_upgrade_is_shown_and_noticed_only_where_the_group_allows_it() raises:
    assert_equal(_noticed(False, _items(major_macos())), ["Updates due on 1 host of alpha"])
    assert_equal(_noticed(False, _items(minor_macos(), major_macos())), ["Updates due on 2 hosts of alpha"])
    assert_equal(_noticed(True, _items(minor_macos(), major_macos())), ["Updates due on 2 hosts of alpha"])
    assert_equal(_noticed(True, _items(major_macos())), ["Updates due on 2 hosts of alpha"])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
