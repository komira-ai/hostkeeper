# =============================================================================
# test_alerts_failures_listed.mojo -- every failed update and every halt a host holds of its own is an alert `Alerts.List` answers, on
# a coordinator of host groups driven by the heartbeats of its hosts: it appears with the beat that reports it and clears with the beat
# that no longer does; and a canary that fails still stops its own group's roll while a service of another group goes on.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/failure_alerts_tests.rs: `a_failed_install_is_listed_until_the_host_runs_the_version`,
# `a_hosts_own_halt_is_listed_until_the_host_no_longer_holds_it` and `a_failed_canary_stops_its_own_roll_and_holds_no_other_group`, over
# a groups `World` and `Station.list`.
#
# Not ported: `the_example_of_one_failed_host_rolls_as_the_operations_page_says` (a page of the operations guide walked through ten
# heartbeats of ten hosts and the plans of two services: the rollout of the groups' package, which its own tests hold; what this
# file adds to it, the alert of the failed host and its clearing, is asserted by the first test).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import Canary
from hostkeeper_proto.operator import Alert as ProtoAlert
from hostkeeper_proto.operator import AlertKind, AlertSeverity
from hostkeeper_wire import Class, Outcome, Phase, ServiceBeat, UpdateResult

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import runs

from hostkeeper_coordinator_groups.testing_failed_hosts import (
    at,
    failure,
    halted_here,
    install_failed,
    order_with,
    stamp,
    told,
    told_failed,
    update_failed,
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
from hostkeeper_coordinator_groups.testing_host_groups import SELF, World, empty_policy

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


def _nothing() -> List[ServiceBeat]:
    return List[ServiceBeat]()


def _one(var beat: ServiceBeat) -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    out.append(beat^)
    return out^


# Proves: a host of a group whose first install of a package failed is a `failed_update` alert of `Alerts.List`, critical, naming the
# host, the package, the version, its group, the report's reason, detail and try; it stands while the host reports the failure and
# clears once the host runs the version.
# Catches: a failed install, held `failed_here` for hours, that `hk alerts list` answers `{}` for, or an alert that stays once the host
# has the version.
def test_a_failed_install_is_listed_until_the_host_runs_the_version() raises:
    var world = new_farm()
    group_of(world, "mac", "tierstore")
    host_in(world, "m1", "mac")
    host_in(world, "m2", "mac")
    assert_false(Bool(order_with(world, "m1", _nothing())))
    world.deploy("mac", "tierstore", "2.0", 1)
    var first = order_with(world, "m1", _nothing())
    assert_true(Bool(first) and first.value().kind == Order.INSTALL)
    var missing = failure(
        "2.0",
        Optional[Phase](Phase.BEFORE_COMMIT),
        Optional[Class](Class.ENVIRONMENT),
        "config_missing",
        "there is no configuration file",
    )
    assert_false(Bool(order_with(world, "m1", _one(install_failed("tierstore", missing)))))

    var alerts = _listed(world, AlertKind.ALERT_KIND_FAILED_UPDATE)
    assert_equal(len(alerts), 1)
    ref alert = alerts[0]
    assert_equal(alert.severity.value, AlertSeverity.ALERT_SEVERITY_CRITICAL)
    assert_equal(alert.host_id, "m1")
    assert_equal(alert.service, "tierstore")
    assert_equal(alert.version, "2.0")
    assert_equal(alert.reason, "config_missing")
    assert_equal(alert.detail, "there is no configuration file")
    assert_equal(alert.tries, 1)
    assert_equal(
        alert.message,
        "m1 failed tierstore 2.0 in host group mac: config_missing (\"there is no configuration file\"); it is not ordered 2.0 again"
        " until an operator retries it (Hosts.Retry), holds or excludes it, or another version is set",
    )
    assert_false(Bool(order_with(world, "m1", _one(install_failed("tierstore", missing)))))
    assert_equal(len(_listed(world, AlertKind.ALERT_KIND_FAILED_UPDATE)), 1)

    var installed = runs("tierstore", "2.0")
    installed.last_update = Optional[UpdateResult](UpdateResult(version("2.0"), Outcome.SUCCEEDED))
    assert_false(Bool(order_with(world, "m1", _one(installed^))))
    assert_equal(len(_listed(world, AlertKind.ALERT_KIND_FAILED_UPDATE)), 0)


# Proves: a host of a group that holds a halt of a package of its own is a `host_halt` alert of `Alerts.List`, critical, naming the
# host, the package, the version it runs, its group, the halt's reason and when the host wrote it; it clears at the beat that no longer
# reports the halt.
# Catches: a host-local halt left for nine hours after its cause was gone that nobody is told of.
def test_a_hosts_own_halt_is_listed_until_the_host_no_longer_holds_it() raises:
    var world = new_farm()
    group_of(world, "one", "web")
    host_in(world, "o1", "one")
    want(world, "one", "web", "2.0")
    var beats = List[ServiceBeat]()
    beats.append(runs(String(SELF), "1.0"))
    beats.append(halted_here("web", "1.0", "tainted", 0, 32_400))
    assert_equal(told_failed(world, "o1", beats^), "nothing")

    var alerts = _listed(world, AlertKind.ALERT_KIND_HOST_HALT)
    assert_equal(len(alerts), 1)
    ref alert = alerts[0]
    assert_equal(alert.severity.value, AlertSeverity.ALERT_SEVERITY_CRITICAL)
    assert_equal(alert.host_id, "o1")
    assert_equal(alert.service, "web")
    assert_equal(alert.version, "1.0")
    assert_equal(alert.reason, "tainted")
    assert_equal(alert.since_unix, alert.first_observed_unix - 32_400)
    assert_equal(
        alert.message,
        "o1 holds its own halt of web in host group one (tainted, generation 0, written 9 h 0 min ago): it refuses every order of the"
        " service until an operator clears the halt (Releases.ClearHalt)",
    )

    assert_equal(told(world, "o1", "1.0"), "update web 2.0")
    assert_equal(len(_listed(world, AlertKind.ALERT_KIND_HOST_HALT)), 0)


# Proves: with a canary of one, a canary that fails the version stops its own group's roll (the other hosts wait `stage_failed`, and
# are ordered nothing), is a `failed_update` alert, and a service of another group set after it is ordered.
# Catches: a change that lets a group's roll go past its failed canary, which is how a bad release is caught, or a failed canary that
# holds the rest of the cluster.
def test_a_failed_canary_stops_its_own_roll_and_holds_no_other_group() raises:
    var world = new_farm()
    world.rig.c.core.set_live_rollouts(1)
    var policy = empty_policy()
    policy.canary = Optional[Canary](Canary(UInt32(1)))
    policy.stages = stages_of(100)
    group_with(world, "one", "web", policy^)
    group_of(world, "two", "db")
    var hosts = List[String]()
    hosts.append("o1")
    hosts.append("o2")
    hosts.append("o3")
    for i in range(len(hosts)):
        host_in(world, hosts[i], "one")
        assert_equal(told(world, hosts[i], "1.0"), "nothing")
    host_in(world, "t1", "two")
    assert_equal(reply_text(tell(world, "t1", pairs(("db", "1.0")))), "nothing")
    at(world, 2005)
    want(world, "one", "web", "2.0")
    stamp(world)
    at(world, 2010)
    want(world, "two", "db", "2.0")
    stamp(world)
    assert_equal(told(world, "o1", "1.0"), "update web 2.0")
    var broken = failure(
        "2.0",
        Optional[Phase](Phase.AFTER_COMMIT),
        Optional[Class](Class.RELEASE),
        "not_serving",
        "the service did not answer its health check",
    )
    var beats = List[ServiceBeat]()
    beats.append(runs(String(SELF), "1.0"))
    beats.append(update_failed("web", "1.0", broken))
    assert_equal(told_failed(world, "o1", beats^), "nothing")

    for i in range(1, 3):
        assert_equal(told(world, hosts[i], "1.0"), "nothing")
        assert_equal(why_in_groups(world, "web", hosts[i]), "stage_failed")
    var failed = _listed(world, AlertKind.ALERT_KIND_FAILED_UPDATE)
    assert_equal(len(failed), 1)
    assert_equal(failed[0].host_id, "o1")
    assert_equal(failed[0].reason, "not_serving")
    assert_equal(reply_text(tell(world, "t1", pairs(("db", "1.0")))), "update db 2.0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
