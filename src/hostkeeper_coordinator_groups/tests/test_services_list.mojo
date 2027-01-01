# =============================================================================
# test_services_list.mojo -- `Services.List` with holds.
# =============================================================================
#
# Ports `list_services_lists_every_service_in_name_order_with_its_holds` of crates/hostkeeper-coordinator/src/holds_calls_tests.rs
# (the test test_operator_holds.mojo left for the call, which reads the report's `Services.List`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import ListServicesRequest

from hostkeeper_coordinator_groups.assign import list_services
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_assign import (
    DB,
    WEB,
    hold_on,
    scope_fleet,
    scope_host,
    scope_role,
    serviced,
)


# Proves: `Services.List` lists every service in name order with its holds, each under the service it holds, and every hold that
# stands in scope order with its reason, the operator who set it and the time.
# Catches: holds listed under the wrong service, services out of name order, or a hold's fields lost on the way to the message.
def test_list_services_lists_every_service_in_name_order_with_its_holds() raises:
    var world = serviced()
    hold_on(world, WEB, scope_host("d1"))
    hold_on(world, WEB, scope_role("storage"))
    hold_on(world, DB, scope_fleet())

    var listed = list_services(world.rig.c, world.seams, caller(), ListServicesRequest())
    assert_equal(len(listed.services), 2)
    assert_equal(listed.services[0].service, "db")
    assert_equal(listed.services[1].service, "web")
    assert_equal(len(listed.services[0].holds), 1)
    assert_equal(listed.services[0].holds[0].scope.value()._oneof0_case, 3)
    assert_equal(len(listed.services[1].holds), 2)
    for i in range(len(listed.services)):
        assert_equal(len(listed.services[i].hosts), 0)
        assert_equal(len(listed.services[i].min_versions), 0)

    assert_equal(len(listed.holds), 3)
    assert_equal(listed.holds[0].scope.value()._oneof0_case, 1)
    assert_equal(listed.holds[0].scope.value().host.value(), "d1")
    assert_equal(listed.holds[1].scope.value()._oneof0_case, 2)
    assert_equal(listed.holds[1].scope.value().role.value(), "storage")
    assert_equal(listed.holds[2].scope.value()._oneof0_case, 3)
    assert_equal(listed.holds[0].service, WEB)
    assert_equal(listed.holds[1].service, WEB)
    assert_equal(listed.holds[2].service, DB)
    for i in range(len(listed.holds)):
        assert_equal(listed.holds[i].reason, "investigating")
        assert_equal(listed.holds[i].set_by, "operator")
        assert_true(listed.holds[i].set_unix > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
