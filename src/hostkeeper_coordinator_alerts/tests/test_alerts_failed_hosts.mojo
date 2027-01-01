# =============================================================================
# test_alerts_failed_hosts.mojo -- the alerts of a group's failed hosts and repeated deferrals, listed by `Alerts.List` while the hosts
# are driven through their heartbeats.
# =============================================================================
#
# Restores the alert lines that the groups package's tests of crates/hostkeeper-coordinator/src/failed_hosts_tests.rs left for this
# step (test_failed_hosts_plan.mojo, test_failed_hosts_backoff.mojo, test_failed_hosts_deferral.mojo name them): each test here drives
# the same heartbeats as its groups counterpart and asserts the alerts `Alerts.List` answers.
# Ports: a_failed_host_counts_as_done_failed_and_the_rest_of_the_group_is_ordered,
# a_failure_the_host_can_clear_is_ordered_again_after_the_backoff,
# a_deferral_that_repeats_its_reason_is_an_alert_and_holds_nobody_else (its orders are asserted again, beside the alert).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import DeferBackoff, RolloutPolicy
from hostkeeper_proto.operator import Alert as ProtoAlert
from hostkeeper_proto.operator import AlertKind, AlertSeverity
from hostkeeper_wire import DeferredReport, Health, Outcome, ServiceBeat, Token, UpdateResult

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import runs

from hostkeeper_coordinator_groups.testing_failed_hosts import (
    at,
    busy,
    db_told,
    invalid,
    one_web,
    order_with,
    retried,
    rolls,
    six,
    slot_continue,
    stamp,
    told,
    told_failed,
    try_of,
    two_groups,
    web_failed,
)
from hostkeeper_coordinator_groups.testing_group_farm import (
    group_of,
    group_with,
    host_in,
    new_farm,
    pairs,
    reply_text,
    stages_of,
    tell,
    want,
    why_in_groups,
)
from hostkeeper_coordinator_groups.testing_host_groups import World, empty_policy

from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.testing_observe import Station
from hostkeeper_coordinator_alerts.thresholds import Thresholds


def _listed(world: World, kind: Int) raises -> List[ProtoAlert]:
    """The alerts `Alerts.List` answers now, of `kind`."""
    var station = Station()
    var book = Book[NoRows](Thresholds())
    var all = station.list(world, book).alerts.copy()
    var out = List[ProtoAlert]()
    for i in range(len(all)):
        if all[i].kind.value == kind:
            out.append(all[i].copy())
    return out^


def _two_stages() -> RolloutPolicy:
    var policy = slot_continue()
    policy.stages = stages_of(50, 100)
    return policy^


# Proves: in a group of six under the default `failed_hosts` whose first host fails `manifest_invalid`, `Alerts.List` answers one
# `failed_update` alert, the failed host's, with the Rust's text, while the rest of the group is ordered.
# Catches: a failed host that the rest of the group's roll passes without a word to the operator, or an alert for a host that did not fail.
def test_a_failed_host_counts_as_done_failed_and_the_rest_of_the_group_is_ordered() raises:
    var world = two_groups(six(), _two_stages())
    assert_equal(told(world, "b1", "1.0"), "update web 2.0")
    assert_equal(told_failed(world, "b1", web_failed(invalid())), "nothing")
    assert_equal(why_in_groups(world, "web", "b1"), "failed_here")
    rolls(world, "b2")
    assert_equal(why_in_groups(world, "db", "t1"), "rollout_elsewhere")
    rolls(world, "b3")
    for host in ["b4", "b5", "b6"]:
        rolls(world, String(host))
    assert_equal(db_told(world), "update db 2.0")
    var alerts = _listed(world, AlertKind.ALERT_KIND_FAILED_UPDATE)
    assert_equal(len(alerts), 1)
    assert_equal(alerts[0].host_id, "b1")
    assert_equal(
        alerts[0].message,
        "b1 failed web 2.0 in host group build: manifest_invalid (\"the manifest does not parse\"); it is not ordered 2.0 again until"
        " an operator retries it (Hosts.Retry), holds or excludes it, or another version is set",
    )


def _busy_try(order_try: UInt64) raises -> List[ServiceBeat]:
    var report = busy()
    report.order_try = Optional[UInt64](order_try)
    return web_failed(report)


def _said(failures: Int) -> String:
    return String(
        "r1 failed web 2.0 in host group r: busy (\"another update runs\"); the host can clear it by itself (",
        failures,
        " in a row): it is ordered 2.0 again after the group's defer_backoff, longer after each failure",
    )


def _one_alert(world: World, said: String, tries: Int) raises:
    var alerts = _listed(world, AlertKind.ALERT_KIND_FAILED_UPDATE)
    assert_equal(len(alerts), 1)
    assert_equal(alerts[0].message, said)
    assert_equal(Int(alerts[0].tries), tries)


# Proves: the `failed_update` alert of a failure the host can clear by itself says so, counts the failures in a row (1, then 2), stays
# listed while the retry runs and clears once the host runs the version.
# Catches: a retrying host that is silent to the operator, a count that does not follow the failures, or an alert that outlives the fix.
def test_a_failure_the_host_can_clear_is_ordered_again_after_the_backoff() raises:
    var policy = empty_policy()
    policy.defer_backoff = Optional[DeferBackoff](
        DeferBackoff(Optional[UInt64](UInt64(60)), Optional[UInt32](UInt32(2)), Optional[UInt64](UInt64(600)))
    )
    var hosts = List[String]()
    hosts.append(String("r1"))
    var world = retried(hosts, policy^)
    at(world, 2010)
    assert_equal(try_of(order_with(world, "r1", one_web("1.0"))).value(), 1)
    at(world, 2020)
    assert_false(Bool(order_with(world, "r1", _busy_try(1))))
    _one_alert(world, _said(1), 1)
    at(world, 2079)
    assert_false(Bool(order_with(world, "r1", _busy_try(1))))
    assert_equal(why_in_groups(world, "web", "r1"), "failed_here")
    at(world, 2080)
    assert_equal(try_of(order_with(world, "r1", _busy_try(1))).value(), 2)
    _one_alert(world, _said(1), 1)

    at(world, 2100)
    assert_false(Bool(order_with(world, "r1", _busy_try(2))))
    _one_alert(world, _said(2), 2)
    at(world, 2219)
    assert_false(Bool(order_with(world, "r1", _busy_try(2))))
    at(world, 2220)
    assert_equal(try_of(order_with(world, "r1", _busy_try(2))).value(), 3)

    var done = runs(String("web"), "2.0")
    var last = UpdateResult(version("2.0"), Outcome.SUCCEEDED)
    last.order_try = Optional[UInt64](UInt64(3))
    done.last_update = Optional[UpdateResult](last^)
    var beats = List[ServiceBeat]()
    beats.append(done^)
    at(world, 2230)
    assert_false(Bool(order_with(world, "r1", beats^)))
    assert_equal(len(_listed(world, AlertKind.ALERT_KIND_FAILED_UPDATE)), 0)


def _declined(reason: String) raises -> List[ServiceBeat]:
    var beat = ServiceBeat(String("js"), version("2.0"), Health.ABSENT)
    beat.deferred = Optional[DeferredReport](DeferredReport(version("2.0"), Token.parse(reason).value().copy(), UInt64(60)))
    var out = List[ServiceBeat]()
    out.append(beat^)
    return out^


def _declines(mut world: World, hosts: List[String], secs: Int, reasons: List[String]) raises:
    at(world, secs)
    for i in range(len(hosts)):
        var offered = order_with(world, hosts[i], List[ServiceBeat]())
        assert_true(Bool(offered) and offered.value().kind == Order.INSTALL, String(hosts[i], " is offered js at ", secs))
    at(world, secs + 1)
    for i in range(len(hosts)):
        assert_false(Bool(order_with(world, hosts[i], _declined(reasons[i]))))


def _both(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first.copy())
    out.append(second.copy())
    return out^


# Proves: a first install of `js` declined for a reason that does not clear is no alert at its second deferral, and from its third in a
# row a critical `repeated_deferral` alert naming the host, package, version, reason, the count and the Rust's text; a Mac whose third
# deferral gives another reason is none; the alert clears once the Mac runs the version; no other group's rollout waits for it.
# Catches: a host that declines for ever for a reason that cannot clear by itself and that nobody is told of, or a count that starts
# again at a reason that did not change.
def test_a_deferral_that_repeats_its_reason_is_an_alert_and_holds_nobody_else() raises:
    var world = new_farm()
    world.rig.c.core.set_live_rollouts(1)
    var policy = empty_policy()
    policy.stages = stages_of(100)
    group_with(world, String("mac"), String("js"), policy^)
    group_of(world, String("two"), String("db"))
    var macs = _both("m1", "m2")
    for i in range(len(macs)):
        host_in(world, macs[i], String("mac"))
        assert_false(Bool(order_with(world, macs[i], List[ServiceBeat]())))
    host_in(world, String("t1"), String("two"))
    assert_equal(db_told(world), "nothing")
    at(world, 2005)
    world.deploy(String("mac"), String("js"), "2.0", 1)
    stamp(world)
    at(world, 2006)
    want(world, String("two"), String("db"), "2.0")
    stamp(world)

    var same = _both("host_setup_missing", "host_setup_missing")
    _declines(world, macs, 2010, same)
    assert_equal(db_told(world), "update db 2.0")
    assert_equal(reply_text(tell(world, String("t1"), pairs((String("db"), "2.0")))), "nothing")
    at(world, 2310)
    assert_false(Bool(order_with(world, "m1", List[ServiceBeat]())))
    _declines(world, macs, 2311, same)
    assert_equal(len(_listed(world, AlertKind.ALERT_KIND_REPEATED_DEFERRAL)), 0)
    at(world, 2911)
    assert_false(Bool(order_with(world, "m1", List[ServiceBeat]())))
    _declines(world, macs, 2912, _both("host_setup_missing", "busy_host"))

    var alerts = _listed(world, AlertKind.ALERT_KIND_REPEATED_DEFERRAL)
    assert_equal(len(alerts), 1)
    ref alert = alerts[0]
    assert_equal(alert.host_id, "m1")
    assert_equal(alert.service, "js")
    assert_equal(alert.version, "2.0")
    assert_equal(alert.reason, "host_setup_missing")
    assert_equal(alert.tries, 3)
    assert_equal(alert.severity.value, AlertSeverity.ALERT_SEVERITY_CRITICAL)
    assert_equal(
        alert.message,
        "m1 declined js 2.0 in host group mac 3 times in a row: host_setup_missing; it is offered the version again after each wait,"
        " longer each time, and holds no other host or service, but its reason may not clear by itself",
    )

    # m1 then runs js 2.0, though no heartbeat said it was updating: the alert clears.
    at(world, 3000)
    var running = List[ServiceBeat]()
    running.append(ServiceBeat(String("js"), version("2.0"), Health.HEALTHY))
    assert_false(Bool(order_with(world, "m1", running^)))
    assert_equal(len(_listed(world, AlertKind.ALERT_KIND_REPEATED_DEFERRAL)), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
