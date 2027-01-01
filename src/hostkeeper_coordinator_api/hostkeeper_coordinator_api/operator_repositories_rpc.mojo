# =============================================================================
# operator_repositories_rpc.mojo -- `Repositories` of `hostkeeper.operator.v1` as the operator API answers it: List, Get, Put,
# Remove, Discover and Add.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/grpc/operator_repositories.rs. The adapter has no rule of its own: each method calls its
# handler in hostkeeper_coordinator_groups.operator_repositories with the caller the router admitted, and a refusal is the status of its
# value in `RepositoriesRefusal`. `Discover` and `Add` read an origin: `repositories_call_with` takes the origin the handler reads
# (the seam of the groups package), and `repositories_call` is the call of a coordinator that has no client to read an origin with
# (`NoOrigin`: every read is `ReadError.NO_CLIENT`, which `Discover` and `Add` answer `discovery_failed`).
#
# Differences from the Rust: the adapter takes the `Caller` that `operator_admit` made of the credential, judges it before it reads the
# bytes, and answers `invalid_request` for bytes that are no message; a method `Repositories` lacks is UNIMPLEMENTED with no message.
# The origin client over komira's HTTPS client (`ClientOrigin`) is a program's to make (step H14), so the table calls `repositories_call`.
# The 256 KiB limit of `Put` is the router's (`limits.MAX_SET_DESIRED_BYTES`).
# =============================================================================

from hostkeeper_proto.repositories import (
    AddRepositoryRequest,
    DiscoverRepositoryRequest,
    GetRepositoryRequest,
    ListRepositoriesRequest,
    PutRepositoryRequest,
    RemoveRepositoryRequest,
    RepositoriesRefusal,
)

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.operator_repositories import (
    repositories_add,
    repositories_discover,
    repositories_get,
    repositories_list,
    repositories_put,
    repositories_remove,
)
from hostkeeper_coordinator_groups.origin_url import OriginUrl
from hostkeeper_coordinator_groups.seams import Origin, ReadError

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer
from hostkeeper_coordinator_api.operator_support import answered, judge_caller, read_message, refused, unimplemented
from hostkeeper_coordinator_api.refusals import SVC_REPOSITORIES


struct NoOrigin(Movable, Origin):
    """The origin of a coordinator that has no client to read one with: every read fails `ReadError.NO_CLIENT`."""

    def __init__(out self):
        pass

    def get(
        mut self,
        origin: OriginUrl,
        path: String,
        authorization: Optional[String],
        max_bytes: Int,
        within_secs: Int,
    ) raises ReadError -> List[UInt8]:
        raise ReadError(ReadError.NO_CLIENT)


def _has(method: String) -> Bool:
    """Whether `Repositories` has a method called `method`."""
    return (
        method == "List"
        or method == "Get"
        or method == "Put"
        or method == "Remove"
        or method == "Discover"
        or method == "Add"
    )


def repositories_call_with[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, O: Origin
](
    mut api: Api[B, E, K, S, C], mut origin: O, method: String, caller: Caller, message: Span[UInt8, _]
) -> GrpcAnswer:
    """`Repositories.<method>` of the encoded request `message` as `caller`, reading origins through `origin`: the encoded response of
    the handler, or the status of its refusal. A method `Repositories` lacks is UNIMPLEMENTED with no message; the caller is judged
    before the bytes are read, and bytes that are no message are `invalid_request`."""
    if not _has(method):
        return unimplemented()
    var denied = judge_caller(SVC_REPOSITORIES, caller)
    if denied:
        return denied.take()
    if method == "List":
        var request = read_message[ListRepositoriesRequest](message)
        if not request:
            return refused(SVC_REPOSITORIES, RepositoriesRefusal.REPOSITORIES_REFUSAL_INVALID_REQUEST)
        try:
            return answered(repositories_list(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_REPOSITORIES, why.number)
    if method == "Get":
        var request = read_message[GetRepositoryRequest](message)
        if not request:
            return refused(SVC_REPOSITORIES, RepositoriesRefusal.REPOSITORIES_REFUSAL_INVALID_REQUEST)
        try:
            return answered(repositories_get(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_REPOSITORIES, why.number)
    if method == "Put":
        var request = read_message[PutRepositoryRequest](message)
        if not request:
            return refused(SVC_REPOSITORIES, RepositoriesRefusal.REPOSITORIES_REFUSAL_INVALID_REQUEST)
        try:
            return answered(repositories_put(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_REPOSITORIES, why.number)
    if method == "Remove":
        var request = read_message[RemoveRepositoryRequest](message)
        if not request:
            return refused(SVC_REPOSITORIES, RepositoriesRefusal.REPOSITORIES_REFUSAL_INVALID_REQUEST)
        try:
            return answered(repositories_remove(api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_REPOSITORIES, why.number)
    if method == "Discover":
        var request = read_message[DiscoverRepositoryRequest](message)
        if not request:
            return refused(SVC_REPOSITORIES, RepositoriesRefusal.REPOSITORIES_REFUSAL_INVALID_REQUEST)
        try:
            return answered(repositories_discover(api.coordinator, origin, caller, request.take()))
        except why:
            return refused(SVC_REPOSITORIES, why.number)
    var request = read_message[AddRepositoryRequest](message)
    if not request:
        return refused(SVC_REPOSITORIES, RepositoriesRefusal.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    try:
        return answered(repositories_add(api.coordinator, origin, caller, request.take()))
    except why:
        return refused(SVC_REPOSITORIES, why.number)


def repositories_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Repositories.<method>` over a coordinator that has no origin client (`NoOrigin`); see `repositories_call_with`."""
    var origin = NoOrigin()
    return repositories_call_with(api, origin, method, caller, message)
