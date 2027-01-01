# =============================================================================
# version_route.mojo -- `GET /v1/version`: the version and commit of this coordinator, and `at_least=`.
# =============================================================================
#
# The port of `answer_for` of crates/hostkeeper-coordinator/src/version_route.rs. No query: 200 `{"version","commit"}`. The query
# `at_least=<version>`: that 200 when the coordinator's version is at least that one by `Version.release_numbers`, else 409
# `{"error":"coordinator_older","version","commit"}`. Any other query, or a version that does not parse: 400 `{"error":"bad_request"}`.
#
# Difference from the Rust: the query is a `String`, so a bare `?` (the Rust `Some("")`) reads as no query.
# =============================================================================

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_api.answers import error_answer, json_answer, json_quote
from hostkeeper_coordinator_api.types import ApiResponse

comptime COORDINATOR_OLDER: StaticString = "coordinator_older"
"""The reason of the 409: the coordinator is older than the version asked for."""

comptime _AT_LEAST: StaticString = "at_least="


def _said(version: String, commit: String, older: Bool) -> String:
    var out = String("{")
    if older:
        out += String('"error":', json_quote(String(COORDINATOR_OLDER)), ",")
    out += String('"version":', json_quote(version), ',"commit":', json_quote(commit), "}")
    return out^


def answer_for(version: String, commit: String, query: String) -> ApiResponse:
    """The answer to `GET /v1/version` with `query` for a coordinator of `version` built from `commit`."""
    if len(query.as_bytes()) == 0:
        return json_answer(200, _said(version, commit, False))
    if not query.startswith(_AT_LEAST):
        return error_answer(400, "bad_request")
    var asked: Version
    var running: Version
    try:
        asked = Version.parse(String(query[byte = _AT_LEAST.byte_length() :]))
        running = Version.parse(version)
    except:
        return error_answer(400, "bad_request")
    if running.at_least(asked):
        return json_answer(200, _said(version, commit, False))
    return json_answer(409, _said(version, commit, True))
