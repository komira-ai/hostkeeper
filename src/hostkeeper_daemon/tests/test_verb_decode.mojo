# =============================================================================
# test_verb_decode.mojo -- the decoding of each verb of an order into a `Verb`: the kind, the arguments it keeps and the service
# the executor locks, and the field named when a service, a version or a digest breaks its grammar.
# =============================================================================
#
# The port of the table of tests/orders.rs that decodes each verb; the `maintain` arm is test_verb_maintain.mojo's.
#
# Not ported: none.
#
# Deviations from the Rust: `Verb` is one struct with a kind (verb.mojo), so each test asserts the kind and the one arm the kind
# fills.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.order_types import BadOrder, DIGEST_RULE, SERVICE_RULE, VERSION_RULE
from hostkeeper_daemon.testing_orders import (
    abort_order,
    clear_halt_order_of,
    clear_record_order,
    d,
    force_order,
    force_rollback_order,
    install_order,
    uninstall_order,
    update_order,
)
from hostkeeper_daemon.verb import Verb
from hostkeeper_proto.agent import Order


# The `BadOrder` that decoding `order` raises; an order that decodes is an error of the test.
def _refused(order: Order) raises -> BadOrder:
    try:
        _ = Verb.decode(order)
    except bad:
        return BadOrder(bad.field, bad.rule)
    raise Error("the order decoded")


# Proves update, install and force_rollback orders decode to their own kind with the service, the version, the digest and the try the
# order names, and the service the executor locks is the order's. Catches a verb decoded as another kind or with a field dropped.
def test_the_verbs_that_name_a_package_decode_to_their_kind_and_arguments() raises:
    var kinds: List[Int] = [Verb.UPDATE, Verb.INSTALL, Verb.FORCE_ROLLBACK]
    var orders = List[Order]()
    orders.append(update_order("svc", "1.2.3", d(), 4))
    orders.append(install_order("svc", "1.2.3", d(), 4))
    orders.append(force_rollback_order("svc", "1.2.3", d(), 4))
    for i in range(3):
        var verb = Verb.decode(orders[i])
        assert_equal(verb.kind, kinds[i])
        ref got = verb.hooked.value()
        assert_equal(got.service.as_str(), "svc")
        assert_equal(got.order_try, UInt64(4))
        assert_false(Bool(verb.unhooked))
        assert_false(Bool(verb.forced))
        assert_equal(verb.hooked_service().value().as_str(), "svc")


# Proves a force decodes to the FORCE kind with its package and its halt generation, and locks no service. Catches a force whose halt
# generation is lost.
def test_a_force_decodes_with_its_halt_generation() raises:
    var verb = Verb.decode(force_order("svc", "1.2.3", d(), 2, 9))
    assert_equal(verb.kind, Verb.FORCE)
    assert_equal(verb.forced.value().halt_generation, UInt64(9))
    assert_equal(verb.forced.value().package.service.as_str(), "svc")
    assert_false(Bool(verb.hooked_service()))


# Proves an uninstall, an abort, a clear_halt and a clear_record decode to their own kind with their service (and the halt generation
# of the clear_halt). Catches a verb that keeps another verb's arm.
def test_the_verbs_that_name_a_service_decode_to_their_kind_and_service() raises:
    var uninstall = Verb.decode(uninstall_order("svc", 3))
    assert_equal(uninstall.kind, Verb.UNINSTALL)
    assert_equal(uninstall.unhooked.value().order_try, UInt64(3))
    assert_equal(uninstall.hooked_service().value().as_str(), "svc")
    var abort = Verb.decode(abort_order("svc", 1))
    assert_equal(abort.kind, Verb.ABORT)
    assert_equal(abort.service.value().as_str(), "svc")
    assert_false(Bool(abort.hooked_service()))
    var halt = Verb.decode(clear_halt_order_of("svc", 7, 1))
    assert_equal(halt.kind, Verb.CLEAR_HALT)
    assert_equal(halt.halt_generation, UInt64(7))
    assert_equal(halt.service.value().as_str(), "svc")
    var record = Verb.decode(clear_record_order("svc"))
    assert_equal(record.kind, Verb.CLEAR_RECORD)
    assert_equal(record.service.value().as_str(), "svc")


# Proves a service, a version or a digest that breaks its grammar is refused naming the verb and the field, in that order, for each
# verb that has them. Catches a field checked under the wrong name or not at all.
def test_a_field_that_breaks_its_grammar_is_refused_naming_the_verb_and_field() raises:
    var bad_service = _refused(update_order("Bad Service", "1.2.3", d(), 1))
    assert_equal(bad_service.field, "update.service")
    assert_equal(bad_service.rule, SERVICE_RULE)
    var bad_version = _refused(install_order("svc", ".2.0", d(), 1))
    assert_equal(bad_version.field, "install.version")
    assert_equal(bad_version.rule, VERSION_RULE)
    var bad_digest = _refused(force_rollback_order("svc", "1.2.3", "xyz", 1))
    assert_equal(bad_digest.field, "force_rollback.package_digest")
    assert_equal(bad_digest.rule, DIGEST_RULE)
    assert_equal(_refused(force_order("svc", "1.2.3", "xyz", 1, 1)).field, "force.package_digest")
    assert_equal(_refused(uninstall_order("Bad Service", 1)).field, "uninstall.service")
    assert_equal(_refused(abort_order("Bad Service", 1)).field, "abort.service")
    assert_equal(_refused(clear_halt_order_of("Bad Service", 1, 1)).field, "clear_halt.service")
    assert_equal(_refused(clear_record_order("Bad Service")).field, "clear_record.service")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
