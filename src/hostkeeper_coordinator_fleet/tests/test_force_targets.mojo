# =============================================================================
# test_force_targets.mojo -- the targets of a force request, and the refusals of a force that was not written.
# =============================================================================
#
# The port of the behaviour crates/hostkeeper-coordinator/src/group_force_tests.rs asserts of the refusal of a write, and of the
# targets of a request that crates/hostkeeper-coordinator/src/force_targets_tests.rs asserts of `targets_of`. Ported as
# `test_<rust_name>`: a_failed_write_of_a_force_is_a_conflict_or_a_store_failure (group_force_tests.rs).
#
# The targets are asserted on `targets_of` itself, under descriptive names (force_targets_tests.rs asserts them through a
# coordinator's `force`): the fleet confirmation, the role name, the sorted and deduplicated host list and the empty request.
# The other tests of those files run a coordinator and are ported elsewhere: the fleet package's test_force_rig.mojo and
# test_force_plan.mojo, the groups package's test_force_targets_world.mojo, test_group_force_world.mojo and
# test_group_force_marks.mojo, and the store's test_types_force.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import ForceRequest, ReleasesRefusal

from hostkeeper_coordinator_store.errors import IoError, OpsError, StoreError
from hostkeeper_coordinator_store.force import ForceTargets
from hostkeeper_coordinator_store.write_record import WriteError

from hostkeeper_coordinator_fleet.force_targets import refusal_of_ops, refusal_of_write, refused, targets_of
from hostkeeper_coordinator_fleet.testing_forces import fleet_request, hosts_request, role_request


def _refused(request: ForceRequest) -> Int:
    """The refusal `targets_of` gives for `request` on the service `web`, -1 for none."""
    try:
        _ = targets_of(String("web"), request)
    except why:
        return why.number
    return -1


def _described(request: ForceRequest) raises -> String:
    return targets_of(String("web"), request).describe()


# Proves: a write that was not made because the generation asked was not the group's is a `generation_conflict`, and a write the
# store refused, or one a store that keeps no record could not make, is a `store_failed`.
# Catches: a conflict answered as a store failure, so that a writer is never told to read the generation again.
def test_a_failed_write_of_a_force_is_a_conflict_or_a_store_failure() raises:
    """A failed write of a force is a conflict or a store failure."""
    assert_equal(refusal_of_write(WriteError.conflict(1, 2)).number, ReleasesRefusal.RELEASES_REFUSAL_GENERATION_CONFLICT)
    assert_equal(refusal_of_write(WriteError.unrecorded()).number, ReleasesRefusal.RELEASES_REFUSAL_STORE_FAILED)
    var failed = WriteError.of_store(StoreError.io(String("fake"), IoError.other(String("no space"))))
    assert_equal(refusal_of_write(failed).number, ReleasesRefusal.RELEASES_REFUSAL_STORE_FAILED)


# Proves: a change whose audit line could not be appended is an `audit_unavailable`, and any other failure of the change is a
# `store_failed`; the refusal prints as its name in the proto.
# Catches: an audit failure that an operator is told is a store failure, or the reverse.
def test_a_change_that_could_not_be_written_is_refused_by_what_failed() raises:
    """A change that could not be written is refused by what failed."""
    var audit = refusal_of_ops(OpsError.audit_unavailable(IoError.other(String("no space"))))
    assert_equal(audit.number, ReleasesRefusal.RELEASES_REFUSAL_AUDIT_UNAVAILABLE)
    assert_equal(String(audit), "audit_unavailable")
    var other = refusal_of_ops(OpsError.desired_changed())
    assert_equal(other.number, ReleasesRefusal.RELEASES_REFUSAL_STORE_FAILED)
    assert_equal(String(refused(ReleasesRefusal.RELEASES_REFUSAL_UNKNOWN_TARGET)), "unknown_target")


# Proves: a fleet target is made only when it confirms the service's name (`confirm_mismatch` for another), a role target is
# made of a role name and refused for text that is none, and a request that names no targets is `invalid_request`.
# Catches: a fleet force that goes out without the operator naming the service twice, or a role that is no role name accepted.
def test_a_fleet_target_confirms_the_service_and_a_role_target_is_a_role_name() raises:
    """A fleet target confirms the service and a role target is a role name."""
    assert_equal(_described(fleet_request("web", "2.0", "web")), ForceTargets.fleet().describe())
    assert_equal(_refused(fleet_request("web", "2.0", "db")), ReleasesRefusal.RELEASES_REFUSAL_CONFIRM_MISMATCH)
    assert_equal(_refused(fleet_request("web", "2.0", "")), ReleasesRefusal.RELEASES_REFUSAL_CONFIRM_MISMATCH)
    assert_equal(_described(role_request("web", "2.0", "storage")), ForceTargets.of_role("storage").describe())
    assert_equal(_refused(role_request("web", "2.0", "Not A Role")), ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
    assert_equal(_refused(role_request("web", "2.0", "")), ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
    var none = fleet_request("web", "2.0", "web")
    none._oneof0_case = 0
    assert_equal(_refused(none), ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)


# Proves: a host list is made of its node ids sorted and once each, and refused `invalid_request` when it is empty or names one
# that is no node id.
# Catches: a force audited with its hosts in the order the operator typed them or twice, and a list with a bad id taken whole.
def test_a_host_list_is_sorted_once_each_and_names_node_ids_only() raises:
    """A host list is sorted, once each and names node ids only."""
    var made = targets_of(String("web"), hosts_request("web", "2.0", _names("d2", "d1", "d2")))
    assert_equal(len(made.hosts), 2)
    assert_equal(made.hosts[0], "d1")
    assert_equal(made.hosts[1], "d2")
    assert_equal(_refused(hosts_request("web", "2.0", List[String]())), ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
    assert_equal(_refused(hosts_request("web", "2.0", _names("d1", "not a host", "d2"))), ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)


def _names(first: String, second: String, third: String) -> List[String]:
    var out = List[String]()
    out.append(first)
    out.append(second)
    out.append(third)
    return out^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
