# =============================================================================
# test_assign_edge.mojo -- the edges of assignment, install and uninstall: what frees the slot of an install, what a heartbeat
# may and may not end of an uninstall intent, a host taken off a service mid-update, and the hosts and roles the calls know
# without having heard them.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/assign_edge_tests.rs: all seven of its tests
# (`a_failed_or_unheard_install_frees_the_slot`, `only_a_heartbeat_that_lists_every_service_ends_an_intent`,
# `a_host_taken_off_mid_update_frees_the_slot_when_the_update_ends`, `the_calls_know_the_hosts_and_roles_the_ops_file_names`,
# `an_absent_copy_at_the_target_does_not_end_the_install_order`,
# `a_host_that_changed_role_is_not_ordered_the_service_of_its_old_role` and
# `no_install_goes_out_while_the_hosts_ack_cannot_be_dropped`).
# Differences: the ops file that names a host by its labels is the audited `set_labels` change, and the one that names a role by
# an assignment is an operations state the test lands; an operations state that cannot be written is the fake backend's refusal
# once the acknowledgement is in it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import ServicesRefusal
from hostkeeper_wire import Outcome, ServiceBeat, ServiceReply, UpdateResult, Version

from hostkeeper_coordinator_store.assignment import Entry, ServiceAssignments
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.halts import FailureAck
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.testing import beat_of, runs
from hostkeeper_coordinator_fleet.testing_calls import absent, installer, old_daemon

from hostkeeper_coordinator_groups.testing_assign import (
    WEB,
    ask_typed,
    assign_to,
    beats,
    install_text,
    intents_of,
    order_text,
    order_to,
    refusal_of_assign,
    serviced,
    set_service,
    told,
    unassign_from,
    uninstall_text,
    update_reply,
    why_of,
    why_text,
)
from hostkeeper_coordinator_groups.testing_host_groups import NONE, World

comptime ONE_STAGE = "stages = [100]"
"""The rollout file line that rolls a service in one stage, whatever the number of hosts."""


def _one_slot() raises -> World:
    """A world whose `web` is set to 2.0 with the daemons updating one at a time in one stage: a role holds one update slot."""
    var world = serviced(ONE_STAGE)
    set_service(world, WEB, "2.0", 1, 1)
    return world^


# Proves: a failed install frees the role's slot (another host of the role is then ordered), and so does an install order that
# has aged past its limit while the host still heartbeats without reporting the service.
# Catches: a failed install that holds the role's slot for ever because the service it left `absent` never beats healthy, or an
# install order that holds it past its age (the daemons update one at a time here: `max_updating` of 1 and one stage).
def test_a_failed_or_unheard_install_frees_the_slot() raises:
    var world = _one_slot()
    assert_equal(order_text(order_to(world, "d1", List[ServiceBeat]())), install_text("2.0", 1))
    assert_true(told(world, "d2", beats(runs(WEB, "1.0"))).reply == ServiceReply.nothing())
    assert_equal(why_text(why_of(world, WEB, "d2")), "no_slot")
    var failed = absent(WEB, "0.0")
    failed.last_update = Optional[UpdateResult](UpdateResult(version("2.0"), Outcome.FAILED))
    assert_equal(order_text(order_to(world, "d1", beats(failed))), "none")
    assert_true(told(world, "d2", beats(runs(WEB, "1.0"))).reply == update_reply(WEB, "2.0"))

    var aged = _one_slot()
    assert_equal(order_text(order_to(aged, "d1", List[ServiceBeat]())), install_text("2.0", 1))
    aged.rig.at(2_119)
    assert_equal(order_text(order_to(aged, "d1", List[ServiceBeat]())), install_text("2.0", 1), "told again, under its order")
    assert_true(told(aged, "d2", beats(runs(WEB, "1.0"))).reply == ServiceReply.nothing())
    assert_equal(why_text(why_of(aged, WEB, "d2")), "no_slot")
    aged.rig.at(2_121)
    assert_true(told(aged, "d2", beats(runs(WEB, "1.0"))).reply == update_reply(WEB, "2.0"))


# Proves: an intent to uninstall is ended only by a heartbeat that lists every service: one from an agent that does not list them
# (no features), one from a daemon that takes no installs, and the JSON route (which carries no uninstall) leave it standing and
# audit nothing; the heartbeat that lists them is ordered the uninstall.
# Catches: an intent ended by a heartbeat that cannot say the service is gone, or an uninstall sent over the JSON route, which
# carries none.
def test_only_a_heartbeat_that_lists_every_service_ends_an_intent() raises:
    var world = serviced()
    _ = order_to(world, "d1", beats(runs(WEB, "1.0")))
    _ = unassign_from(world, WEB, "d1", "", True)
    var audited = len(world.audit())
    _ = ask_typed(world, "d1", "daemon", beat_of(List[String](), List[ServiceBeat]()))
    assert_equal(len(intents_of(world, WEB)), 1)
    assert_equal(intents_of(world, WEB)[0], "d1")
    assert_equal(len(world.audit()), audited)
    assert_true(
        ask_typed(world, "d1", "daemon", beat_of(old_daemon(), beats(runs(WEB, "1.0")))).reply == ServiceReply.nothing()
    )
    assert_true(
        ask_typed(world, "d1", "daemon", beat_of(installer(), beats(runs(WEB, "1.0")))).reply == ServiceReply.nothing(),
        "the JSON reply carries no uninstall",
    )
    assert_equal(
        order_text(order_to(world, "d1", beats(runs(WEB, "1.0")))), uninstall_text(WEB, "uninstall-1", 1)
    )


# Proves: a host taken off a service while it ran an update of it holds the role's slot while it runs the update (the next host of
# the role is held), and frees it when it reports the update ended (that host is then ordered).
# Catches: a host taken off a service mid-update holding the role's slot for ever, its later beats ignored.
def test_a_host_taken_off_mid_update_frees_the_slot_when_the_update_ends() raises:
    var world = _one_slot()
    assert_true(told(world, "d1", beats(runs(WEB, "1.0"))).reply == update_reply(WEB, "2.0"))
    var running = runs(WEB, "1.0")
    running.updating = Optional[Version](version("2.0"))
    _ = order_to(world, "d1", beats(running.copy()))
    _ = unassign_from(world, WEB, "d1", "", False)
    _ = order_to(world, "d1", beats(running.copy()))
    var held = ask_typed(world, "d2", "daemon", beat_of(old_daemon(), beats(runs(WEB, "1.0"))))
    assert_equal(order_text(held.order), "none")
    assert_equal(why_text(why_of(world, WEB, "d2")), "no_slot")
    var done = runs(WEB, "2.0")
    done.last_update = Optional[UpdateResult](UpdateResult(version("2.0"), Outcome.SUCCEEDED))
    _ = order_to(world, "d1", beats(done^))
    var freed = ask_typed(world, "d2", "daemon", beat_of(old_daemon(), beats(runs(WEB, "1.0"))))
    assert_true(freed.reply == update_reply(WEB, "2.0"))


# Proves: a host the operations state names (by its labels) and a role an assignment names are known to the calls before the
# coordinator has heard from them: each is a scope the calls take, and a role no assignment names any more is unknown again.
# Catches: a host or role refused as unknown before the coordinator has heard from it.
def test_the_calls_know_the_hosts_and_roles_the_ops_file_names() raises:
    var world = serviced()
    var labels = List[Tuple[String, String]]()
    labels.append((String("zone"), String("a")))
    world.set_labels("h9", labels)
    _ = assign_to(world, WEB, "h9", "")

    var named = serviced()
    var open = named.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    var seeded = ServiceAssignments()
    _ = seeded.roles.insert("builder", Entry.INCLUDE)
    _ = open.state.assignments.insert(String(WEB), seeded^)
    _ = named.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))
    var done = unassign_from(named, WEB, "", "builder", False)
    assert_equal(done.entry.value().reason.value(), "role builder")
    assert_equal(refusal_of_assign(named, WEB, "", "builder"), ServicesRefusal.SERVICES_REFUSAL_UNKNOWN_ROLE)


# Proves: a host that lists the service `absent` at the version it is installing is still under its install order, so the role's
# slot stays held and the next host waits.
# Catches: an install order ended by a staged copy, which would free the role's slot before the install ran.
def test_an_absent_copy_at_the_target_does_not_end_the_install_order() raises:
    var world = _one_slot()
    assert_equal(order_text(order_to(world, "d1", List[ServiceBeat]())), install_text("2.0", 1))
    assert_equal(
        order_text(order_to(world, "d1", beats(absent(WEB, "2.0")))), install_text("2.0", 1), "still under its own order"
    )
    assert_true(told(world, "d2", beats(runs(WEB, "1.0"))).reply == ServiceReply.nothing())
    assert_equal(why_text(why_of(world, WEB, "d2")), "no_slot")


# Proves: a host whose role changed away from the service's is told nothing of the service at its new role.
# Catches: a host whose role changed having its beats of the service taken as the service's, or ordered.
def test_a_host_that_changed_role_is_not_ordered_the_service_of_its_old_role() raises:
    var world = serviced()
    _ = order_to(world, "d1", beats(runs(WEB, "1.0")))
    set_service(world, WEB, "2.0", 1)
    var moved = ask_typed(world, "d1", "frontend", beat_of(installer(), beats(runs(WEB, "1.0"))))
    assert_true(moved.reply == ServiceReply.nothing())
    assert_equal(order_text(moved.order), "none")


# Proves: no install order goes out while the host's failure acknowledgement cannot be dropped from the operations state, though
# the gate would order it.
# Catches: an install given while the host's failure ack could not be dropped.
def test_no_install_goes_out_while_the_hosts_ack_cannot_be_dropped() raises:
    var world = serviced()
    set_service(world, WEB, "2.0", 1)
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    var marks = open.state.services.get(String(WEB)).or_else(ServiceOps())
    marks.failure_acked.append(FailureAck("d1", UpdateResult(version("1.9"), Outcome.FAILED)))
    _ = open.state.services.insert(String(WEB), marks^)
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))
    world.rig.fake.refuse(store_failure())
    world.rig.at(2_031)
    assert_equal(order_text(order_to(world, "d1", List[ServiceBeat]())), "none")
    assert_equal(why_text(why_of(world, WEB, "d1")), "none", "the gate would order it")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
