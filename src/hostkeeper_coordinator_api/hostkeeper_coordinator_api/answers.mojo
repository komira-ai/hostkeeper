# =============================================================================
# answers.mojo -- the answers every plain route builds, and the bearer of `authorization`.
# =============================================================================
#
# The port of `json`, `error` and `bearer_in` of crates/hostkeeper-coordinator/src/http.rs. An answer is a status, the header
# `content-type: application/json` and a body; no answer sets an `access-control-*` header.
#
# Differences from the Rust: `json_answer` takes the JSON text the route wrote (the routes of this package write their own text, in
# the key order the Rust's serde types give), not a value to serialize. `bearer_in` reads an `ApiRequest`, and drops a token over
# `MAX_BEARER_BYTES`, which the Rust gRPC front does for its own bearer only.
# =============================================================================

from json import write_json_string

from hostkeeper_coordinator_api.limits import MAX_BEARER_BYTES
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse

comptime _BEARER_PREFIX: StaticString = "Bearer "


def json_quote(text: String) -> String:
    """`text` as a JSON string, quotes included, escaped as serde_json escapes it."""
    var out = List[UInt8]()
    write_json_string(out, text)
    return String(unsafe_from_utf8=Span(out))


def json_answer(status: Int, json: String) -> ApiResponse:
    """An answer of `status` whose body is the JSON text `json`."""
    return ApiResponse.json(status, json)


def error_answer(status: Int, code: String) -> ApiResponse:
    """An answer of `status` whose body is `{"error":"<code>"}`."""
    return ApiResponse.json(status, String('{"error":', json_quote(code), "}"))


def bearer_in(request: ApiRequest) -> Optional[String]:
    """The token of the first `authorization` header when its value starts with `Bearer `; none for no header, another scheme, or a
    token over `MAX_BEARER_BYTES`."""
    var value = request.header("authorization")
    if not value:
        return Optional[String]()
    var text = value.take()
    if not text.startswith(_BEARER_PREFIX):
        return Optional[String]()
    var token = String(text[byte = _BEARER_PREFIX.byte_length() :])
    if len(token.as_bytes()) > MAX_BEARER_BYTES:
        return Optional[String]()
    return Optional[String](token^)
