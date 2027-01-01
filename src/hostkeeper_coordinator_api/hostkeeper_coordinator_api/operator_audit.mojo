# =============================================================================
# operator_audit.mojo -- `Audit.List` of `hostkeeper.operator.v1` as the operator API answers it.
# =============================================================================
#
# The port of `AuditService` of crates/hostkeeper-coordinator/src/grpc/operator.rs: the caller the router admitted, the request read
# from its protobuf bytes, `audit_list` of hostkeeper_coordinator_groups (which judges the filters and reads the audit), and a refusal
# as the status of its value in `AuditRefusal`. `Audit` only reads, so any failure of the store is the handler's `store_failed`.
#
# Differences from the Rust: the adapter takes the `Caller` that `operator_admit` made of the credential where the Rust reads tonic's
# request extensions, and bytes that are no message are `invalid_request` (operator_support).
# =============================================================================

from hostkeeper_proto.operator import AuditRefusal, ListAuditRequest

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.operator_calls import audit_list

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer
from hostkeeper_coordinator_api.operator_support import answered, judge_caller, read_message, refused, unimplemented
from hostkeeper_coordinator_api.refusals import SVC_AUDIT


def audit_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Audit.<method>` of the encoded request `message` as `caller`: the page of entries `audit_list` answers, or the status of its
    refusal. Only `List` is a method of `Audit`: another is UNIMPLEMENTED with no message. The caller is judged before the bytes are
    read."""
    if method != "List":
        return unimplemented()
    var denied = judge_caller(SVC_AUDIT, caller)
    if denied:
        return denied.take()
    var request = read_message[ListAuditRequest](message)
    if not request:
        return refused(SVC_AUDIT, AuditRefusal.AUDIT_REFUSAL_INVALID_REQUEST)
    try:
        return answered(audit_list(api.coordinator, caller, request.take()))
    except why:
        return refused(SVC_AUDIT, why.number)
