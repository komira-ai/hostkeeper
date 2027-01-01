# =============================================================================
# test_halt_edges.mojo -- the halts of a service made for a host group, and the acknowledgements a rival writer ended.
# =============================================================================
#
# New behaviour tests of halt.mojo (crates/hostkeeper-coordinator/src/halt.rs) for the cases the Rust tests reach through the
# coordinator's rig: a service made for a host group raises, keeps and lifts its halt in its group, and an acknowledgement
# another writer ended first is not ended again (halt_race_tests.rs: an_acknowledgement_another_writer_ended_first_is_not_ended_again).
# The rest of the halt rules are test_halt.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, Platform, UpdateResult

from hostkeeper_coordinator_store.audit import Named
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.fake import Fake, store_failure
from hostkeeper_coordinator_store.halts import HaltAck
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import OpsStore, ops_on_fake

from hostkeeper_decide.services import Services
from hostkeeper_decide.settings import FailedHosts, GroupName as DecideGroup, GroupScope
from hostkeeper_decide.testing import id, version

from hostkeeper_coordinator_fleet.halt import ARTIFACT_CHANGED, Lifted, lift_by_ci, lift_by_setter, note, raise_by_operator
from hostkeeper_coordinator_fleet.testing_halts import daemon_node, halting, web_says, web_services

comptime WEB: StaticString = "web"
comptime NOW = 1000


def _farm_services() raises -> Services:
    """`web` as a service made for the host group `farm`."""
    var services = web_services()
    var made = services.get(String(WEB)).value().copy()
    made.scope = Optional[GroupScope](GroupScope(DecideGroup(_checked="farm"), Optional[Int](), 1, FailedHosts.STOP, False))
    services.put(made^)
    return services^


def _farm() -> Optional[GroupName]:
    return Optional[GroupName](GroupName(_checked="farm"))


def _report[
    B: Backend
](ops: OpsStore[B], services: Services, host: String, target: String) raises:
    """Host `host` reports the halt of the updater's own check at `target`."""
    var heard = web_says("1.0", Optional[UpdateResult](halting(target, String(ARTIFACT_CHANGED))), Health.HEALTHY)
    _ = note(ops, services, Optional[String](), id(host), heard, daemon_node(NOW), NOW)


def _acks_of(ops: OpsStore[Fake]) -> Int:
    return len(ops.state().halt_acked_in(_farm(), String(WEB)))


def _seen_target(ops: OpsStore[Fake], host: String) -> String:
    var seen = ops.state().halt_seen_in(_farm(), String(WEB))
    for i in range(len(seen)):
        if seen[i].node_id == host:
            return seen[i].target.as_str()
    return String()


# Proves: a service made for a host group raises its halt in the group (not in the rollout file's), audited with the group's
# name; a second and a third host's reports are kept beside it, and a host that reports another halt replaces the report it
# made before without touching the others.
# Catches: a group's halt raised in the services of the rollout file, an entry that does not name its group, or a host's later
# report that is kept beside its earlier one.
def test_a_service_made_for_a_group_raises_and_keeps_its_halts_in_the_group() raises:
    """A service made for a group raises and keeps its halts in the group."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var services = _farm_services()
    _report(ops, services, "d1", "2.0")
    assert_true(Bool(ops.state().halt_in(_farm(), String(WEB))))
    assert_false(Bool(ops.state().halt_in(Optional[GroupName](), String(WEB))))
    assert_equal(fake.audit()[0].detail.host_group.value(), "farm")
    _report(ops, services, "d2", "2.0")
    _report(ops, services, "d3", "2.0")
    assert_equal(len(ops.state().halt_seen_in(_farm(), String(WEB))), 2)
    _report(ops, services, "d2", "2.5")
    assert_equal(len(ops.state().halt_seen_in(_farm(), String(WEB))), 2)
    assert_equal(_seen_target(ops, "d2"), "2.5")
    assert_equal(_seen_target(ops, "d3"), "2.0")


# Proves: a lift in a group acknowledges the report of every host that reported the halt, counts the generation and is
# audited with the group; a host that reports another halt afterwards ends only its own acknowledgement (audited
# `halt_ack_ended` with the group), and a second lift keeps the acknowledgements of the hosts it did not name.
# Catches: an acknowledgement of one host that ends the others', or a lift that forgets the group's acknowledgements.
def test_a_lift_in_a_group_acknowledges_every_report_and_a_new_report_ends_only_its_hosts_acknowledgement() raises:
    """A lift in a group acknowledges every report and a new report ends only its host's acknowledgement."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var services = _farm_services()
    _report(ops, services, "d1", "2.0")
    _report(ops, services, "d2", "2.0")
    _report(ops, services, "d3", "2.0")
    var lifted = lift_by_setter(ops, _farm(), String(WEB), version("3.0"), Named(String("ci")), String("release"))
    assert_true(lifted == Lifted.LIFTED)
    assert_equal(_acks_of(ops), 3)
    assert_equal(len(ops.state().halt_seen_in(_farm(), String(WEB))), 0)
    assert_equal(ops.state().halt_generation_in(_farm(), String(WEB)), UInt64(1))
    var lines = fake.audit()
    var last = lines[len(lines) - 1].copy()
    assert_equal(last.action, "lift_halt")
    assert_equal(last.detail.host_group.value(), "farm")
    _report(ops, services, "d1", "4.0")
    assert_equal(_acks_of(ops), 2)
    var ended = 0
    for i in range(len(fake.audit())):
        if fake.audit()[i].action == "halt_ack_ended":
            ended += 1
            assert_equal(fake.audit()[i].detail.node_id.value(), "d1")
            assert_equal(fake.audit()[i].detail.host_group.value(), "farm")
    assert_equal(ended, 1)
    lifted = lift_by_setter(ops, _farm(), String(WEB), version("5.0"), Named(String("ci")), String("release"))
    assert_true(lifted == Lifted.LIFTED)
    assert_equal(_acks_of(ops), 3)
    assert_equal(ops.state().halt_generation_in(_farm(), String(WEB)), UInt64(2))


# Proves: an acknowledgement another writer ended between the coordinator's look and its change is not ended again: the change
# finds nothing to end, writes nothing and audits no `halt_ack_ended`, and the host's new report is raised.
# Catches: an acknowledgement ended twice (two audit lines for one end), or a change landed that changes nothing.
def test_an_acknowledgement_another_writer_ended_first_is_not_ended_again() raises:
    """An acknowledgement another writer ended first is not ended again."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var services = web_services()
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", String(ARTIFACT_CHANGED))), Health.HEALTHY)
    _ = note(ops, services, Optional[String](), id("d1"), heard, daemon_node(NOW), NOW)
    assert_true(lift_by_ci(ops, String(WEB), version("3.0"), String("release")) == Lifted.LIFTED)
    assert_equal(len(ops.state().halt_acked_in(Optional[GroupName](), String(WEB))), 1)
    var rival = ops.state()
    var marks = rival.marks_in(Optional[GroupName](), String(WEB))
    marks.halt_acked = List[HaltAck]()
    rival.put_marks_in(Optional[GroupName](), String(WEB), marks^)
    ops.interleave(rival^)
    var again = web_says("1.0", Optional[UpdateResult](halting("4.0", String(ARTIFACT_CHANGED))), Health.HEALTHY)
    _ = note(ops, services, Optional[String](), id("d1"), again, daemon_node(NOW), NOW)
    for i in range(len(fake.audit())):
        assert_false(fake.audit()[i].action == "halt_ack_ended")
    assert_equal(ops.state().halt_in(Optional[GroupName](), String(WEB)).value().target, version("4.0"))


# Proves: an operator's halt whose change cannot even begin is refused with the store's error; the halt stands in memory, so
# the service is stopped, and nothing of it is in the backend or the audit.
# Catches: a halt answered as raised though its change never began, or one that leaves the service running.
def test_an_operators_halt_whose_change_cannot_begin_is_refused() raises:
    """An operator's halt whose change cannot begin is refused."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    fake.refuse_begin(store_failure())
    var from_store = False
    var text = String()
    var target = version("2.0")
    try:
        _ = raise_by_operator(ops, String(WEB), target, Named(String("alice")), String("hold"))
    except why:
        from_store = Bool(why.store)
        text = String(why)
    assert_true(from_store)
    assert_true(String("the fake refuses this commit") in text)
    assert_true(Bool(ops.state().halt_in(Optional[GroupName](), String(WEB))))
    assert_false(Bool(fake.ops().services.get(String(WEB))))
    assert_equal(len(fake.audit()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
