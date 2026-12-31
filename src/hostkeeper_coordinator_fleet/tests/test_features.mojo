# =============================================================================
# test_features.mojo -- the features this coordinator advertises, and the fields each gates.
# =============================================================================
#
# Ports the checks of crates/hostkeeper-coordinator/src/features.rs that the Rust crate makes in other test files:
# order_terms_tests.rs (`an_order_v1_agent_is_sent_the_terms_of_the_order_as_exact_bytes`: the three terms are sent to an
# agent that agreed `order-v1` and to no other) and grpc/tests/ssh_offer.rs (the `offered` checks at its end), with new
# behaviour tests of the lists and of `sends`.
#
# Not ported: http_tests/features.rs, force_tests.rs and membership_tests.rs read `FEATURES` while they drive the HTTP
# and gRPC routes through the coordinator's rig, which is a later step's; the exact bytes of the answers there are theirs.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import ORDER_FEATURE

from hostkeeper_coordinator_fleet.features import FEATURES, GATED_FIELDS, OFFERED, offered, sends


def _has(names: List[String], name: String) -> Bool:
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False


# Proves: the three terms of an order go to an agent that agreed `order-v1` and to no other (none announced, or another
# feature agreed), and `order-v1` is advertised.
# Catches: an order's id, try or digest sent to an agent that would refuse the field it does not know.
def test_an_order_v1_agent_is_sent_the_terms_of_the_order() raises:
    """An `order-v1` agent is sent the terms of the order."""
    assert_true(_has(FEATURES(), String(ORDER_FEATURE)))
    var agreed = List[String]()
    agreed.append(String(ORDER_FEATURE))
    var fields = List[String]()
    fields.append("order_id")
    fields.append("order_try")
    fields.append("package_digest")
    for i in range(len(fields)):
        assert_true(sends(fields[i], Optional[List[String]](agreed.copy())), fields[i])
        assert_false(sends(fields[i], Optional[List[String]]()), fields[i])
    var other = List[String]()
    other.append("halt-v1")
    assert_false(sends("order_id", Optional[List[String]](other^)))


# Proves: `ssh-v1` is offered only while the coordinator holds an SSH user CA, the other offered features always, and a
# feature that is not on the list never.
# Catches: an `ssh-v1` offered to a daemon that is then sent no access, and an unlisted feature offered.
def test_ssh_is_offered_only_with_the_ca() raises:
    """`ssh-v1` is offered only with the CA."""
    assert_true(offered("ssh-v1", True))
    assert_false(offered("ssh-v1", False))
    assert_true(offered("maintenance-v1", False))
    assert_true(offered("force-rollback-v1", False))
    assert_true(offered("host-health-v1", False))
    assert_false(offered("halt-v1", True))


# Proves: the features are advertised in the order the Rust lists them, each once, and every offered one is advertised.
# Catches: a feature dropped from the list, a name misspelled (an agent never agrees it), or offered but not advertised.
def test_the_features_are_listed_in_the_order_the_rust_lists_them() raises:
    """The features are listed in the order the Rust lists them."""
    var names = FEATURES()
    var want = List[String]()
    want.append("deferred-v1")
    want.append("halt-v1")
    want.append("heartbeat-v2")
    want.append("forced-v1")
    want.append("force-rollback-v1")
    want.append("order-v1")
    want.append("verdict-acks-v1")
    want.append("grpc-v1")
    want.append("target-v1")
    want.append("repositories-v1")
    want.append("facts-v1")
    want.append("operator-keys-v1")
    want.append("ssh-v1")
    want.append("prerequisites-v1")
    want.append("maintenance-v1")
    want.append("host-health-v1")
    assert_true(names == want)
    var offers = OFFERED()
    for i in range(len(offers)):
        assert_true(_has(names, offers[i]), offers[i])
    assert_equal(len(offers), 4)


# Proves: each gated field is gated by the feature the Rust names, a field that is not listed goes to every agent, and an
# agent that agreed the feature of one field is not sent another's.
# Catches: a field gated by the wrong feature, and a field left ungated that an older agent refuses.
def test_each_gated_field_goes_only_with_its_feature() raises:
    """Each gated field goes only with its feature."""
    var gated = GATED_FIELDS()
    assert_equal(len(gated), 6)
    for i in range(len(gated)):
        var agreed = List[String]()
        agreed.append(gated[i].feature.copy())
        assert_true(sends(gated[i].field, Optional[List[String]](agreed^)), gated[i].field)
        assert_false(sends(gated[i].field, Optional[List[String]]()), gated[i].field)
    assert_true(sends("reply", Optional[List[String]]()))
    var acks = List[String]()
    acks.append("verdict-acks-v1")
    assert_true(sends("acks", Optional[List[String]](acks.copy())))
    assert_false(sends("halts", Optional[List[String]](acks^)))
    var health = List[String]()
    health.append("host-health-v1")
    assert_true(sends("health_written", Optional[List[String]](health^)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
