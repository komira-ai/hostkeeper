# =============================================================================
# test_alerts_halt_scope.mojo -- the `halt` alert of a host group, listed while a halt is narrowed to its host and after the clear.
# =============================================================================
#
# Restores the alert lines that test_group_halt_scope.mojo of the groups package left for this step. Ports the alert lines of
# crates/hostkeeper-coordinator/src/group_halt_scope_tests.rs::a_new_version_is_ordered_to_the_group_and_the_halt_keeps_its_host and
# ::the_clear_orders_the_halted_host_the_new_version, over the same farm and heartbeats (the orders are asserted again, beside the alert).
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.operator import Alert as ProtoAlert
from hostkeeper_proto.operator import AlertKind
from hostkeeper_wire import Phase, ServiceBeat, ServiceReply

from hostkeeper_coordinator_fleet.testing import runs
from hostkeeper_coordinator_groups.testing_farm import operate_json
from hostkeeper_coordinator_groups.testing_group_farm import (
    assert_why,
    failed_beat,
    group_with,
    host_in,
    new_farm,
    one_stage,
    pairs,
    reply_text,
    tell,
    tell_with,
    want,
)
from hostkeeper_coordinator_groups.testing_host_groups import SELF, World

from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.testing_observe import Station
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime GROUP: StaticString = "mac"
comptime PACKAGE: StaticString = "js"


def _halt_alerts(world: World) raises -> List[ProtoAlert]:
    """The `halt` alerts `Alerts.List` answers now."""
    var station = Station()
    var book = Book[NoRows](Thresholds())
    var all = station.list(world, book).alerts.copy()
    var out = List[ProtoAlert]()
    for i in range(len(all)):
        if all[i].kind.value == AlertKind.ALERT_KIND_HALT:
            out.append(all[i].copy())
    return out^


def _halt_report(mut world: World, host: String, target: String) raises -> ServiceReply:
    var listed = List[ServiceBeat]()
    listed.append(runs(String(SELF), "1.0"))
    listed.append(failed_beat(String(PACKAGE), "1.0", target, Phase.HALT))
    return tell_with(world, host, listed^)


def _halted_farm() raises -> World:
    var world = new_farm()
    group_with(world, String(GROUP), String(PACKAGE), one_stage(Optional[UInt32](UInt32(4)), True))
    var hosts = List[String]()
    hosts.append(String("m1"))
    hosts.append(String("m2"))
    hosts.append(String("m3"))
    hosts.append(String("m4"))
    for i in range(len(hosts)):
        host_in(world, hosts[i], String(GROUP))
    want(world, String(GROUP), String(PACKAGE), "2.0")
    assert_equal(reply_text(_halt_report(world, "m1", "2.0")), "nothing")
    return world^


def _behind(mut world: World, host: String) raises -> ServiceReply:
    return tell(world, host, pairs((String(PACKAGE), "1.0")))


# Proves: while a new version is rolled to the group past the halt narrowed to `m1`, `Alerts.List` answers the one `halt` alert of the
# halt, naming `m1` and 2.0, with the Rust's text; the other hosts are ordered 3.0 and `m1` is held `halted`.
# Catches: a halt that holds a host for good and that the operator is not told of once a new version is desired, or an alert that
# names the wrong host or version.
def test_a_new_version_is_ordered_to_the_group_and_the_halt_keeps_its_host() raises:
    var world = _halted_farm()
    var others = List[String]()
    others.append(String("m2"))
    others.append(String("m3"))
    others.append(String("m4"))
    for i in range(len(others)):
        assert_equal(reply_text(_behind(world, others[i])), "nothing", others[i])
        assert_why(world, String(PACKAGE), others[i], "halted")
    want(world, String(GROUP), String(PACKAGE), "3.0")
    for i in range(len(others)):
        assert_equal(reply_text(_behind(world, others[i])), "update js 3.0", others[i])
    assert_equal(reply_text(_halt_report(world, "m1", "2.0")), "nothing")
    assert_why(world, String(PACKAGE), "m1", "halted")

    var alerts = _halt_alerts(world)
    assert_equal(len(alerts), 1)
    assert_equal(alerts[0].host_id, "m1")
    assert_equal(alerts[0].version, "2.0")
    assert_equal(
        alerts[0].message,
        "js is halted at 2.0 by m1, check unspecified in host group mac: the hosts that reported it are ordered nothing of it there,"
        " and no host there is ordered a version it was reported at, until an operator clears the halt",
    )


# Proves: once the operator clears the halt, the halted host is ordered the new version and no `halt` alert stands.
# Catches: an alert of a halt that was cleared.
def test_the_clear_orders_the_halted_host_the_new_version() raises:
    var world = _halted_farm()
    want(world, String(GROUP), String(PACKAGE), "3.0")
    _ = operate_json(world, String('{"action":"clear_halt","service":"', PACKAGE, '","reason":"taint cleared"}'))
    assert_equal(reply_text(_halt_report(world, "m1", "2.0")), "update js 3.0")
    assert_equal(len(_halt_alerts(world)), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
