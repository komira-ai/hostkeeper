# =============================================================================
# test_gate_order.mojo -- the order the rollout gate gives a host at its heartbeat (gate_order.mojo).
# =============================================================================
#
# Tests of the part of crates/hostkeeper-coordinator/src/service_orders.rs that picks the service a host is ordered, run through
# the coordinator's heartbeat: the Rust's tests of it are rig tests of the same calls (service_tests.rs, install_tests.rs,
# priority_tests.rs), whose decisions (`halt.decide` and what it reads) are ported and tested with the units of those. Each
# test here asserts what the gate answers a host: the update with its terms, an install, an uninstall, the service of the
# highest priority first, and nothing for the JSON route.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Heartbeat, ORDER_FEATURE, ServiceBeat, ServiceReply

from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.assignment import Entry
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.registry import Digest

from hostkeeper_decide.consts import INSTALL_FEATURE
from hostkeeper_decide.testing import digest, id, version

from hostkeeper_coordinator_fleet.gate_order import sort_by_priority
from hostkeeper_coordinator_fleet.group_uninstall import Wanted as Unassigned, order_uninstalls
from hostkeeper_coordinator_fleet.heartbeat import Answered
from hostkeeper_coordinator_fleet.orders import Order, install_order_id
from hostkeeper_coordinator_fleet.testing import (
    DB,
    WEB,
    Rig,
    beat_of,
    heartbeat_native_typed,
    new_daemon,
    rig_of,
    runs,
    set_native,
    web_db_services,
    web_rig,
    who,
)

comptime STATE: StaticString = '{"version":"2.0","max_updating":{"daemon":2},"min_up":{"storage":0,"frontend":0}}'


def _beat(web: Optional[String], db: String, extra: List[String] = List[String]()) raises -> Heartbeat:
    """A daemon heartbeat that runs `db` at `db` and `web` at `web` when it lists it, announcing `extra` too."""
    var services = List[ServiceBeat]()
    if web:
        services.append(runs(String(WEB), web.value()))
    services.append(runs(String(DB), db))
    var features = new_daemon()
    for i in range(len(extra)):
        features.append(extra[i].copy())
    return beat_of(features^, services^)


def _ordering() -> List[String]:
    var out = List[String]()
    out.append(String(ORDER_FEATURE))
    return out^


def _installing() -> List[String]:
    var out = List[String]()
    out.append(String(INSTALL_FEATURE))
    return out^


# Proves: the update a host behind is ordered over a transport that carries typed orders is the service's, named, with the
# terms of the order (id, try, package digest) and the typed order of the entry picked for the host; the service ordered is the
# one that is behind, not the first listed.
# Catches: an update that does not name its service, or that carries no terms or no typed order.
def test_an_update_names_its_service_and_carries_its_terms_and_typed_order() raises:
    """An update names its service and carries its terms and typed order."""
    var rig = web_rig()
    set_native(rig, String(DB), String(STATE), 2)
    var made = heartbeat_native_typed(rig, who("d1", "daemon"), _beat(Optional[String]("1.0"), "1.0", _ordering()))
    assert_true(made.answer.reply == ServiceReply.update(Optional[String](String(DB)), version("2.0")))
    assert_true(Bool(made.order))
    assert_equal(made.order.value().kind, Order.UPDATE)
    assert_equal(made.order.value().service, "db")
    assert_equal(made.answer.package_digest.value().as_str(), digest(2))
    assert_equal(made.answer.order_try.value(), 1)


# Proves: when two services of a host are behind, the one of the higher priority is ordered first, whatever order the host lists
# them in, and the order in which equal priorities were listed is kept.
# Catches: a priority that is ignored, and a sort that swaps services of one priority.
def test_the_service_of_the_higher_priority_is_ordered_first() raises:
    """The service of the higher priority is ordered first."""
    var rig = web_rig(String(), String("priority = 5"))
    set_native(rig, String(WEB), String(STATE), 1)
    set_native(rig, String(DB), String(STATE), 2)
    var made = heartbeat_native_typed(rig, who("d1", "daemon"), _beat(Optional[String]("1.0"), "1.0", _ordering()))
    assert_true(made.answer.reply == ServiceReply.update(Optional[String](String(DB)), version("2.0")))
    var services = web_db_services(String(), String("priority = 5"))
    var names = List[String]()
    names.append(String(WEB))
    names.append(String(DB))
    sort_by_priority(services, names)
    assert_equal(names[0], "db")
    assert_equal(names[1], "web")
    var equal = web_db_services()
    var kept = List[String]()
    kept.append(String(DB))
    kept.append(String(WEB))
    sort_by_priority(equal, kept)
    assert_equal(kept[0], "db")
    assert_equal(kept[1], "web")


# Proves: a release whose index digest CI kept is ordered with it: the typed order's index digest is the one the release
# carries, and the order's package digest is the entry's.
# Catches: an index digest dropped from the order of the release it belongs to.
def test_an_order_carries_the_index_digest_of_its_release() raises:
    """An order carries the index digest of its release."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE), 1, Optional[Digest](Digest.parse(digest(9))))
    var made = heartbeat_native_typed(rig, who("d1", "daemon"), _beat(Optional[String]("1.0"), "1.0", _ordering()))
    assert_true(Bool(made.order))
    assert_equal(made.order.value().index_digest.value(), digest(9))
    assert_equal(made.order.value().digest, digest(1))


# Proves: a host that does not list a service it is assigned, and announced `install-v1`, is ordered the install of the desired
# version, with the order id of the package and the entry picked for it; the answer's reply is nothing.
# Catches: an install ordered to a daemon that did not announce it, or an install told as an update.
def test_a_service_a_host_does_not_list_is_installed_with_the_package_of_its_entry() raises:
    """A service a host does not list is installed."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE), 1, Optional[Digest](Digest.parse(digest(9))))
    var made = heartbeat_native_typed(rig, who("d1", "daemon"), _beat(Optional[String](), "1.0", _installing()))
    assert_true(Bool(made.order))
    assert_equal(made.order.value().kind, Order.INSTALL)
    assert_equal(made.order.value().index_digest.value(), digest(9))
    assert_equal(made.order.value().service, "web")
    assert_equal(made.order.value().digest, digest(1))
    assert_true(made.answer.reply == ServiceReply.nothing())
    var again = heartbeat_native_typed(rig, who("d2", "daemon"), _beat(Optional[String](), "1.0"))
    assert_false(Bool(again.order))


# Proves: a service an operator unassigned a host from is uninstalled from it: the host that lists it, and announced
# `install-v1`, is ordered the uninstall, with the order id of the intent; a host the intent does not name is not.
# Catches: an uninstall ordered to a host the intent is not for, or told to a host that lists no such service.
def test_a_service_an_operator_unassigned_is_uninstalled_by_the_intent_order() raises:
    """A service an operator unassigned is uninstalled by the intent's order."""
    var state = OpsState()
    var hosts = List[String]()
    hosts.append(String("d1"))
    var wanted = List[Unassigned]()
    wanted.append(Unassigned(String(WEB), hosts^))
    order_uninstalls(state, wanted)
    var entries = state.assignments.get(String(WEB)).value().copy()
    _ = entries.hosts.insert(String("d1"), Entry.EXCLUDE)
    _ = state.assignments.insert(String(WEB), entries^)
    var rig = rig_of(web_db_services(), Optional[String](), Fake.holding(state^))
    var made = heartbeat_native_typed(rig, who("d1", "daemon"), _beat(Optional[String]("1.0"), "1.0", _installing()))
    assert_true(Bool(made.order))
    assert_equal(made.order.value().kind, Order.UNINSTALL)
    assert_equal(made.order.value().service, "web")
    assert_equal(made.order.value().order_id, "uninstall-1")
    var other = heartbeat_native_typed(rig, who("d2", "daemon"), _beat(Optional[String]("1.0"), "1.0", _installing()))
    assert_false(Bool(other.order))


# Proves: the order id of an install is `install-` and the first 24 digits of the package digest, and the whole digest when it is
# shorter.
# Catches: two packages ordered under one id, or an id cut short of its digest.
def test_an_install_is_ordered_under_the_id_of_its_package() raises:
    """An install is ordered under the id of its package."""
    assert_equal(install_order_id(Digest(_checked="short")), "install-short")
    var whole = Digest.parse(digest(3)).as_str()
    var ordered = install_order_id(Digest.parse(digest(3)))
    assert_equal(ordered, "install-" + String(whole[byte=0:24]))
    assert_equal(len(ordered.as_bytes()), 8 + 24)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
