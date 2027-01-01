# =============================================================================
# test_order_terms.mojo -- the terms of the update the coordinator orders.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/order_terms_tests.rs: the_order_id_names_the_update and
# terms_join_the_id_the_try_and_the_registered_digest.
#
# Not ported: the rest of the file, which asks a coordinator rig for the heartbeat answers that carry the terms (over the JSON
# and the gRPC route, for a daemon of each feature set) and the audit of the order; they belong to the Core's tests. Added,
# the typed `Update` order `typed` makes from a reply and the terms.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.release import Target
from hostkeeper_wire import OrderId, ServiceReply

from hostkeeper_coordinator_store.registry import Digest

from hostkeeper_decide.testing import digest, version

from hostkeeper_coordinator_fleet.order_terms import Terms, order_id_text, terms, typed
from hostkeeper_coordinator_fleet.orders import Order

comptime WEB_ORDER: StaticString = "update-33e0fe2c5f9ee4b0e0ab882467d70d38"


# Proves: the order id is a function of the service and the version alone: the same text for the same pair, another for another
# service or another version, and a text the wire reads as an order id.
# Catches: an id that changes between runs or hosts, and one that ignores the service or the version.
def test_the_order_id_names_the_update() raises:
    """The order id names the update."""
    assert_equal(order_id_text("web", version("2.0")), String(WEB_ORDER))
    assert_true(order_id_text("db", version("2.0")) != String(WEB_ORDER))
    assert_true(order_id_text("web", version("2.1")) != String(WEB_ORDER))
    assert_true(Bool(OrderId.parse(order_id_text("web", version("2.0")))))


# Proves: the terms carry the registered digest, the id and the try together, and the index digest registered with the package.
# Catches: a digest or id lost in the assembly.
def test_terms_join_the_id_the_try_and_the_registered_digest() raises:
    """The terms join the id, the try and the registered digest."""
    var made = terms("web", version("2.0"), Digest.parse(digest(7)), Optional[Digest](), 3).value().copy()
    assert_equal(made.order_id.as_str(), String(WEB_ORDER))
    assert_equal(made.order_try, UInt64(3))
    assert_equal(made.package_digest.as_str(), digest(7))
    assert_false(Bool(made.index_digest))
    var indexed = terms("web", version("2.0"), Digest.parse(digest(7)), Optional[Digest](Digest.parse(digest(8))), 1).value().copy()
    assert_equal(indexed.index_digest.value().as_str(), digest(8))


# Proves: a reply that names a service and terms make the `Update` order of them, with the target given; a reply of nothing, an
# update of the legacy service (no service) and a reply with no terms make none.
# Catches: an order made for the legacy service's update, which carries no service, or one made without the terms.
def test_a_reply_that_names_a_service_and_terms_make_the_typed_update() raises:
    """A reply that names a service and terms make the typed update."""
    var made = terms("web", version("2.0"), Digest.parse(digest(7)), Optional[Digest](Digest.parse(digest(8))), 3)
    var reply = ServiceReply.update(Optional[String]("web"), version("2.0"))
    var order = typed(reply, made, Optional[Target]()).value().copy()
    assert_equal(order.kind, Order.UPDATE)
    assert_equal(order.service, "web")
    assert_equal(order.version.value().as_str(), "2.0")
    assert_equal(order.digest, digest(7))
    assert_equal(order.index_digest.value(), digest(8))
    assert_equal(order.order_id, String(WEB_ORDER))
    assert_equal(order.order_try, UInt64(3))
    assert_false(Bool(typed(ServiceReply.nothing(), made, Optional[Target]())))
    assert_false(Bool(typed(ServiceReply.update(Optional[String](), version("2.0")), made, Optional[Target]())))
    assert_false(Bool(typed(reply, Optional[Terms](), Optional[Target]())))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
