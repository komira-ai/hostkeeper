# =============================================================================
# test_failed_hosts_deferral.mojo -- a first install a host declines each time, and a service of the rollout file that is not retried.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/failed_hosts_tests.rs that order hosts through their heartbeats on the manual clock:
# a_deferral_that_repeats_its_reason_is_an_alert_and_holds_nobody_else and
# a_service_of_the_rollout_file_is_not_retried_by_itself (the first as test_a_deferral_that_repeats_its_reason_holds_nobody_else).
#
# Not ported: the lines of the first test that read the `repeated_deferral` alert (the step that raises the alerts, H12): the
# waits, the orders and the rollout of the other group are asserted as the Rust does. The rest of the file is
# ported in the decide package's test_failed_hosts.mojo and test_failed_ceiling.mojo, the fleet package's test_failure_runs.mojo,
# and this package's test_failed_hosts_plan.mojo, test_failed_hosts_slots.mojo, test_failed_hosts_retry.mojo and
# test_failed_hosts_backoff.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import DeferredReport, Health, ServiceBeat, Token

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.orders import Order

from hostkeeper_coordinator_groups.testing_assign import order_to, serviced, set_service, told
from hostkeeper_coordinator_groups.testing_failed_hosts import (
    at,
    busy,
    order_with,
    stamp,
    try_of,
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
)
from hostkeeper_coordinator_groups.testing_host_groups import World, empty_policy


def _declined(reason: String) raises -> List[ServiceBeat]:
    """What a host that declined the install of `js` 2.0 for `reason` reports."""
    var beat = ServiceBeat(String("js"), version("2.0"), Health.ABSENT)
    beat.deferred = Optional[DeferredReport](DeferredReport(version("2.0"), Token.parse(reason).value().copy(), UInt64(60)))
    var out = List[ServiceBeat]()
    out.append(beat^)
    return out^


def _declines(mut world: World, hosts: List[String], secs: Int, reasons: List[String]) raises:
    """Has each of `hosts` be offered the install of `js` at `secs` and decline it for its reason of `reasons` a second later (the
    clock only moves forward, so every host is offered before any declines)."""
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


def _db(mut world: World) raises -> String:
    return reply_text(tell(world, String("t1"), pairs((String("db"), "1.0"))))


# Proves the case seen on four Macs: a first install of `js` declined each time it is offered for a reason that does not clear
# (`host_setup_missing`) waits longer each time (300 s, then 600 s), and holds no rollout of another group (`db`, set after it, is
# ordered while every Mac waits); a Mac that runs the version afterwards is ordered nothing.
# Catches: a host that declines an update forever for a reason that cannot clear by itself, counted as rolling.
def test_a_deferral_that_repeats_its_reason_holds_nobody_else() raises:
    """A deferral that repeats its reason holds nobody else."""
    var world = new_farm()
    world.rig.c.core.set_live_rollouts(1)
    var policy = empty_policy()
    policy.stages = stages_of(100)
    group_with(world, String("mac"), String("js"), policy^)
    group_of(world, String("two"), String("db"))
    var macs = List[String]()
    macs.append(String("m1"))
    macs.append(String("m2"))
    for i in range(len(macs)):
        host_in(world, macs[i], String("mac"))
        assert_false(Bool(order_with(world, macs[i], List[ServiceBeat]())))
    host_in(world, String("t1"), String("two"))
    assert_equal(_db(world), "nothing")
    at(world, 2005)
    world.deploy(String("mac"), String("js"), "2.0", 1)
    stamp(world)
    at(world, 2006)
    want(world, String("two"), String("db"), "2.0")
    stamp(world)

    var both = _both("m1", "m2")
    _declines(world, both, 2010, _both("host_setup_missing", "host_setup_missing"))
    assert_equal(_db(world), "update db 2.0")
    # t1 runs db 2.0 by its next beat: a silent ordered host would hold the farm's one slot.
    assert_equal(reply_text(tell(world, String("t1"), pairs((String("db"), "2.0")))), "nothing")
    at(world, 2310)
    assert_false(Bool(order_with(world, "m1", List[ServiceBeat]())))
    _declines(world, both, 2311, _both("host_setup_missing", "host_setup_missing"))
    at(world, 2911)
    assert_false(Bool(order_with(world, "m1", List[ServiceBeat]())))
    _declines(world, both, 2912, _both("host_setup_missing", "busy_host"))

    # m1 then runs js 2.0, though no heartbeat said it was updating.
    at(world, 3000)
    var running = List[ServiceBeat]()
    running.append(ServiceBeat(String("js"), version("2.0"), Health.HEALTHY))
    assert_false(Bool(order_with(world, "m1", running^)))


# Proves: a service of the rollout file (no host group) keeps its failed host as it did: a host that failed `busy` is not ordered
# again by itself, a day later included.
# Catches: the automatic retry, a host group's, reaching the services of the rollout file.
def test_a_service_of_the_rollout_file_is_not_retried_by_itself() raises:
    """A service of the rollout file is not retried by itself."""
    var world = serviced(String("stages = [100]"))
    var first = List[ServiceBeat]()
    first.append(ServiceBeat(String("web"), version("1.0"), Health.HEALTHY))
    assert_false(Bool(order_to(world, "d1", first.copy())))
    set_service(world, "web", "2.0", 1)
    at(world, 2100)
    var ordered = told(world, "d1", first.copy()).order.copy()
    assert_equal(try_of(ordered).value(), 1)
    var secs = List[Int]()
    secs.append(2100)
    secs.append(2500)
    secs.append(2100 + 86400)
    for i in range(len(secs)):
        at(world, secs[i])
        var failed = List[ServiceBeat]()
        failed.append(update_failed(String("web"), "1.0", busy()))
        assert_false(Bool(order_to(world, "d1", failed^)), String(secs[i]))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
