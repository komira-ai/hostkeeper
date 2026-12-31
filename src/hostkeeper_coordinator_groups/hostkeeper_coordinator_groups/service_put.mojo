# =============================================================================
# service_put.mojo -- the registry of packages: `Services.Put` and `Services.Remove`, the calls behind the console's Packages page.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/service_put.rs. A package is registered when a host group lists it, the rollout
# file defines it, or its repository is set; the last is what `Put` writes, so a package can be registered before any group lists
# it, and is stored where `Services.SetRepository` stores a repository (the operations store's marks of the package). `Put` records
# the repository the package comes from (empty: the default); the registry must hold it. `Remove` clears that record. A package a
# group lists, or the rollout file defines, is registered whatever the record says, so `Remove` refuses it `in_use`; a package
# nothing registers is `unknown_service`.
#
# Both take the operator token only and write one audit entry in the commit of the change (`service_put`, `service_remove`). Their
# refusals are those of `Services`: `unauthorized`, `forbidden`, `invalid_request` (the reason, the package's name or the
# repository's), `unknown_service`, `repository_unknown`, `in_use`, `store_failed` and `audit_unavailable`. A refused call changes
# nothing.
#
# Differences from the Rust: a refusal is raised as an `OperatorRefused` with the number of the `ServicesRefusal`; the change is an
# open change of the operations store that a refusal abandons.
# =============================================================================

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import ServicesRefusal
from hostkeeper_proto.services_repository import (
    PutServiceRequest,
    PutServiceResponse,
    RemoveServiceRequest,
    RemoveServiceResponse,
)

from hostkeeper_release.grammar import is_repository_name
from hostkeeper_wire.wire_report import is_service_name

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_decide.consts import DEFAULT_REPOSITORY

from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, valid_reason

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, operator_for, ops_refusal
from hostkeeper_coordinator_groups.service_repository import listed_by_a_group, release_naming

comptime _S = ServicesRefusal


def _put_locked[
    B: Backend
](
    c: Coordinator[B], by: Operator, request: PutServiceRequest, why: String, repository: String
) raises OperatorRefused -> PutServiceResponse:
    if not c.core.desired.repositories().get(repository):
        raise OperatorRefused(_S.SERVICES_REFUSAL_REPOSITORY_UNKNOWN)
    var audit = AuditEntry.of(by, String("service_put"))
    audit.service = Optional[String](request.service.copy())
    audit.reason = Optional[String](String("repository ", repository, ": ", why))
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var marks = open.state.services.get(request.service).or_else(ServiceOps())
        marks.repository = Optional[String](repository.copy())
        _ = open.state.services.insert(request.service, marks^)
        var done = c.core.ops.land(open^, audit^)
        return PutServiceResponse(Optional[ProtoEntry](entry_proto(done)))
    except failed:
        raise ops_refusal(failed, _S.SERVICES_REFUSAL_STORE_FAILED, _S.SERVICES_REFUSAL_AUDIT_UNAVAILABLE)


def put_service[
    B: Backend
](c: Coordinator[B], caller: Caller, request: PutServiceRequest) raises OperatorRefused -> PutServiceResponse:
    """`Services.Put`: registers `request.service` with the repository it comes from. Audited as `service_put`. Raises
    `unauthorized`, `forbidden`, `invalid_request`, `repository_unknown`, `store_failed`, `audit_unavailable`."""
    var by = operator_for(caller)
    var why = valid_reason(request.reason)
    if not why:
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    if not is_service_name(request.service):
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    var repository = String(DEFAULT_REPOSITORY)
    if request.repository != "":
        if not is_repository_name(request.repository):
            raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
        repository = request.repository.copy()
    c.repository_naming[].mutex.lock()
    var failure = Optional[OperatorRefused]()
    var answer = Optional[PutServiceResponse]()
    try:
        answer = Optional[PutServiceResponse](_put_locked(c, by, request, why.value(), repository))
    except e:
        failure = Optional[OperatorRefused](e^)
    release_naming(c, failure^)
    return answer.take()


def _remove_locked[
    B: Backend
](c: Coordinator[B], by: Operator, request: RemoveServiceRequest, why: String) raises OperatorRefused -> RemoveServiceResponse:
    if c.core.services.get(request.service) or listed_by_a_group(c, request.service):
        raise OperatorRefused(_S.SERVICES_REFUSAL_IN_USE)
    var audit = AuditEntry.of(by, String("service_remove"))
    audit.service = Optional[String](request.service.copy())
    audit.reason = Optional[String](why.copy())
    var unknown = False
    var done = Optional[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var found = open.state.services.get(request.service)
        if not found or not found.value().repository:
            unknown = True
            c.core.ops.abandon(open^)
        else:
            var marks = found.take()
            marks.repository = Optional[String]()
            if marks == ServiceOps():
                _ = open.state.services.remove(request.service)
            else:
                _ = open.state.services.insert(request.service, marks^)
            done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except failed:
        failure = Optional[OpsError](failed^)
    if unknown:
        raise OperatorRefused(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    if failure:
        raise ops_refusal(failure.take(), _S.SERVICES_REFUSAL_STORE_FAILED, _S.SERVICES_REFUSAL_AUDIT_UNAVAILABLE)
    return RemoveServiceResponse(Optional[ProtoEntry](entry_proto(done.take())))


def remove_service[
    B: Backend
](c: Coordinator[B], caller: Caller, request: RemoveServiceRequest) raises OperatorRefused -> RemoveServiceResponse:
    """`Services.Remove`: takes `request.service` out of the registry. Audited as `service_remove`. Raises `unauthorized`,
    `forbidden`, `invalid_request`, `unknown_service`, `in_use`, `store_failed`, `audit_unavailable`."""
    var by = operator_for(caller)
    var why = valid_reason(request.reason)
    if not why:
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    if not is_service_name(request.service):
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    c.repository_naming[].mutex.lock()
    var failure = Optional[OperatorRefused]()
    var answer = Optional[RemoveServiceResponse]()
    try:
        answer = Optional[RemoveServiceResponse](_remove_locked(c, by, request, why.value()))
    except e:
        failure = Optional[OperatorRefused](e^)
    release_naming(c, failure^)
    return answer.take()
