# =============================================================================
# gateway_status.mojo -- the gateway's answers: the gRPC code to HTTP status table, and the JSON a refusal is written as.
# =============================================================================
#
# The port of the response builders of crates/hostkeeper-coordinator/src/grpc/gateway.rs: `STATUS_TABLE` (docs/gateway.md between
# `<!-- status-table -->` and `<!-- /status-table -->`), `respond`, `success` and `refusal`.
#
#   respond(http, body)   the status `http`, the one header `content-type: application/json`, the body bytes; nothing else (no CORS
#                         header, no charset)
#   success(json)         `respond(200, json)`
#   refusal(status)       the HTTP status of the code, and the body `{"code":"<NAME>","reason":"<message>"}`: compact, `code` first, the
#                         reason written as serde_json writes a string (komira's `write_json_string` escapes the same set: `"` and `\`,
#                         the short forms for LF, CR, TAB, BS and FF, `\u00xx` in lower case for the other controls below 0x20, and
#                         `/`, DEL and non-ASCII text raw)
#
# The table is 17 rows, one per code of the gRPC spec. A code past 16 answers as UNKNOWN does (HTTP 500, name UNKNOWN), as komira's
# own mapping does: the Rust indexes its table with a code that is always 0 to 16. UNKNOWN, INTERNAL and DATA_LOSS are the HTTP 500
# rows, and the rows a code has no branch for.
#
# Not `connect.build_connect_error_json`: its body is `{"code":"<lower case connect name>","message":...}`, another shape.
# =============================================================================

from json import write_json_string

from hostkeeper_coordinator_api.grpc_status import (
    GRPC_ABORTED,
    GRPC_ALREADY_EXISTS,
    GRPC_CANCELLED,
    GRPC_DATA_LOSS,
    GRPC_DEADLINE_EXCEEDED,
    GRPC_FAILED_PRECONDITION,
    GRPC_INTERNAL,
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_OK,
    GRPC_OUT_OF_RANGE,
    GRPC_PERMISSION_DENIED,
    GRPC_RESOURCE_EXHAUSTED,
    GRPC_UNAUTHENTICATED,
    GRPC_UNAVAILABLE,
    GRPC_UNIMPLEMENTED,
    GrpcStatus,
)
from hostkeeper_coordinator_api.types import ApiResponse

comptime JSON_CONTENT_TYPE: StaticString = "application/json"
"""The content type of every gateway answer, exactly this text."""


def http_of(code: UInt8) -> Int:
    """The HTTP status the gateway answers a gRPC code with (the `STATUS_TABLE` of gateway.rs, docs/gateway.md)."""
    if code == GRPC_OK:
        return 200
    if code == GRPC_CANCELLED:
        return 499
    if code == GRPC_INVALID_ARGUMENT or code == GRPC_FAILED_PRECONDITION or code == GRPC_OUT_OF_RANGE:
        return 400
    if code == GRPC_DEADLINE_EXCEEDED:
        return 504
    if code == GRPC_NOT_FOUND:
        return 404
    if code == GRPC_ALREADY_EXISTS or code == GRPC_ABORTED:
        return 409
    if code == GRPC_PERMISSION_DENIED:
        return 403
    if code == GRPC_RESOURCE_EXHAUSTED:
        return 429
    if code == GRPC_UNIMPLEMENTED:
        return 501
    if code == GRPC_UNAVAILABLE:
        return 503
    if code == GRPC_UNAUTHENTICATED:
        return 401
    return 500


def name_of(code: UInt8) -> String:
    """The name of a gRPC code as docs/gateway.md writes it (`NOT_FOUND`); UNKNOWN for UNKNOWN and for a code past 16."""
    if code == GRPC_OK:
        return "OK"
    if code == GRPC_CANCELLED:
        return "CANCELLED"
    if code == GRPC_INVALID_ARGUMENT:
        return "INVALID_ARGUMENT"
    if code == GRPC_DEADLINE_EXCEEDED:
        return "DEADLINE_EXCEEDED"
    if code == GRPC_NOT_FOUND:
        return "NOT_FOUND"
    if code == GRPC_ALREADY_EXISTS:
        return "ALREADY_EXISTS"
    if code == GRPC_PERMISSION_DENIED:
        return "PERMISSION_DENIED"
    if code == GRPC_RESOURCE_EXHAUSTED:
        return "RESOURCE_EXHAUSTED"
    if code == GRPC_FAILED_PRECONDITION:
        return "FAILED_PRECONDITION"
    if code == GRPC_ABORTED:
        return "ABORTED"
    if code == GRPC_OUT_OF_RANGE:
        return "OUT_OF_RANGE"
    if code == GRPC_UNIMPLEMENTED:
        return "UNIMPLEMENTED"
    if code == GRPC_INTERNAL:
        return "INTERNAL"
    if code == GRPC_UNAVAILABLE:
        return "UNAVAILABLE"
    if code == GRPC_DATA_LOSS:
        return "DATA_LOSS"
    if code == GRPC_UNAUTHENTICATED:
        return "UNAUTHENTICATED"
    return "UNKNOWN"


def respond(http: Int, var body: List[UInt8]) -> ApiResponse:
    """The answer of status `http` whose body is `body`: `content-type: application/json` and no other header."""
    var answer = ApiResponse.of_text(http, String(JSON_CONTENT_TYPE), "")
    answer.body = body^
    return answer^


def success(json: String) -> ApiResponse:
    """The 200 answer whose body is the JSON text `json`."""
    return respond(200, List[UInt8](json.as_bytes()))


def refusal(status: GrpcStatus) -> ApiResponse:
    """The answer to a call that was refused with `status`: the HTTP status of its code and the body `{"code":"<NAME>","reason":"<message>"}`."""
    var body = List[UInt8]()
    body.extend(Span(String('{"code":"').as_bytes()))
    body.extend(Span(name_of(status.code).as_bytes()))
    body.extend(Span(String('","reason":').as_bytes()))
    write_json_string(body, status.message)
    body.append(UInt8(ord("}")))
    return respond(http_of(status.code), body^)
