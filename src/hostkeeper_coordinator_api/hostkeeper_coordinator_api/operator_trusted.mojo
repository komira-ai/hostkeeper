# =============================================================================
# operator_trusted.mojo -- the trusted publishers of a package, as the operator API lists, puts and removes them:
# `Services.ListTrustedPublishers`, `PutTrustedPublisher` and `RemoveTrustedPublisher`.
# =============================================================================
#
# The port of `list_trusted_publishers`, `put_trusted_publisher`, `remove_trusted_publisher`, `publisher_named`, `package_known`,
# `publisher_of`, `publisher_listed`, `ref_of`, `printable`, `describe` and `to_proto` of crates/hostkeeper-coordinator/src/trusted_publishers.rs
# and of the adapter of crates/hostkeeper-coordinator/src/grpc/operator.rs (the matching of a token to the entries is
# hostkeeper_coordinator_groups.trusted_match's). The calls take the operator's token only. Their refusals are those of `Services`:
# `invalid_request` (the reason, the package's name or an entry's field), `unknown_service`, `publisher_unknown` (a remove of an entry
# the package does not hold), `store_failed` and `audit_unavailable`. A put or a remove writes one audit entry in the commit of the
# change (`trusted_publisher_put`, `trusted_publisher_remove`), storage first, and takes effect at once; a refused call changes
# nothing. A put of an entry already held (the same repository, workflow, ref and environment) leaves it as it is; a remove that leaves
# the list empty leaves it the state's own.
#
# Differences from the Rust: a refusal is raised as `OperatorRefused` carrying the number of `ServicesRefusal`; the change is the
# open and land pair of the ops store.
# =============================================================================

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import ServicesRefusal
from hostkeeper_proto.services_repository import (
    ListTrustedPublishersRequest,
    ListTrustedPublishersResponse,
    PutTrustedPublisherRequest,
    PutTrustedPublisherResponse,
    RemoveTrustedPublisherRequest,
    RemoveTrustedPublisherResponse,
    TrustedPublisher as ProtoPublisher,
)
from hostkeeper_wire.wire_report import is_service_name

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.trusted_publishers import TrustedPublisher
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.caller import Caller, entry_proto, valid_reason

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_assign import packages_with_repositories
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, audit_about, operator_for, ops_refusal
from hostkeeper_coordinator_groups.trusted_match import publishers_of

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer
from hostkeeper_coordinator_api.operator_support import (
    answered,
    judge_caller,
    read_message,
    refused,
    unimplemented,
)
from hostkeeper_coordinator_api.refusals import SVC_SERVICES

comptime _S = ServicesRefusal
comptime MAX_FIELD: Int = 200
"""The most bytes of a repository, of a workflow file, of a ref and of an environment."""


def _printable(text: String, forbidden: String) -> Bool:
    """Whether `text` is 1 to `MAX_FIELD` bytes of printable ASCII, with none of `forbidden`."""
    var bytes = text.as_bytes()
    var banned = forbidden.as_bytes()
    if len(bytes) == 0 or len(bytes) > MAX_FIELD:
        return False
    for i in range(len(bytes)):
        var b = bytes[i]
        if b < 0x21 or b > 0x7E:
            return False
        for j in range(len(banned)):
            if banned[j] == b:
                return False
    return True


def ref_of(text: String) -> Optional[String]:
    """The ref `text` names: empty is the branch `main`, a name with no `refs/` is a branch, and a full ref stays as it is."""
    var named = text.copy()
    if len(named.as_bytes()) == 0:
        named = String("main")
    var full = named.copy()
    if not named.startswith("refs/"):
        full = String("refs/heads/", named)
    var ok = _printable(full, String("~^:?*[\\@"))
    ok = ok and not (".." in full)
    ok = ok and not full.endswith("/") and not full.endswith(".")
    ok = ok and len(full.as_bytes()) > "refs/heads/".byte_length()
    if not ok:
        return Optional[String]()
    return Optional[String](full^)


def _part(text: String) -> Bool:
    """Whether `text` is an owner or a repository name."""
    return _printable(text, String("/@\\")) and text != "." and text != ".."


def publisher_of(repository: String, workflow: String, git_ref: String, environment: String) -> Optional[TrustedPublisher]:
    """The entry the four fields of a request name, if they name one."""
    var halves = repository.split("/", 1)
    if len(halves) != 2:
        return Optional[TrustedPublisher]()
    if not _part(String(halves[0])) or not _part(String(halves[1])):
        return Optional[TrustedPublisher]()
    var prefix = String(".github/workflows/")
    if not workflow.startswith(prefix):
        return Optional[TrustedPublisher]()
    var cut = workflow.split(prefix, 1)
    if len(cut) != 2:
        return Optional[TrustedPublisher]()
    var file = String(cut[1])
    var file_ok = _printable(file, String("/@\\")) and (file.endswith(".yml") or file.endswith(".yaml"))
    file_ok = file_ok and file != ".yml" and file != ".yaml"
    var environment_ok = len(environment.as_bytes()) == 0
    if not environment_ok:
        var bytes = environment.as_bytes()
        environment_ok = len(bytes) <= MAX_FIELD and String(environment.strip()) == environment
        for i in range(len(bytes)):
            if bytes[i] < 0x20 or bytes[i] > 0x7E:
                environment_ok = False
    if not file_ok or not environment_ok:
        return Optional[TrustedPublisher]()
    var full = ref_of(git_ref)
    if not full:
        return Optional[TrustedPublisher]()
    var made = TrustedPublisher()
    made.repository = repository.copy()
    made.workflow = workflow.copy()
    made.git_ref = full.take()
    made.environment = environment.copy()
    return Optional[TrustedPublisher](made^)


def publisher_listed(
    repository: String, workflow: String, git_ref: String, environment: String
) -> Optional[TrustedPublisher]:
    """The entry the four fields of a list name, for a remove: a field an imported entry leaves empty (the repository, the workflow
    file, the ref) may be empty; one that is not follows the rules of a put. Not all four are empty."""
    var no_repository = len(repository.as_bytes()) == 0
    var no_workflow = len(workflow.as_bytes()) == 0
    var no_ref = len(git_ref.as_bytes()) == 0
    var judged = publisher_of(
        String("a/b") if no_repository else repository,
        String(".github/workflows/a.yml") if no_workflow else workflow,
        String("main") if no_ref else git_ref,
        environment,
    )
    if not judged:
        return Optional[TrustedPublisher]()
    if no_repository and no_workflow and no_ref and len(environment.as_bytes()) == 0:
        return Optional[TrustedPublisher]()
    var named = TrustedPublisher()
    named.repository = repository.copy()
    named.workflow = workflow.copy()
    if not no_ref:
        named.git_ref = judged.value().git_ref.copy()
    named.environment = environment.copy()
    return Optional[TrustedPublisher](named^)


def _same_run(a: TrustedPublisher, b: TrustedPublisher) -> Bool:
    """Whether the two name the same entry by its four fields, the pins of an import aside."""
    return (
        a.repository == b.repository
        and a.workflow == b.workflow
        and a.git_ref == b.git_ref
        and a.environment == b.environment
    )


def _describe(publisher: TrustedPublisher) -> String:
    """The entry as the audit reason names it."""
    var environment = String()
    if len(publisher.environment.as_bytes()) > 0:
        environment = String(" environment ", publisher.environment)
    return String(publisher.repository, " ", publisher.workflow, " ", publisher.git_ref, environment)


def _proto_of(publisher: TrustedPublisher) -> ProtoPublisher:
    """The entry as `hostkeeper.operator.v1` says it."""
    var groups = List[String]()
    if publisher.host_groups:
        groups = publisher.host_groups.value().copy()
    return ProtoPublisher(
        publisher.repository.copy(),
        publisher.workflow.copy(),
        publisher.git_ref.copy(),
        publisher.environment.copy(),
        publisher.repository_id.copy(),
        publisher.called_workflows.copy(),
        Bool(publisher.host_groups),
        groups^,
    )


def _protos_of(held: List[TrustedPublisher]) -> List[ProtoPublisher]:
    var out = List[ProtoPublisher]()
    for i in range(len(held)):
        out.append(_proto_of(held[i]))
    return out^


def _known[B: Backend](c: Coordinator[B], state: OpsState, package: String) -> Bool:
    """Whether `package` is one the coordinator knows: the rollout file defines it, a host group lists it, its repository is set, or
    it holds entries."""
    var names = packages_with_repositories(c, state)
    for i in range(len(names)):
        if names[i] == package:
            return True
    if c.listed_publishers.get(package):
        return True
    var marks = state.services.get(package)
    return Bool(marks) and Bool(marks.value().trusted_publishers)


def _named[
    B: Backend
](c: Coordinator[B], service: String, made: Optional[TrustedPublisher]) raises OperatorRefused -> TrustedPublisher:
    """The entry `made` is, for a package the coordinator knows."""
    if not is_service_name(service):
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    if not made:
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    if not _known(c, c.core.ops.state(), service):
        raise OperatorRefused(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    return made.value().copy()


def _written(why: OpsError) -> OperatorRefused:
    return ops_refusal(why, _S.SERVICES_REFUSAL_STORE_FAILED, _S.SERVICES_REFUSAL_AUDIT_UNAVAILABLE)


def list_trusted_publishers[
    B: Backend
](c: Coordinator[B], caller: Caller, request: ListTrustedPublishersRequest) raises OperatorRefused -> ListTrustedPublishersResponse:
    """`Services.ListTrustedPublishers`: the entries `package` holds, in the order they were put."""
    _ = operator_for(caller)
    var state = c.core.ops.state()
    if not is_service_name(request.service):
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    if not _known(c, state, request.service):
        raise OperatorRefused(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    return ListTrustedPublishersResponse(_protos_of(publishers_of(c, state, request.service)))


def _landed[
    B: Backend
](c: Coordinator[B], service: String, var held: List[TrustedPublisher], var audit: AuditEntry) raises OperatorRefused -> AuditEntry:
    """Keeps `held` as the entries of `service`, with `audit`, storage first."""
    var failure = Optional[OperatorRefused]()
    var done = Optional[AuditEntry]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var marks = ServiceOps()
        var kept = open.state.services.get(service)
        if kept:
            marks = kept.take()
        marks.trusted_publishers = Optional[List[TrustedPublisher]](held^)
        _ = open.state.services.insert(service, marks^)
        done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except err:
        failure = Optional[OperatorRefused](_written(err))
    if failure:
        raise failure.take()
    return done.take()


def put_trusted_publisher[
    B: Backend
](c: Coordinator[B], caller: Caller, request: PutTrustedPublisherRequest) raises OperatorRefused -> PutTrustedPublisherResponse:
    """`Services.PutTrustedPublisher`: adds the entry the request names to the package's list, audited as `trusted_publisher_put`."""
    var by = operator_for(caller)
    var why = valid_reason(request.reason)
    if not why:
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    var made = _named(
        c, request.service, publisher_of(request.repository, request.workflow, request.ref_, request.environment)
    )
    var audit = audit_about(
        by, String("trusted_publisher_put"), request.service, String(_describe(made), ": ", why.value())
    )
    var held = publishers_of(c, c.core.ops.state(), request.service)
    var present = False
    for i in range(len(held)):
        if _same_run(held[i], made):
            present = True
    if not present:
        held.append(made^)
    var after = _protos_of(held)
    var done = _landed(c, request.service, held^, audit^)
    return PutTrustedPublisherResponse(Optional[ProtoEntry](entry_proto(done)), after^)


def remove_trusted_publisher[
    B: Backend
](
    c: Coordinator[B], caller: Caller, request: RemoveTrustedPublisherRequest
) raises OperatorRefused -> RemoveTrustedPublisherResponse:
    """`Services.RemoveTrustedPublisher`: takes the entry the request names out of the package's list, audited as
    `trusted_publisher_remove`."""
    var by = operator_for(caller)
    var why = valid_reason(request.reason)
    if not why:
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    var named = _named(
        c, request.service, publisher_listed(request.repository, request.workflow, request.ref_, request.environment)
    )
    var audit = audit_about(
        by, String("trusted_publisher_remove"), request.service, String(_describe(named), ": ", why.value())
    )
    var before = publishers_of(c, c.core.ops.state(), request.service)
    var held = List[TrustedPublisher]()
    for i in range(len(before)):
        if not _same_run(before[i], named):
            held.append(before[i].copy())
    if len(held) == len(before):
        raise OperatorRefused(_S.SERVICES_REFUSAL_PUBLISHER_UNKNOWN)
    var after = _protos_of(held)
    var done = _landed(c, request.service, held^, audit^)
    return RemoveTrustedPublisherResponse(Optional[ProtoEntry](entry_proto(done)), after^)


def trusted_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """The trusted-publisher calls of `Services`: the method `method`, called by `caller`, with the request bytes `message`."""
    if method != "ListTrustedPublishers" and method != "PutTrustedPublisher" and method != "RemoveTrustedPublisher":
        return unimplemented()
    var denied = judge_caller(SVC_SERVICES, caller)
    if denied:
        return denied.take()
    var failure = Optional[OperatorRefused]()
    if method == "ListTrustedPublishers":
        var request = read_message[ListTrustedPublishersRequest](message)
        if not request:
            return refused(SVC_SERVICES, _S.SERVICES_REFUSAL_INVALID_REQUEST)
        try:
            return answered(list_trusted_publishers(api.coordinator, caller, request.value()))
        except why:
            failure = Optional[OperatorRefused](why^)
    elif method == "PutTrustedPublisher":
        var request = read_message[PutTrustedPublisherRequest](message)
        if not request:
            return refused(SVC_SERVICES, _S.SERVICES_REFUSAL_INVALID_REQUEST)
        try:
            return answered(put_trusted_publisher(api.coordinator, caller, request.value()))
        except why:
            failure = Optional[OperatorRefused](why^)
    else:
        var request = read_message[RemoveTrustedPublisherRequest](message)
        if not request:
            return refused(SVC_SERVICES, _S.SERVICES_REFUSAL_INVALID_REQUEST)
        try:
            return answered(remove_trusted_publisher(api.coordinator, caller, request.value()))
        except why:
            failure = Optional[OperatorRefused](why^)
    return refused(SVC_SERVICES, failure.value().number)
