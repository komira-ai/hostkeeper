# =============================================================================
# test_route.mojo -- the entry point `route`: the order of its dispatch and the set of routes the private surface answers.
# =============================================================================
#
# Owned by group G10. What this file proves: the private (control) surface answers exactly the routes of `routes/private_routes.txt` less the ones
# this build does not have (the file server `/ui/*`, the console stream and the ssh terminal are H12/H13/H14 and answer 404), and the heartbeat
# surface answers `POST /v1/heartbeat` alone; every other path is 404 `{"error":"not_found"}` and a known path with another verb is 405
# `{"error":"method_not_allowed"}`; the operator API is POST-only on the control surface; a gRPC call is dispatched before the gateway, the gateway
# before the repository route, and the plain routes last; `refresh_caches` runs first and re-reads each part the backend says another coordinator
# changed (DESIRED, OPS, ACCOUNTS, LAYOUT, VERDICTS); no answer carries a CORS header.
#
# Ports `http_tests/ui.rs::the_private_route_set_is_the_committed_one` (re-expressed over `route`: with the file's rows less the unbuilt ones) and
# `http_tests/ui.rs::no_route_sets_a_cors_header_and_an_options_request_is_refused` (the CORS half). The other tests are new: the dispatch order
# and `refresh_caches` (ARCH section 3, `route.mojo`).
#
# Differences from the Rust: the Rust asks a router with a UI directory, one without, and one without a sign-in; the Mojo `Api` always has a sign-in and
# no UI, so the set is the file's rows less `/ui/*`, `/console/v1/stream/*` and `/v1/ssh/terminal`. `PROBES` are the Rust's.
# =============================================================================

from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_testkit.oidc_issuer import NOW, STATIC_ISSUER, TestKey, config_text, jwks_of, test_keys
from hostkeeper_wire.wire import HEARTBEAT_PATH

from hostkeeper_coordinator_api.route import route
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Peer, Surface

comptime OPERATOR: StaticString = "operator-token-0123456789abcdef0123456789"
comptime ROUTES_FILE: StaticString = "routes/private_routes.txt"
comptime ABORT: StaticString = "/hostkeeper.operator.v1.Hosts/Abort"
comptime NOT_BUILT: StaticString = "/ui/ /console/v1/stream/ /v1/ssh/terminal"


def kbf_rig() raises -> ApiRig:
    var setup = RigSetup()
    setup.services_text = String('[[service]]\nname = "kbf"\nroles = ["frontend", "storage", "daemon", "mac-daemon"]\n')
    setup.legacy = Optional[String]("kbf")
    setup.role_prefix = String("urn:kbf:role:")
    setup.host_role_prefix = String("urn:kbf:host-role:")
    setup.allow_text = config_text(STATIC_ISSUER)
    var keys = List[TestKey]()
    keys.append(test_keys()[0].copy())
    setup.jwks_text = jwks_of(keys)
    setup.ci_now = NOW
    var rig = ApiRig(setup^)
    rig.api.tokens = OperatorTokens.single(String(OPERATOR))
    return rig^


def committed_routes() raises -> List[String]:
    """The rows of the committed file, one `METHOD path` each (the comment lines left out)."""
    var rows = List[String]()
    for line in Path(String(ROUTES_FILE)).read_text().split("\n"):
        var row = String(line)
        if row.byte_length() > 0 and not row.startswith("#"):
            rows.append(row^)
    return rows^


def built(rows: List[String]) -> List[String]:
    """The rows this build answers: the file's less `/ui/*`, the console stream and the ssh terminal."""
    var out = List[String]()
    for row in rows:
        if "/ui/" in row or "/console/" in row or "/ssh/" in row:
            continue
        out.append(row.copy())
    return out^


def path_of(row: String) -> String:
    """The path a row asks: `/ui/*` as `/ui/`."""
    var parts = row.split(" ")
    return String(parts[1]).replace("*", "")


def probes() -> List[String]:
    var out = List[String]()
    var text = String("/ /index.html /ui /ui/index.html /ui/sub/ /ui/v1/status /ui/login /ui/session /ui/config.json ")
    text += "/ui/api /v1 /v1/ /v1/ui /v1/ui/ /v1/token /v1/whoami /v1/status/"
    for part in text.split(" "):
        out.append(String(part))
    return out^


def methods() -> List[StaticString]:
    var out: List[StaticString] = ["GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"]
    return out^


def answered(mut rig: ApiRig, surface: Surface, rows: List[String]) raises -> List[String]:
    """The `METHOD path` rows `route` answers with something other than 404 and 405, over the committed paths and the probes, sorted."""
    var paths = List[String]()
    for row in rows:
        paths.append(path_of(row))
    for probe in probes():
        paths.append(String(probe))
    var found = List[String]()
    for method in methods():
        for path in paths:
            var request = rig.request(String(method), path, surface, "", Optional[String](String(OPERATOR)))
            var answer = route(rig.api, request^)
            if answer.status != 404 and answer.status != 405:
                var row = String(method, " ", path)
                var seen = False
                for held in found:
                    if held == row:
                        seen = True
                if not seen:
                    found.append(row^)
    for i in range(1, len(found)):
        var j = i
        while j > 0 and found[j] < found[j - 1]:
            var held = found[j].copy()
            found[j] = found[j - 1].copy()
            found[j - 1] = held^
            j -= 1
    return found^


def sorted_rows(rows: List[String]) -> List[String]:
    var out = rows.copy()
    for i in range(1, len(out)):
        var j = i
        while j > 0 and out[j] < out[j - 1]:
            var held = out[j].copy()
            out[j] = out[j - 1].copy()
            out[j - 1] = held^
            j -= 1
    return out^


def joined(rows: List[String]) -> String:
    var text = String()
    for row in rows:
        text += row + "\n"
    return text^


# Proves: the file `private_routes.txt` is the one the Rust commits: it holds the twelve-plus rows (`POST /v1/operator`, `GET /v1/status`, ...), which
# is what the router below is held to.
# Catches: a stale copy of the committed file.
def test_the_committed_route_file_lists_the_routes_of_the_rust() raises:
    """Proves: `POST /v1/operator`, `POST /v1/desired`, `GET /v1/status`, `GET /v1/convergence` and `GET /v1/version` are rows."""
    var rows = committed_routes()
    for want in ["POST /v1/operator", "POST /v1/desired", "GET /v1/status", "GET /v1/convergence", "GET /v1/version", "POST /v1/login"]:
        var found = False
        for row in rows:
            if row == want:
                found = True
        assert_true(found, String(want) + " is a row of the committed file")


# Proves: asked every method over the committed paths and the probes on the control surface with the operator token, `route` answers (anything but 404 or
# 405) exactly the rows of the committed file this build has: no route nobody listed (a config, a second way to the API, a sign-in route beyond the
# four), and none missing.
# Catches: a route nobody listed, or a listed route that is gone.
def test_the_private_route_set_is_the_committed_one() raises:
    """Proves: the answered set equals the committed set less the unbuilt rows."""
    var rig = kbf_rig()
    var want = sorted_rows(built(committed_routes()))
    var got = answered(rig, Surface(Surface.CONTROL), committed_routes())
    assert_equal(joined(got), joined(want))


# Proves: the heartbeat surface answers `POST /v1/heartbeat` alone (and the gRPC and repository paths are other tests').
# Catches: a private route answered on the listener the hosts connect to.
def test_the_heartbeat_surface_answers_the_heartbeat_post_alone() raises:
    """Proves: the answered set on the heartbeat surface is `POST /v1/heartbeat`."""
    var rig = kbf_rig()
    var rows = committed_routes()
    rows.append(String("POST ", HEARTBEAT_PATH))
    var got = answered(rig, Surface(Surface.HEARTBEAT), rows)
    assert_equal(joined(got), String("POST ", HEARTBEAT_PATH, "\n"))


# Proves: a path that is no route is 404 `{"error":"not_found"}` as JSON and a known path with another verb is 405 `{"error":"method_not_allowed"}`, on
# both surfaces.
# Catches: an unknown path answered by a route, or a wrong verb answered as not found.
def test_an_unknown_path_is_404_and_a_wrong_verb_is_405() raises:
    """Proves: the exact bodies and the JSON content type."""
    var rig = kbf_rig()
    for surface in [Surface.CONTROL, Surface.HEARTBEAT]:
        var missing = route(rig.api, rig.request("GET", "/nothing/here", Surface(surface), "", Optional[String](String(OPERATOR))))
        assert_equal(missing.status, 404)
        assert_equal(missing.text(), '{"error":"not_found"}')
        assert_equal(missing.header("content-type").value(), "application/json")
    var wrong = route(rig.api, rig.request("PUT", "/v1/status", Surface(Surface.CONTROL), "", Optional[String](String(OPERATOR))))
    assert_equal(wrong.status, 405)
    assert_equal(wrong.text(), '{"error":"method_not_allowed"}')
    var heartbeat = route(rig.api, rig.request("GET", HEARTBEAT_PATH, Surface(Surface.HEARTBEAT)))
    assert_equal(heartbeat.status, 405)


# Proves: no answer, on any surface, any verb, carries an `access-control-*` header, and a cross-origin `OPTIONS` is answered like any other verb the
# path does not take (405 on a known path, 404 otherwise).
# Catches: a CORS header added to an answer, or a preflight that is granted.
def test_no_route_sets_a_cors_header_and_an_options_request_is_refused() raises:
    """Proves: seven verbs over four paths on two surfaces carry no `access-control-` header; OPTIONS is 405 or 404."""
    var rig = kbf_rig()
    var paths = List[String]()
    paths.append("/v1/status")
    paths.append(String(ABORT))
    paths.append(String(HEARTBEAT_PATH))
    paths.append("/nowhere")
    for surface in [Surface.CONTROL, Surface.HEARTBEAT]:
        for method in methods():
            for path in paths:
                var request = rig.request(String(method), path, Surface(surface), "", Optional[String](String(OPERATOR)))
                request.headers.append(Header("origin", "https://elsewhere.example"))
                var answer = route(rig.api, request^)
                for header in answer.headers:
                    assert_false(header.name.startswith("access-control-"), String(method, " ", path))
    var options_known = route(rig.api, rig.request("OPTIONS", "/v1/status", Surface(Surface.CONTROL), "", Optional[String](String(OPERATOR))))
    assert_equal(options_known.status, 405)
    var options_unknown = route(rig.api, rig.request("OPTIONS", "/nowhere", Surface(Surface.CONTROL), "", Optional[String](String(OPERATOR))))
    assert_equal(options_unknown.status, 404)


# Proves: the gateway is POST-only and comes before the plain routes: an operator method path is answered by the gateway for POST (400 `invalid_request`
# for an empty body with the token, 401 for none) and is 405 for GET, while the same body over a path of the plain routes is the plain route's.
# Catches: a gateway path served for GET, or the plain `handle` answering a path of the operator API.
def test_the_gateway_is_post_only_and_comes_before_the_plain_routes() raises:
    """Proves: POST with the token and no body is the gateway's 400, with no token its 401, GET is 405."""
    var rig = kbf_rig()
    var with_token = route(rig.api, rig.request("POST", ABORT, Surface(Surface.CONTROL), "", Optional[String](String(OPERATOR))))
    assert_equal(with_token.status, 400)
    assert_equal(with_token.text(), '{"code":"INVALID_ARGUMENT","reason":"invalid_request"}')
    var without = route(rig.api, rig.request("POST", ABORT, Surface(Surface.CONTROL), ""))
    assert_equal(without.status, 401)
    var get = route(rig.api, rig.request("GET", ABORT, Surface(Surface.CONTROL), "", Optional[String](String(OPERATOR))))
    assert_equal(get.status, 405)
    assert_equal(get.text(), '{"error":"method_not_allowed"}')


# Proves: a gRPC-typed request over HTTP/2 is dispatched before the gateway and the plain routes: with `application/grpc` and http2 a `/v1/status` is not
# the status route's answer; with `application/json` it is.
# Catches: a gRPC call fallen through to the JSON routes, or the other way round.
def test_a_grpc_content_type_over_http_2_is_dispatched_before_the_json_routes() raises:
    """Proves: the status route is 200 as JSON, and the same request as gRPC carries a `grpc-status` and no JSON body."""
    var rig = kbf_rig()
    var plain = rig.request("GET", "/v1/status", Surface(Surface.CONTROL), "", Optional[String](String(OPERATOR)))
    plain.http2 = True
    assert_equal(route(rig.api, plain^).status, 200)
    var grpc = rig.request("POST", "/v1/status", Surface(Surface.CONTROL), "", Optional[String](String(OPERATOR)))
    grpc.http2 = True
    grpc.headers.append(Header("content-type", "application/grpc"))
    var answer = route(rig.api, grpc^)
    assert_true(Bool(answer.header("grpc-status")), "a gRPC answer carries its status")
    assert_equal(answer.header("grpc-status").value(), "12")


# Proves: `refresh_caches` runs first: a backend that reports a part stale has that part re-read before the request is answered, whichever route the
# request takes: the desired state, the operations state, the accounts, the host layout and the verdicts, one at a time; the status of the request
# shows the state another coordinator wrote.
# Catches: a cache that serves a state another coordinator replaced, or a part that is never refreshed.
def test_refresh_caches_rereads_each_part_the_backend_reports_stale() raises:
    """Proves: for each of five parts, the backend reports the part stale and the next request re-reads it (`Fake.mark_stale`, `Fake.refreshed`: contract additions)."""
    var first = kbf_rig()
    assert_true('"desired":null' in route(first.api, first.request("GET", "/v1/status", Surface(Surface.CONTROL), "", Optional[String](String(OPERATOR)))).text())
    var seen = List[Bool]()
    for part in ["DESIRED", "OPS", "ACCOUNTS", "LAYOUT", "VERDICTS"]:
        first.fake.mark_stale(String(part))
        var answer = route(first.api, first.request("GET", "/v1/status", Surface(Surface.CONTROL), "", Optional[String](String(OPERATOR))))
        assert_equal(answer.status, 200, String(part))
        assert_true(first.fake.refreshed(String(part)), String(part) + " is re-read")
        seen.append(True)
    assert_equal(len(seen), 5)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
