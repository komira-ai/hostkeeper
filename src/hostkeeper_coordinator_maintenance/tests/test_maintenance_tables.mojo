# =============================================================================
# test_maintenance_tables.mojo -- the maintenance table and the policy of each host group (maintenance_tables.mojo).
# =============================================================================
#
# New (the Rust reads `Coordinator::group_policy` in each call; its tests are the ones of the rows that use it): a group the desired
# state holds is read with its settings, a group it does not hold and a host in no group are read with every default.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_store.policy import Policy
from hostkeeper_coordinator_store.policy_maintenance import Maintenance

from hostkeeper_coordinator_xcode.testing_service import Farm

from hostkeeper_coordinator_maintenance.maintenance_tables import group_policies, group_tables, policy_of, table_of


# Proves: the table of each group the desired state holds is read by its name, with the settings it was put with; a group not named
# and the group of no name read every default; the policy of a group is the whole policy, the default for a group not named.
# Catches: a group read with another group's table, or a host in no group read with none at all.
def test_each_group_is_read_with_its_own_table_and_an_unknown_group_with_the_defaults() raises:
    var farm = Farm()
    farm.group_keeping("alpha", 2)
    farm.group_keeping("beta", 0)
    var tables = group_tables(farm.world.rig.c.core)
    assert_equal(len(tables), 2)
    assert_equal(table_of(tables, "alpha").xcode_keep, 2)
    assert_equal(table_of(tables, "beta").xcode_keep, 0)
    assert_true(table_of(tables, "gamma") == Maintenance())
    assert_true(table_of(tables, "") == Maintenance())

    var policies = group_policies(farm.world.rig.c.core)
    assert_equal(len(policies), 2)
    assert_equal(policy_of(policies, "alpha").maintenance.xcode_keep, 2)
    assert_true(policy_of(policies, "gamma") == Policy())
    assert_true(policy_of(SMap[Policy](), "alpha") == Policy())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
