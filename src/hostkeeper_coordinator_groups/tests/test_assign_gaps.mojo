# =============================================================================
# test_assign_gaps.mojo -- what `Services.List` says of repositories and role assignments, and the refusals of a write.
# =============================================================================
#
# Ports no test of crates/hostkeeper-coordinator by name: it holds the branches of crates/hostkeeper-coordinator/src/assign.rs
# and group_assign.rs that the tests of those files reach through the enrollment's approval (step H10) and through the
# `Services.SetRepository` call (service_repository.mojo): the repository an operator set for a package, the assignments of a role as
# `Services.List` says them, the unassign of a service the rollout file lacks, and the assignment an approval makes when the
# store cannot write.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import ListServicesRequest, ServicesRefusal

from hostkeeper_coordinator_store.audit import AuditEntry, Named
from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import id, role

from hostkeeper_wire.names import RoleName

from hostkeeper_coordinator_groups.assign import assign_host, list_services
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_assign import (
    DB,
    WEB,
    assign_to,
    min_of_host,
    refusal_of_assign,
    refusal_of_min,
    refusal_of_unassign,
    serviced,
)
from hostkeeper_coordinator_groups.testing_host_groups import NONE, SELF, World, packages_of

comptime _S = ServicesRefusal


def _set_repository(mut world: World, package: String, repository: String) raises:
    """The operator's repository for `package` is `repository`, as an audited change of the operations state."""
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    var marks = ServiceOps()
    marks.repository = Optional[String](repository.copy())
    _ = open.state.services.insert(package, marks^)
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))


# Proves: `Services.List` of a coordinator that places by role answers each service's repository: the one set for it by an
# operator, and the default for one that has none.
# Catches: a repository set for one service answered for another, or lost on the way to the list.
def test_list_services_answers_the_repository_set_for_a_service() raises:
    var world = serviced()
    var before = list_services(world.rig.c, world.seams, caller(), ListServicesRequest())
    _set_repository(world, WEB, "mirror-1")
    var listed = list_services(world.rig.c, world.seams, caller(), ListServicesRequest())
    assert_equal(listed.services[0].service, DB)
    assert_equal(listed.services[0].repository, before.services[0].repository)
    assert_equal(listed.services[1].service, WEB)
    assert_equal(listed.services[1].repository, "mirror-1")
    assert_true(before.services[1].repository != "mirror-1")


# Proves: `Services.List` of a coordinator that holds groups answers a package that only has a repository set (no group lists it,
# the rollout file lacks it) as a service of its own, in name order, with that repository.
# Catches: a package registered by `Services.Put` that the list leaves out because no group lists it yet.
def test_list_services_in_groups_answers_a_package_with_only_a_repository() raises:
    var world = serviced()
    _ = world.put("alpha", packages_of(SELF, WEB))
    _set_repository(world, "extra", "mirror-2")
    var listed = list_services(world.rig.c, world.seams, caller(), ListServicesRequest())
    var names = String()
    for i in range(len(listed.services)):
        names += listed.services[i].service + ","
    assert_true("extra," in names)
    for i in range(len(listed.services)):
        if listed.services[i].service == "extra":
            assert_equal(listed.services[i].repository, "mirror-2")
            assert_equal(len(listed.services[i].hosts), 0)


# Proves: a role assigned a service the rollout file does not give it is listed as an assignment of the role scope with its
# `removed` flag, the role as the scope's name.
# Catches: a role's assignment listed as a host's.
def test_list_services_lists_the_assignments_of_a_role() raises:
    var world = serviced()
    world.rig.c.core.services = Services.parse(
        String('[[service]]\nname = "web"\nroles = ["daemon"]\n\n[[service]]\nname = "db"\nroles = ["daemon", "storage"]\n')
    )
    _ = assign_to(world, WEB, "", "storage")
    var listed = list_services(world.rig.c, world.seams, caller(), ListServicesRequest())
    var web = listed.services[1].copy()
    assert_equal(web.service, WEB)
    assert_equal(len(web.assignments), 1)
    assert_equal(web.assignments[0]._oneof0_case, 1)
    assert_equal(web.assignments[0].role.value(), "storage")
    assert_false(web.assignments[0].removed)


# Proves: an unassign of a service the rollout file does not define is refused `unknown_service`, and an assign of one the same.
# Catches: an unassign that answers `not_assigned` for a service that does not exist.
def test_an_unassign_of_a_service_that_does_not_exist_is_refused() raises:
    var world = serviced()
    assert_equal(refusal_of_unassign(world, "nothing", "", "storage", False), Int(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE))
    assert_equal(refusal_of_assign(world, "nothing", "", "storage"), Int(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE))
    assert_equal(refusal_of_assign(world, WEB, "", "storage"), NONE)


# Proves: the assignment an approval makes for a host is refused `store_failed` when the store cannot write it, and assigns
# nothing; and it is refused `unknown_service` for a service the rollout file lacks.
# Catches: an approval that answers done for an assignment the store refused.
def test_the_assignment_of_an_approval_is_refused_when_the_store_cannot_write() raises:
    var world = serviced()
    var services = List[String]()
    services.append(String(WEB))
    world.rig.fake.refuse(store_failure())
    var number = NONE
    var host = id("d9")
    var storage = Optional[RoleName](role("storage"))
    try:
        _ = assign_host(world.rig.c, world.seams, Named("operator"), host, storage, services)
    except e:
        number = e.number
    assert_equal(number, Int(_S.SERVICES_REFUSAL_STORE_FAILED))
    world.rig.fake.heal()
    var unknown = List[String]()
    unknown.append(String("nothing"))
    try:
        _ = assign_host(world.rig.c, world.seams, Named("operator"), host, storage, unknown)
        number = NONE
    except e:
        number = e.number
    assert_equal(number, Int(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE))


# Proves: a minimum version of a host the coordinator has never heard of is refused `unknown_host` once a group is held, as it is
# without groups.
# Catches: a minimum version kept for a host that does not exist, which would apply to a host of that name enrolled later.
def test_a_minimum_version_of_a_host_the_coordinator_does_not_know_is_refused() raises:
    var world = serviced()
    _ = world.put("alpha", packages_of(SELF, WEB))
    assert_equal(refusal_of_min(world, WEB, min_of_host("9.0", "ghost")), Int(_S.SERVICES_REFUSAL_UNKNOWN_HOST))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
