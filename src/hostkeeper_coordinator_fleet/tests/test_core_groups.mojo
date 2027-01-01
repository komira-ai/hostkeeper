# =============================================================================
# test_core_groups.mojo -- the fleet the coordinator refreshes over the marks of host groups (core.mojo, `keep_releases`).
# =============================================================================
#
# A new test of what the coordinator reads each time it locks the fleet, apart from test_core.mojo so that each file runs well
# inside the coverage run's time: the standing force of a host group.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_fleet.group_force import force_in_groups
from hostkeeper_coordinator_fleet.testing import Rig
from hostkeeper_coordinator_fleet.testing_forces import NOW, fleet_request, operator
from hostkeeper_coordinator_fleet.testing_groups import PACKAGE, both_groups, group_rig, group_state


def _refresh(mut rig: Rig) raises:
    """Locks the fleet, which refreshes the marks and the releases its picks read from the stores, and lets it go."""
    rig.core.lock_fleet(rig.seams)
    rig.core.unlock_fleet()


# Proves: after an operator forced a package in the host groups, the standing force of each group is in the marks the coordinator
# reads, and locking the fleet over those marks (which reads the release of every group's desired and forced version) leaves
# the fleet's picks and the stores as they were.
# Catches: a group's force the coordinator's refresh of the fleet cannot read past, or one that changes the stores.
def test_a_force_in_the_host_groups_stands_in_the_marks_the_fleet_is_refreshed_over() raises:
    """A force in the host groups stands in the marks the fleet is refreshed over."""
    var rig = group_rig()
    _refresh(rig)
    var state = group_state(_hosts(), "2.5.0")
    _ = force_in_groups(
        operator("alice"),
        rig.core.ops,
        rig.core.desired,
        both_groups(),
        state,
        fleet_request(PACKAGE, "2.5.0", PACKAGE),
        NOW,
    )
    var groups = rig.core.ops.state().host_groups.groups.copy()
    assert_equal(len(groups), 2)
    for i in range(len(groups)):
        var marks = groups.value_at(i).get(String(PACKAGE))
        assert_true(Bool(marks))
        assert_true(Bool(marks.value().force))
    var commits = rig.fake.commits()
    _refresh(rig)
    assert_equal(rig.fake.commits(), commits)


def _hosts() -> List[Tuple[String, String]]:
    """The hosts of the two groups: one of `barn` and two of `farm`."""
    var out = List[Tuple[String, String]]()
    out.append(("b1", "barn"))
    out.append(("f1", "farm"))
    out.append(("f2", "farm"))
    return out^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
