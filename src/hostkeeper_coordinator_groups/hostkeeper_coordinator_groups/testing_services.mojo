# =============================================================================
# testing_services.mojo -- what the tests of the `Services` registry calls share.
# =============================================================================
#
# The builders of the Rust tests of service_put.rs and service_repository.rs (service_put_tests.rs, service_repository_tests.rs):
# a world over a registry that holds `komira`, running `web` and `db`, whose groups are put by name; a repository put in the
# registry; the calls `Put`, `Remove` and `SetRepository` as the operator or another caller makes them, read back as the number of
# their refusal; what `Services.List` says of one service; and the audit entry a call writes. It is a public module, since a test
# file cannot import a sibling test file.
# =============================================================================

from hostkeeper_proto.operator import ListServicesRequest, ServiceEntry
from hostkeeper_proto.services_repository import (
    PutServiceRequest,
    PutServiceResponse,
    RemoveServiceRequest,
    RemoveServiceResponse,
    SetRepositoryRequest,
    SetRepositoryResponse,
)

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing import web_db_services
from hostkeeper_coordinator_fleet.testing_releases import repository

from hostkeeper_coordinator_groups.assign import list_services
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused
from hostkeeper_coordinator_groups.service_put import put_service, remove_service
from hostkeeper_coordinator_groups.service_repository import set_repository
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import NONE, SELF, World, packages_of
from hostkeeper_coordinator_groups.testing_repositories import names_of, put, rig_on, seeded_fake


def farm() raises -> World:
    """A world at 2000 s over a registry that holds `komira`, running `web` and `db`."""
    var world = World()
    world.rig = rig_on(seeded_fake())
    return world^


def restart(mut world: World) raises:
    """A coordinator over what the store committed that runs `web` and `db`, as `Farm::over` starts one."""
    world.rig.restart()
    world.rig.c.core.services = web_db_services()


def group(mut world: World, name: String, *packages: String) raises:
    """Puts the group `name` listing `hostkeeper` and `packages`."""
    var listed = packages_of(SELF)
    for package in packages:
        listed.append(String(package))
    _ = world.put(name, listed^)


def registry_has(world: World, name: String) raises:
    """Puts the public repository `name` (suite `testing`) in the registry."""
    _ = put(world.rig, repository(name, String("https://", name, ".example.com/apt"), names_of("testing"), 3))


def put_as(
    world: World, who: Caller, service: String, repository: String, reason: String
) raises OperatorRefused -> PutServiceResponse:
    """`Services.Put` of `service` in `repository` with `reason`, as `who`."""
    return put_service(world.rig.c, who, PutServiceRequest(service.copy(), repository.copy(), reason.copy()))


def put_package(world: World, service: String, repository: String) raises OperatorRefused -> PutServiceResponse:
    """`put_as` the operator, with the reason `registered`."""
    return put_as(world, caller(), service, repository, "registered")


def put_number(world: World, service: String, repository: String) -> Int:
    """The number of the refusal of `put_package`, or `NONE` when it was made."""
    try:
        _ = put_package(world, service, repository)
    except refused:
        return refused.number
    return NONE


def remove_as(
    world: World, who: Caller, service: String, reason: String
) raises OperatorRefused -> RemoveServiceResponse:
    """`Services.Remove` of `service` with `reason`, as `who`."""
    return remove_service(world.rig.c, who, RemoveServiceRequest(service.copy(), reason.copy()))


def remove_package(world: World, service: String) raises OperatorRefused -> RemoveServiceResponse:
    """`remove_as` the operator, with the reason `gone`."""
    return remove_as(world, caller(), service, "gone")


def remove_number(world: World, service: String) -> Int:
    """The number of the refusal of `remove_package`, or `NONE` when it was made."""
    try:
        _ = remove_package(world, service)
    except refused:
        return refused.number
    return NONE


def set_as(
    world: World, who: Caller, service: String, repository: String, reason: String
) raises OperatorRefused -> SetRepositoryResponse:
    """`Services.SetRepository` of `service` to `repository` with `reason`, as `who`."""
    return set_repository(world.rig.c, who, SetRepositoryRequest(service.copy(), repository.copy(), reason.copy()))


def set_to(world: World, service: String, repository: String) raises OperatorRefused -> SetRepositoryResponse:
    """`set_as` the operator, with the reason `moved`."""
    return set_as(world, caller(), service, repository, "moved")


def set_number(world: World, service: String, repository: String) -> Int:
    """The number of the refusal of `set_to`, or `NONE` when it was made."""
    try:
        _ = set_to(world, service, repository)
    except refused:
        return refused.number
    return NONE


def listed(mut world: World, service: String) raises -> Optional[ServiceEntry]:
    """What `Services.List` says of `service`, if it lists it."""
    var all = list_services(world.rig.c, world.seams, caller(), ListServicesRequest()).services.copy()
    for i in range(len(all)):
        if all[i].service == service:
            return Optional[ServiceEntry](all[i].copy())
    return Optional[ServiceEntry]()


def shown(mut world: World, service: String) raises -> String:
    """The repository `Services.List` shows for `service`; empty when it lists none."""
    var entry = listed(world, service)
    if not entry:
        return String()
    return entry.value().repository.copy()


def audited(seq: UInt64, action: String, service: String, reason: String) -> AuditEntry:
    """The audit entry `seq` of `action` on `service` by the operator, with `reason`."""
    var entry = AuditEntry.new("operator", action)
    entry.seq = seq
    entry.service = Optional[String](service.copy())
    entry.reason = Optional[String](reason.copy())
    return entry^


def seed_marks(world: World, service: String, repository: Optional[String], halt_generation: UInt64) raises:
    """Writes marks of `service` as a change of the operations state: its repository and its halt generation."""
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    var marks = open.state.services.get(service).or_else(ServiceOps())
    marks.repository = repository.copy()
    marks.halt_generation = halt_generation
    _ = open.state.services.insert(service, marks^)
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))
