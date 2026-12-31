# =============================================================================
# beat_json.mojo -- the parts of a heartbeat's size-measuring JSON that need only
# the types below `beat`.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-link/src/beat.rs and health.rs that
# write one fact as JSON with the gRPC message's field names: a service's restarts
# (`health::restarts_json`), the repositories report, and a drift. `beat` writes the
# whole heartbeat with them (`Heartbeat.to_json`) and holds the bound (`fit`): a
# method cannot live in another module than its struct, and this module is imported
# by `beat`, so it cannot hold the functions of `Heartbeat`.
#
# Not ported: `health_json` and the JSON of the cut reports (host health, probe,
# BMC, serial console, maintenance, operator keys, prerequisites, SSH; step H18,
# design section 4).
#
# `Oversize`, `MAX_HEARTBEAT_BYTES` and `MAX_SERVICES_PER_HEARTBEAT` are imported here
# from `ports` for the callers that look for them next to the JSON.
# =============================================================================

from hostkeeper_proto.host_health import ServiceRestarts

from hostkeeper_link._json_out import JsonObject, quoted_or_null
from hostkeeper_link.ports import (
    Drift,
    MAX_HEARTBEAT_BYTES,
    MAX_SERVICES_PER_HEARTBEAT,
    Oversize,
)
from hostkeeper_link.repositories import RepositoriesReport


def restarts_json(restarts: ServiceRestarts) -> String:
    """A service's restarts as `restarts`: the field names of the gRPC message, every field present (`exit_status` is `null`
    when none)."""
    var json = JsonObject()
    json.put_u64("count", UInt64(restarts.count))
    json.put_u64("recent", UInt64(restarts.recent))
    json.put_string("last_result", restarts.last_result)
    if restarts.exit_status:
        json.put("exit_status", String(restarts.exit_status.value()))
    else:
        json.put("exit_status", "null")
    return json.text()


def drift_json(drift: Drift) -> String:
    """A service's drift: the version found and the one recorded, each a string or `null`."""
    var json = JsonObject()
    json.put("found", quoted_or_null(drift.found.copy()))
    json.put("recorded", quoted_or_null(drift.recorded.copy()))
    return json.text()


def repositories_json(report: RepositoriesReport) -> String:
    """The repositories report as the heartbeat's JSON counts it: its generation and digest, and the last refusal or `null`."""
    var refused = String("null")
    if report.refused:
        var refusal = JsonObject()
        refusal.put_u64("generation", report.refused.value().generation)
        refusal.put_string("digest", report.refused.value().digest)
        refusal.put_string("reason", report.refused.value().reason)
        refused = refusal.text()
    var json = JsonObject()
    json.put_u64("generation", report.generation)
    json.put_string("digest", report.digest)
    json.put("refused", refused)
    return json.text()
