# =============================================================================
# test_orders.mojo -- the typed orders a heartbeat answer carries, and which one a host is sent next.
# =============================================================================
#
# New behaviour tests of orders.mojo, the port of crates/hostkeeper-coordinator/src/orders.rs, of `Queued::into_order` of
# auto_force.rs and of `hooked` of force_rollback.rs. The Rust asserts them through a coordinator rig (fleet_orders_tests.rs,
# store_orders_tests.rs and the heartbeat tests of the forces), whose heartbeat and reply are the Core's: not ported here, the
# order a host is sent for a heartbeat, over the gRPC and the JSON route; asserted here on `next`, `force_for` and
# `force_orders` over a fleet state and an ops state.
# =============================================================================

from proto_codec import decode_proto

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import Maintain
from hostkeeper_proto.release import Target
from hostkeeper_wire import Heartbeat, OrderId, Outcome, PackageDigest, UpdateResult, Version

from hostkeeper_coordinator_store.force import ForceRecord, ForceTargets
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.registry import Digest, IndexRecord

from hostkeeper_decide.consts import FORCE_ROLLBACK_FEATURE
from hostkeeper_decide.picks import Ordered
from hostkeeper_decide.picks_state import PickEntry
from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import apt_entry, digest, id, role, version

from hostkeeper_coordinator_fleet.auto_queue import Queued
from hostkeeper_coordinator_fleet.clear_record import FEATURE as CLEAR_RECORD_FEATURE
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.orders import (
    ABORT_FEATURE,
    Order,
    force_for,
    force_orders,
    forced,
    hooked,
    install_order_id,
    next,
    standing,
    target_of,
)
from hostkeeper_coordinator_fleet.testing_forces import ForceHost, announce, force_services, forcing_state, withdraw


def _farm() -> List[ForceHost]:
    var hosts = List[ForceHost]()
    hosts.append(ForceHost("d1", "daemon", "1.0"))
    hosts.append(ForceHost("d2", "daemon", "2.0"))
    return hosts^


def _names() -> List[String]:
    var out = List[String]()
    out.append(String("db"))
    out.append(String("web"))
    return out^


def _force(hosts: List[String], include_held: Bool = False) raises -> ForceRecord:
    return ForceRecord(
        version("2.0"),
        7,
        String("because"),
        String("ana"),
        Digest.parse(digest(1)),
        Optional[IndexRecord](),
        3,
        ForceTargets.fleet(),
        include_held,
        hosts.copy(),
    )


def _forcing(hosts: List[String], include_held: Bool = False) raises -> OpsState:
    """An ops state in which `web` stands forced to 2.0 for `hosts`."""
    var out = OpsState()
    var marks = ServiceOps()
    marks.force = Optional[ForceRecord](_force(hosts, include_held))
    _ = out.services.insert(String("web"), marks^)
    return out^


def _one(host: String) -> List[String]:
    var out = List[String]()
    out.append(host.copy())
    return out^


# Proves: the order id of an install names the first 24 digits of the package digest, whole when the text is shorter.
# Catches: an install whose id changes with the rest of the digest, or one cut at the wrong place.
def test_an_install_is_named_for_the_first_24_digits_of_the_package_digest() raises:
    """An install is named for the first 24 digits of the package digest."""
    var made = Digest.parse(String("0123456789abcdef") * 4)
    assert_equal(install_order_id(made), "install-0123456789abcdef01234567")
    assert_equal(len("install-".as_bytes()) + 24, len(install_order_id(made).as_bytes()))


# Proves: each order is the `Order` message of its verb: the id and the try, the service and the terms the verb carries, an
# index digest that is none as the empty text, the halt generation of a force, and an abort and a clear-record at try 1.
# Catches: a verb that carries another verb's field, a digest or a target lost on the way, and an abort sent at the try of
# another order.
def test_each_order_is_the_message_of_its_verb() raises:
    """Each order is the message of its verb."""
    var index = Optional[String](digest(9))
    var target = Optional[Target](decode_proto[Target](List[UInt8]()))
    var update = Order.update("web", version("2.0"), digest(1), index.copy(), "update-a", 3, target.copy()).to_proto()
    assert_equal(update.order_id, "update-a")
    assert_equal(update.try_, UInt64(3))
    assert_equal(update.update.value().service, "web")
    assert_equal(update.update.value().version, "2.0")
    assert_equal(update.update.value().package_digest, digest(1))
    assert_equal(update.update.value().index_digest, digest(9))
    assert_true(Bool(update.update.value().target))
    var rollback = Order.force_rollback("web", version("1.0"), digest(1), Optional[String](), "update-a", 2, Optional[Target]())
    assert_equal(rollback.to_proto().force_rollback.value().version, "1.0")
    assert_equal(rollback.to_proto().force_rollback.value().index_digest, "")
    assert_false(Bool(rollback.to_proto().force_rollback.value().target))
    var force = Order.force("web", version("2.0"), digest(1), index.copy(), 5, "force-4", 6, Optional[Target]()).to_proto()
    assert_equal(force.force.value().halt_generation, UInt64(5))
    assert_equal(force.force.value().package_digest, digest(1))
    assert_equal(force.try_, UInt64(6))
    var install = Order.install("web", version("2.0"), digest(1), index.copy(), "install-a", 1, Optional[Target]()).to_proto()
    assert_equal(install.install.value().index_digest, digest(9))
    var uninstall = Order.uninstall("web", "uninstall-3", 4).to_proto()
    assert_equal(uninstall.uninstall.value().service, "web")
    assert_equal(uninstall.try_, UInt64(4))
    var abort = Order.abort("web", "abort-1").to_proto()
    assert_equal(abort.abort_.value().service, "web")
    assert_equal(abort.try_, UInt64(1))
    var clear = Order.clear_record("web", "clear-1").to_proto()
    assert_equal(clear.clear_record.value().service, "web")
    assert_equal(clear.try_, UInt64(1))
    var maintain = Order.maintain_of(decode_proto[Maintain](List[UInt8]()), "maintain-1", 2).to_proto()
    assert_true(Bool(maintain.maintain))
    assert_equal(maintain.order_id, "maintain-1")
    assert_equal(maintain.try_, UInt64(2))
    assert_false(Bool(maintain.update))


# Proves: the target an order carries is the entry the pick found, read from the JSON text the entry kept; an entry that kept
# none, or text that is no target, carries none.
# Catches: an order that names a target of another entry, or one that fails the heartbeat for an entry it cannot read.
def test_the_target_of_an_order_is_the_entry_the_pick_found() raises:
    """The target of an order is the entry the pick found."""
    var entry = PickEntry(String("apt"), digest(1))
    assert_false(Bool(target_of(entry)))
    entry.target_json = String('{"installer": "apt", "digest": "', digest(1), '", "bytes": "10"}')
    var read = target_of(entry).value().copy()
    assert_equal(read.installer, "apt")
    assert_equal(read.digest, digest(1))
    assert_equal(read.bytes, UInt64(10))
    entry.target_json = String("[1, 2")
    assert_false(Bool(target_of(entry)))


# Proves: a force the coordinator queued for itself is the force order of its service at the try asked: the version, the
# package digest, the index digest, the halt generation and the order id it was queued with.
# Catches: a queued force sent with the digest or the halt generation of another.
def test_a_queued_force_becomes_the_force_order_of_its_service() raises:
    """A queued force becomes the force order of its service."""
    var ordered = Ordered(PackageDigest.parse(digest(1)).value().copy(), PackageDigest.parse(digest(2)), apt_entry(1))
    var queued = Queued(version("2.0"), ordered^, 4, String("repair-9"))
    var made = forced(queued, String("web"), 3).to_proto()
    assert_equal(made.order_id, "repair-9")
    assert_equal(made.try_, UInt64(3))
    assert_equal(made.force.value().service, "web")
    assert_equal(made.force.value().version, "2.0")
    assert_equal(made.force.value().package_digest, digest(1))
    assert_equal(made.force.value().index_digest, digest(2))
    assert_equal(made.force.value().halt_generation, UInt64(4))


# Proves: an `update` to a version below the one the host runs is the `force_rollback` of the same terms for a daemon that
# announced `force-rollback-v1`, and stays an update for one that did not, for a version not below, and for any other order.
# Catches: an update the daemon refuses `below_running` sent where a rollback is taken, and a rollback sent to a daemon that
# does not know the verb.
def test_an_update_below_the_running_version_is_hooked_as_a_force_rollback() raises:
    """An update below the running version is hooked as a force rollback."""
    var state = forcing_state(_farm(), "2.0")
    var below = Order.update("web", version("1.0"), digest(1), Optional[String](), "update-a", 2, Optional[Target]())
    withdraw(state, "d2", String(FORCE_ROLLBACK_FEATURE))
    assert_equal(hooked(below, state.fleet, id("d2")).kind, Order.UPDATE)
    announce(state, "d2", String(FORCE_ROLLBACK_FEATURE))
    var rolled = hooked(below, state.fleet, id("d2"))
    assert_equal(rolled.kind, Order.FORCE_ROLLBACK)
    assert_equal(rolled.order_id, "update-a")
    assert_equal(rolled.order_try, UInt64(2))
    assert_equal(rolled.digest, digest(1))
    var level = Order.update("web", version("2.0"), digest(1), Optional[String](), "update-a", 2, Optional[Target]())
    assert_equal(hooked(level, state.fleet, id("d2")).kind, Order.UPDATE)
    var other = Order.abort("web", "abort-1")
    assert_equal(hooked(other, state.fleet, id("d2")).kind, Order.ABORT)


# Proves: the standing force of a service is its own while the coordinator holds no groups, none for a service in a mode that
# has groups but is no group's, and none for a service with no force.
# Catches: a force of a service taken for another's, or one read in a mode that keeps them on the groups.
def test_the_standing_force_is_the_services_own_outside_group_mode() raises:
    """The standing force is the service's own outside group mode."""
    var state = forcing_state(_farm(), "2.0")
    var ops = _forcing(_one("d1"))
    var services = force_services()
    assert_equal(standing(state.fleet, ops, services, "web").value().order_id(), "force-7")
    assert_false(Bool(standing(state.fleet, ops, services, "db")))
    assert_false(Bool(standing(state.fleet, OpsState(), services, "web")))


# Proves: a force orders the hosts it names that are not settled at its version, not running it, not reported a verdict of
# its order id and not held (unless it included held pairs), each at the next try; and a host it does not name, a host the
# fleet has no word of, and a host settled at the version are ordered nothing.
# Catches: a force sent again to a host that took it, sent to a host it does not name, or sent past a hold.
def test_a_standing_force_orders_the_hosts_it_names_until_they_are_settled() raises:
    """A standing force orders the hosts it names until they are settled."""
    var state = forcing_state(_farm(), "2.0")
    var services = force_services()
    var ops = _forcing(_one("d1"))
    var sent = force_for(state.fleet, "web", standing(state.fleet, ops, services, "web").value(), id("d1")).value().copy()
    assert_equal(sent.kind, Order.FORCE)
    assert_equal(sent.order_id, "force-7")
    assert_equal(sent.version.value().as_str(), "2.0")
    assert_equal(len(sent.digest.as_bytes()), 64)
    assert_equal(sent.halt_generation, UInt64(3))
    assert_true(force_orders(state.fleet, ops, services, "web", id("d1")))
    # A host the force does not name, and one the fleet has no word of.
    assert_false(force_orders(state.fleet, ops, services, "web", id("d2")))
    assert_false(force_orders(state.fleet, ops, services, "web", id("nobody")))
    # A host already settled at the version is not ordered.
    var both = List[String]()
    both.append(String("d1"))
    both.append(String("d2"))
    var settled = _forcing(both^)
    assert_false(force_orders(state.fleet, settled, services, "web", id("d2")))
    assert_true(force_orders(state.fleet, settled, services, "web", id("d1")))
    # A host that reported a verdict of the force's order id is not ordered again.
    state.record_in(String("web"), id("d1"), role("daemon"), _reported(state, "force-7"), 2000)
    assert_false(force_orders(state.fleet, ops, services, "web", id("d1")))


def _reported(state: FleetState, order_id: String) raises -> Heartbeat:
    """The last heartbeat of `web` from d1, with a failed last update that carries `order_id`."""
    var beat = state.fleet.get_in(String("web"), id("d1")).value().beat.copy()
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.order_id = OrderId.parse(order_id)
    beat.last_update = Optional[UpdateResult](report^)
    return beat^


# Proves: the next order a host is sent is, in this order, the abort an operator queued (to a daemon that announced `abort-v1`),
# the clear-record queued (to one that announced `clear-record-v1`), the force the coordinator queued for itself and then the
# standing force of an operator; each queued one once; and a daemon that did not announce `forced-v1` is sent no force.
# Catches: an operator's force sent before the abort that stops the update it would replace, a queued order sent twice, and a
# force sent to a daemon that cannot take it.
def test_the_next_order_is_an_abort_a_clear_record_a_queued_force_then_a_standing_one() raises:
    """The next order is an abort, a clear-record, a queued force, then a standing one."""
    var state = forcing_state(_farm(), "2.0")
    var services = force_services()
    var ops = _forcing(_one("d1"))
    var host = id("d1")
    assert_equal(next(state, ops, host, services, _names()).value().kind, Order.FORCE)

    state.queue_abort(host, "web", String("abort-1"))
    assert_equal(next(state, ops, host, services, _names()).value().kind, Order.FORCE)
    announce(state, "d1", String(ABORT_FEATURE))
    var aborted = next(state, ops, host, services, _names()).value().copy()
    assert_equal(aborted.kind, Order.ABORT)
    assert_equal(aborted.order_id, "abort-1")
    assert_equal(next(state, ops, host, services, _names()).value().kind, Order.FORCE)

    state.clear_records.queue(host, "web", String("clear-1"))
    assert_equal(next(state, ops, host, services, _names()).value().kind, Order.FORCE)
    announce(state, "d1", String(CLEAR_RECORD_FEATURE))
    assert_equal(next(state, ops, host, services, _names()).value().kind, Order.CLEAR_RECORD)
    assert_equal(next(state, ops, host, services, _names()).value().kind, Order.FORCE)

    var ordered = Ordered(PackageDigest.parse(digest(1)).value().copy(), Optional[PackageDigest](), apt_entry(1))
    state.autos.push(host, "web", Queued(version("2.0"), ordered^, 0, String("repair-3")))
    var repair = next(state, ops, host, services, _names()).value().copy()
    assert_equal(repair.order_id, "repair-3")
    assert_equal(next(state, ops, host, services, _names()).value().order_id, "force-7")

    withdraw(state, "d1", String("forced-v1"))
    assert_false(Bool(next(state, ops, host, services, _names())))
    assert_false(Bool(next(state, OpsState(), id("d2"), services, _names())))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
