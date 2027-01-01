# =============================================================================
# gateway.mojo -- the JSON gateway: one POST of a method of `hostkeeper.operator.v1` as JSON in, JSON out.
# =============================================================================
#
# The port of `answer` of crates/hostkeeper-coordinator/src/grpc/gateway.rs. Its steps, in this order: the path names a method (else
# 404 `NOT_FOUND`); the caller is admitted by `admit_via` before the body is read (a refusal is its status); the body has at most the
# method's `operator_limit` bytes; `Releases.SetDesired` loses the platforms of `targets` whose value is `null`; the JSON is read as the
# method's request; the method runs as the operator calls it (`operator_call`); the answer is the JSON of the response, or the refusal
# `{"code","reason"}` with the HTTP status of its gRPC code. A bearer call never sets a cookie; no answer carries a CORS header.
#
# Differences from the Rust: the body is held whole in the request (there is no patience for a body that has not arrived), so a body over
# the limit is the refusal of a body read past it.
# =============================================================================

"""What this file holds: `gateway_answer`, the answer to one JSON call of an operator method."""

from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.gateway_methods import is_method, method_at
from hostkeeper_coordinator_api.gateway_request import INVALID_REQUEST, operator_limit, request_message, without_null_targets
from hostkeeper_coordinator_api.gateway_response import response_json
from hostkeeper_coordinator_api.gateway_status import refusal, success
from hostkeeper_coordinator_api.grpc_status import GRPC_INVALID_ARGUMENT, GRPC_NOT_FOUND, GRPC_OK, GrpcStatus
from hostkeeper_coordinator_api.operator_admit import Admitted, admit_via
from hostkeeper_coordinator_api.operator_table import operator_call
from hostkeeper_coordinator_api.utf8 import is_utf8, text_of
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse


def _is_set_desired(index: Int) -> Bool:
    var method = method_at(index)
    return method.service == "Releases" and method.name == "SetDesired"


def gateway_answer[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) -> ApiResponse:
    """The answer to the JSON call `request` of a method of the operator API: its path names the method, its verb is `POST`."""
    var found = is_method(request.path)
    if not found:
        return refusal(GrpcStatus(GRPC_NOT_FOUND))
    var index = found.value()
    var admitted: Admitted
    try:
        admitted = admit_via(api, request.path, request, True)
    except status:
        return refusal(status)
    if len(request.body) > operator_limit(index):
        return refusal(GrpcStatus(GRPC_INVALID_ARGUMENT, String(INVALID_REQUEST)))
    var message: List[UInt8]
    try:
        if _is_set_desired(index):
            if not is_utf8(request.body):
                return refusal(GrpcStatus(GRPC_INVALID_ARGUMENT, String(INVALID_REQUEST)))
            var json = without_null_targets(text_of(request.body))
            message = request_message(index, Span(json.as_bytes()))
        else:
            message = request_message(index, Span(request.body))
    except status:
        return refusal(status)
    var answer = operator_call(api, index, admitted, Span(message))
    if answer.status.code != GRPC_OK:
        return refusal(answer.status)
    try:
        return success(response_json(index, Span(answer.body)))
    except status:
        return refusal(status)
