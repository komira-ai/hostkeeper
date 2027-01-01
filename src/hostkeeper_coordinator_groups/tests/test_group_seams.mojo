# =============================================================================
# test_group_seams.mojo -- the fleet's seams over the groups, for a host the groups do not place.
# =============================================================================
#
# Ports no Rust test by name: the Rust `Coordinator` reads the group of a host from its record in the decision; these tests state
# what that read answers for a host in no group and for a record that cannot be read.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_coordinator_groups.testing_host_groups import SELF, World, packages_of


def _on(*specs: String) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    for spec in specs:
        var at = String(spec).find("@").or_else(-1)
        out.append((String(String(spec)[byte = 0:at]), String(String(spec)[byte = at + 1 :])))
    return out^


def _farm() raises -> World:
    """The group `alpha`, which lists `svc` at 2.0, and the host `a1` in it."""
    var world = World()
    _ = world.put("alpha", packages_of(SELF, "svc"))
    world.host("a1", "alpha")
    world.deploy("", "svc", "2.0", 1)
    return world^


# Proves: where groups place the packages, a host that is enrolled in no group is ordered nothing, whatever the groups want, and a
# host in a group still is ordered its update.
# Catches: a host no group places that is decided by another group's plans, or by the file of the coordinator.
def test_a_host_in_no_group_is_ordered_nothing_where_groups_place_the_packages() raises:
    var world = _farm()
    world.enroll("x1")
    assert_equal(world.told("x1", _on("svc@1.0")), "")
    assert_equal(world.told("a1", _on("svc@1.0")), "update svc")


# Proves: a host whose record cannot be read is ordered nothing at that heartbeat, as a host in no group is, and is ordered its
# update once the record reads again.
# Catches: a lost enrollment store that decides a host by a group it did not read.
def test_a_host_whose_record_cannot_be_read_is_ordered_nothing() raises:
    var world = _farm()
    world.enrolled.break_reads()
    assert_equal(world.told("a1", _on("svc@1.0")), "")
    world.enrolled.mend()
    assert_equal(world.told("a1", _on("svc@1.0")), "update svc")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
