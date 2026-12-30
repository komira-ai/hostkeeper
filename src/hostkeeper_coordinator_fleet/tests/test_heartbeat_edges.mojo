# =============================================================================
# test_heartbeat_edges.mojo -- the paths of a heartbeat that need a host group, a force, an exclusion or a store that refuses.
# =============================================================================
#
# New tests of heartbeat.mojo and heartbeat_fold.mojo, apart from test_heartbeat.mojo so that each file runs well inside the
# coverage run's time: a host of a host group (or of none, or of a group that holds nothing of the package), an operator's force
# given to a host at its next heartbeat, a verdict the store cannot forget, a host an operator excluded (from a service and
# from the legacy service) and a service no definition holds.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import (
    Health,
    Heartbeat,
    OrderId,
    Outcome,
    ServiceBeat,
    ServiceReply,
    UpdateResult,
    VERDICT_ACKS_FEATURE,
    Version,
)

from hostkeeper_coordinator_store.fake import Fake, store_failure
from hostkeeper_coordinator_store.ops_state import Exclusion, OpsState

from hostkeeper_decide.testing import beat, id, version

from hostkeeper_coordinator_fleet.consts import FORCED_FEATURE
from hostkeeper_coordinator_fleet.force_call import force
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import (
    DB,
    WEB,
    beat_of,
    heartbeat_native_typed,
    heartbeat_over,
    new_daemon,
    one_stage_kbf,
    rig_of,
    runs,
    set_native,
    web_db_services,
    web_rig,
    who,
)
from hostkeeper_coordinator_fleet.testing_forces import fleet_request, operator
from hostkeeper_coordinator_fleet.testing_groups import GroupSeams, PACKAGE, group_rig

comptime STATE: StaticString = '{"version":"2.0","max_updating":{"daemon":2},"min_up":{"storage":0,"frontend":0}}'


def _services_beat(
    web: String, health: Health = Health.HEALTHY, updating: Bool = False, extra: Optional[String] = Optional[String]()
) raises -> Heartbeat:
    """A daemon heartbeat that runs `web` at `web` and `db` at 1.0, both in the health given and updating to 2.0 when
    `updating`; the agent announces `extra` too, when one is given."""
    var services = List[ServiceBeat]()
    var names = List[String]()
    names.append(String(WEB))
    names.append(String(DB))
    for i in range(len(names)):
        var one = runs(names[i], web if i == 0 else String("1.0"))
        one.health = health
        if updating:
            one.updating = Optional[Version](version("2.0"))
        services.append(one^)
    var features = new_daemon()
    if extra:
        features.append(extra.value().copy())
    return beat_of(features^, services^)


def _failed_verdict() raises -> UpdateResult:
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.order_id = Optional[OrderId](OrderId(_checked="o-1"))
    report.order_try = Optional[UInt64](1)
    return report^


def _failed_beat(feature: Bool) raises -> Heartbeat:
    var one = runs(String(WEB), "1.0")
    one.last_update = Optional[UpdateResult](_failed_verdict())
    var services = List[ServiceBeat]()
    services.append(one^)
    services.append(runs(String(DB), "1.0"))
    var features = new_daemon()
    if feature:
        features.append(String(VERDICT_ACKS_FEATURE))
    return beat_of(features^, services^)


# Proves: with host groups, a host's heartbeat is decided over its group: the host is recorded in the fleet under the name of its
# group as its role, whatever role its certificate has.
# Catches: a host of a group recorded under its certificate's role, where no definition of the group's package counts it.
def test_a_host_of_a_host_group_is_recorded_under_its_group() raises:
    """A host of a host group is recorded under its group."""
    var rig = group_rig()
    var seams = GroupSeams(String("barn"), Optional[Bool](False))
    var services = List[ServiceBeat]()
    services.append(runs(String(PACKAGE), "2.3.0"))
    var packages = List[String]()
    packages.append(String(PACKAGE))
    var made = heartbeat_over(rig, seams, who("h1", "daemon"), beat_of(new_daemon(), services^), packages)
    var node = rig.core.fleet_state().fleet.node(id("h1"))
    assert_true(Bool(node))
    assert_equal(node.value().role, "barn")
    assert_equal(len(made.answer.acks), 0)


# Proves: an operator's force of a service is the order a host that runs it is given at its next heartbeat, in the place of the
# gate's: a typed force order of the service, which the answer's reply does not repeat.
# Catches: a standing force the heartbeat does not read, or one the gate's update takes the place of.
def test_an_operators_force_is_the_order_the_host_is_given_at_its_next_heartbeat() raises:
    """An operator's force is the order the host is given at its next heartbeat."""
    var rig = web_rig()
    set_native(rig, String(WEB), '{"version":"1.0","min_up":{"storage":0,"frontend":0}}', 1)
    set_native(rig, String(WEB), '{"version":"2.0","min_up":{"storage":0,"frontend":0}}', 2)
    var forceable = Optional[String](String(FORCED_FEATURE))
    _ = heartbeat_native_typed(rig, who("d1", "daemon"), _services_beat("1.0", extra=forceable.copy()))
    rig.core.lock_fleet(rig.seams)
    var state = rig.core.take_state()
    var forced = force(
        operator("alice"), rig.core.ops, rig.core.desired, rig.core.services, state, fleet_request("web", "2.0", "web"), 2000
    )
    rig.core.put_state(state^)
    rig.core.unlock_fleet()
    assert_equal(forced.targeted, UInt32(1))
    var next = heartbeat_native_typed(rig, who("d1", "daemon"), _services_beat("1.0", extra=forceable.copy()))
    assert_true(Bool(next.order))
    assert_equal(next.order.value().kind, Order.FORCE)
    assert_equal(next.order.value().service, "web")
    assert_true(next.answer.reply == ServiceReply.nothing())


# Proves: a verdict the store cannot forget does not stop the heartbeat: the host is answered, the verdict still stands in the
# file, and the next heartbeat after the store is back forgets it.
# Catches: a heartbeat refused because a superseded verdict could not be dropped, or one that drops the verdict from memory
# only.
def test_a_superseded_verdict_the_store_cannot_forget_is_forgotten_at_a_later_heartbeat() raises:
    """A superseded verdict the store cannot forget is forgotten at a later heartbeat."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE))
    _ = heartbeat_native_typed(rig, who("d1", "daemon"), _failed_beat(True))
    assert_true(Bool(rig.core.verdicts.standing(String(WEB), id("d1"))))
    set_native(rig, String(WEB), '{"version":"3.0","min_up":{"storage":0,"frontend":0}}')
    var reached = _services_beat("3.0", extra=Optional[String](String(VERDICT_ACKS_FEATURE)))
    rig.fake.refuse(store_failure())
    _ = heartbeat_native_typed(rig, who("d1", "daemon"), reached.copy())
    assert_true(Bool(rig.core.verdicts.standing(String(WEB), id("d1"))))
    rig.fake.heal()
    _ = heartbeat_native_typed(rig, who("d1", "daemon"), reached^)
    assert_false(Bool(rig.core.verdicts.standing(String(WEB), id("d1"))))


# Proves: a host an operator took out of a service is not counted for it: its word of the service is kept outside the fleet,
# and its word of another service counts as before.
# Catches: an excluded host counted toward the convergence of the service it was taken out of.
def test_a_host_an_operator_excluded_is_not_counted_for_the_service() raises:
    """A host an operator excluded is not counted for the service."""
    var state = OpsState()
    state.excluded.append(Exclusion(String(WEB), String("d1"), String("bad disk")))
    var rig = rig_of(web_db_services(), Optional[String](), Fake.holding(state^))
    _ = heartbeat_native_typed(rig, who("d1", "daemon"), _services_beat("1.0"))
    var heard = rig.core.fleet_state()
    assert_false(Bool(heard.fleet.get_in(String(WEB), id("d1"))))
    assert_true(Bool(heard.fleet.get_in(String(DB), id("d1"))))


# Proves: the legacy service's word is kept outside the fleet for a host taken out of it, as a service's is.
# Catches: an excluded host counted for the legacy service.
def test_a_host_excluded_from_the_legacy_service_is_not_counted_for_it() raises:
    """A host excluded from the legacy service is not counted for it."""
    var state = OpsState()
    state.excluded.append(Exclusion(String("kbf"), String("d1"), String("bad disk")))
    var rig = rig_of(one_stage_kbf(), Optional[String](String("kbf")), Fake.holding(state^))
    _ = heartbeat_native_typed(rig, who("d1", "daemon"), beat("1.0"))
    assert_false(Bool(rig.core.fleet_state().fleet.get_in(String("kbf"), id("d1"))))
    _ = heartbeat_native_typed(rig, who("d2", "daemon"), beat("1.0"))
    assert_true(Bool(rig.core.fleet_state().fleet.get_in(String("kbf"), id("d2"))))


# Proves: a host that lists a service the coordinator does not manage is answered, and what it says of that service is not
# kept.
# Catches: a heartbeat refused, or a service made up in the fleet, for a name no definition holds.
def test_a_service_the_coordinator_does_not_manage_is_not_kept() raises:
    """A service the coordinator does not manage is not kept."""
    var rig = web_rig()
    var services = List[ServiceBeat]()
    services.append(runs(String(WEB), "1.0"))
    services.append(runs(String("ghost"), "1.0"))
    _ = heartbeat_native_typed(rig, who("d1", "daemon"), beat_of(new_daemon(), services^))
    assert_false(Bool(rig.core.fleet_state().fleet.get_in(String("ghost"), id("d1"))))
    assert_true(Bool(rig.core.fleet_state().fleet.get_in(String(WEB), id("d1"))))


# Proves: a host of no group, and a host of a group that has no desired state of the package, are recorded and told nothing: the
# first is in no group, and the second's group wants nothing of the package yet.
# Catches: a host of no group ordered a package of another group, or a heartbeat refused for a group that holds nothing.
def test_a_host_of_no_group_or_of_a_group_without_a_desired_state_is_told_nothing() raises:
    """A host of no group or of a group without a desired state is told nothing."""
    var rig = group_rig()
    var services = List[ServiceBeat]()
    services.append(runs(String(PACKAGE), "2.3.0"))
    var packages = List[String]()
    packages.append(String(PACKAGE))
    var none = GroupSeams(String(), Optional[Bool](False))
    var first = heartbeat_over(rig, none, who("n1", "daemon"), beat_of(new_daemon(), services.copy()), packages)
    assert_true(first.answer.reply == ServiceReply.nothing())
    var lake = GroupSeams(String("lake"), Optional[Bool](False))
    var second = heartbeat_over(rig, lake, who("l1", "daemon"), beat_of(new_daemon(), services^), packages)
    assert_true(second.answer.reply == ServiceReply.nothing())
    assert_equal(rig.core.fleet_state().fleet.node(id("l1")).value().role, "lake")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
