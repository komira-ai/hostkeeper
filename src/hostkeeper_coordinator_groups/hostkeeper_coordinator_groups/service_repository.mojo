# =============================================================================
# service_repository.mojo -- which repository of the registry a package comes from, and `Services.SetRepository`.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/service_repository.rs: the repository a package comes from is coordinator state,
# held in the operations store with the package's other marks and changed only by this call. It is the one set there; else the
# one the rollout file's definition of the package names; else the default (`repository_of_state` of group_assign.mojo, which
# is `OpsState::repository_of`, and `package_repository` here, which is `Coordinator::repository_of`). `packages_with_repositories`
# of the same Rust file is group_assign.mojo's.
#
# The call takes the operator token only. Its refusals are `unauthorized`, `forbidden`, `invalid_request` (the reason, or a
# repository name that breaks the registry's grammar), `unknown_service` (no host group lists the package and the rollout file does
# not define it), `repository_unknown` (the registry does not hold the repository), `store_failed` and `audit_unavailable`. An empty
# repository clears the setting. A call that sets what is already set writes its audit entry all the same.
#
# Differences from the Rust: a refusal is raised as an `OperatorRefused` with the number of the `ServicesRefusal`; the change is an
# open change of the operations store that a refusal abandons, and the naming lock is released on every path.
# =============================================================================

from hostkeeper_proto.operator import ServicesRefusal
from hostkeeper_proto.services_repository import SetRepositoryRequest, SetRepositoryResponse
from hostkeeper_proto.entry import AuditEntry as ProtoEntry

from hostkeeper_release.grammar import is_repository_name

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_decide.consts import DEFAULT_REPOSITORY

from hostkeeper_coordinator_fleet.caller import Operator, entry_proto, valid_reason, Caller

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_assign import repository_of_state
from hostkeeper_coordinator_groups.group_reach import lists
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, operator_for, ops_refusal

comptime _S = ServicesRefusal


def package_repository[B: Backend](c: Coordinator[B], package: String) -> String:
    """The repository `package` comes from over the state now (`Coordinator::repository_of`)."""
    return repository_of_state(c.core.services, c.core.ops.state(), package)


def listed_by_a_group[B: Backend](c: Coordinator[B], package: String) -> Bool:
    """Whether some host group lists `package`."""
    var groups = c.core.desired.held_copy().host_groups.groups.copy()
    for i in range(len(groups)):
        if lists(groups.value_at(i), package):
            return True
    return False


def release_naming[B: Backend](c: Coordinator[B], var failure: Optional[OperatorRefused]) raises OperatorRefused:
    """Lets the naming lock go, then raises `failure` when there is one."""
    c.repository_naming[].mutex.unlock()
    if failure:
        raise failure.take()


def _change_repository[
    B: Backend
](
    c: Coordinator[B], service: String, repository: Optional[String], var audit: AuditEntry
) raises OperatorRefused -> AuditEntry:
    """Writes `repository` as the one `service` comes from, dropping the service's marks when they are then none, with `audit`."""
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var marks = open.state.services.get(service).or_else(ServiceOps())
        marks.repository = repository.copy()
        if marks == ServiceOps():
            _ = open.state.services.remove(service)
        else:
            _ = open.state.services.insert(service, marks^)
        return c.core.ops.land(open^, audit^)
    except failed:
        raise ops_refusal(failed, _S.SERVICES_REFUSAL_STORE_FAILED, _S.SERVICES_REFUSAL_AUDIT_UNAVAILABLE)


def _set_locked[
    B: Backend
](
    c: Coordinator[B], by: Operator, request: SetRepositoryRequest, why: String, repository: Optional[String]
) raises OperatorRefused -> SetRepositoryResponse:
    if repository and not c.core.desired.repositories().get(repository.value()):
        raise OperatorRefused(_S.SERVICES_REFUSAL_REPOSITORY_UNKNOWN)
    var said: String
    if repository:
        said = String("repository ", repository.value(), ": ", why)
    else:
        said = String("repository ", DEFAULT_REPOSITORY, " (the default): ", why)
    var audit = AuditEntry.of(by, String("set_repository"))
    audit.service = Optional[String](request.service.copy())
    audit.reason = Optional[String](said^)
    var done = _change_repository(c, request.service, repository, audit^)
    return SetRepositoryResponse(Optional[ProtoEntry](entry_proto(done)))


def set_repository[
    B: Backend
](c: Coordinator[B], caller: Caller, request: SetRepositoryRequest) raises OperatorRefused -> SetRepositoryResponse:
    """`Services.SetRepository`: sets the repository of the registry `request.service` comes from, or, for an empty
    `request.repository`, goes back to the default. Audited as `set_repository`. Raises `unauthorized`, `forbidden`,
    `invalid_request`, `unknown_service`, `repository_unknown`, `store_failed`, `audit_unavailable`."""
    var by = operator_for(caller)
    var why = valid_reason(request.reason)
    if not why:
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    # A package with a repository set stays one the call takes, so a repository left on a package no group lists any more can be
    # cleared.
    var set_before = False
    var held = c.core.ops.state().services.get(request.service)
    if held and held.value().repository:
        set_before = True
    if not c.core.services.get(request.service) and not listed_by_a_group(c, request.service) and not set_before:
        raise OperatorRefused(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    var repository = Optional[String]()
    if request.repository != "":
        if not is_repository_name(request.repository):
            raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
        repository = Optional[String](request.repository.copy())
    c.repository_naming[].mutex.lock()
    var failure = Optional[OperatorRefused]()
    var answer = Optional[SetRepositoryResponse]()
    try:
        answer = Optional[SetRepositoryResponse](_set_locked(c, by, request, why.value(), repository))
    except e:
        failure = Optional[OperatorRefused](e^)
    release_naming(c, failure^)
    return answer.take()
