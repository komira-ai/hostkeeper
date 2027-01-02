# =============================================================================
# test_ssh_terminal_route.mojo -- the decision of `GET /v1/ssh/terminal` (ssh_terminal_route.mojo).
# =============================================================================
#
# Proves that the route keeps what crates/hostkeeper-coordinator/src/ssh_terminal_route_tests.rs pins of its decision, as a function of
# the parts of the request that the api package reads (the route is a pure function here: `terminal_route(parts, patience)`).
#
# Ports, under their Rust names: `each_refusal_before_the_upgrade_has_its_status_and_its_body` (each case of the table, over the parts
# a request with those headers gives) and, of `the_route_is_not_served_without_ssh_a_sign_in_or_the_private_surface`, the 404
# `not_configured` of a coordinator with no SSH CA.
# Not here: the rest of `the_route_is_not_served_without_ssh_a_sign_in_or_the_private_surface` (the 405 of another method, the 404 of the
# heartbeat surface and of a coordinator with no sign-in are the api package's routing, before the route is asked),
# `a_good_request_is_upgraded_and_the_connection_then_carries_the_terminal`,
# `the_listener_serves_the_upgrade_on_an_http1_connection` and `an_upgraded_connection_holds_its_slot_until_the_terminal_ends` (the
# header reading, the upgrade of the connection and the listener's slot are the api step's; the terminal that follows is
# test_ssh_terminal.mojo's).
# Differences: the cookie, the origin and the `Sec-Fetch-Site` are read by the api package into `session` and `own_origin`, so a case of
# the Rust table that is one of those reads is a case of the parts; the handshake headers are given to `websocket_head`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_ssh.ssh_terminal_route import (
    HeaderLine,
    HeldSession,
    TerminalParts,
    TerminalRoute,
    host_of,
    terminal_route,
    upgrade_headers,
    websocket_head,
)

comptime KEY: StaticString = "dGhlIHNhbXBsZSBub25jZQ=="
"""The key of the RFC's sample handshake."""
comptime ACCEPT: StaticString = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
"""The accept key it gets."""


def good_headers() -> List[HeaderLine]:
    var out = List[HeaderLine]()
    out.append(HeaderLine("Upgrade", "websocket"))
    out.append(HeaderLine("Connection", "Upgrade"))
    out.append(HeaderLine("Sec-WebSocket-Version", "13"))
    out.append(HeaderLine("Sec-WebSocket-Key", String(KEY)))
    return out^


def headers_without(name: String) -> List[HeaderLine]:
    var out = List[HeaderLine]()
    var all = good_headers()
    for i in range(len(all)):
        if all[i].name != name:
            out.append(all[i].copy())
    return out^


def good_parts() -> TerminalParts:
    return TerminalParts(
        False,
        Optional[HeldSession](HeldSession("session-key", "operator", "the-csrf", False)),
        True,
        True,
        websocket_head(good_headers()),
        "host=node-07",
        True,
        True,
    )


def expect(parts: TerminalParts, status: Int, code: String, label: String) raises:
    var route = terminal_route(parts, 10)
    assert_equal(route.status, status, label)
    assert_equal(route.code, code, label)
    assert_false(route.upgrades(), label)
    assert_false(Bool(route.start), label)
    assert_equal(route.body(), String('{"error":"', code, '"}'), label)


def test_each_refusal_before_the_upgrade_has_its_status_and_its_body() raises:
    """Proves: each refusal before the upgrade is a status with its exact body, in the order of the checks: a bearer is 403
    `forbidden`; no session is 401 `sign_in_required`; an origin that is not the listener's own is 403 `csrf`; a session that must
    change its password is 403 `password_change_required`; a user whose name is no operator's is 403 `forbidden`; a request that is no
    HTTP/1.1 WebSocket opening (each header missing or wrong, and HTTP/2), or names no host (no `host`, an empty one, only another
    parameter), is 400 `bad_request`; a coordinator with no SSH CA is 404 `not_configured`; a request that no listener handed its
    coordinator to is 500 `internal`.

    Catches: an upgrade accepted for a bearer, a page of another origin, a session that must change its password, or a request that is
    no WebSocket; and a body that differs from the closed set of codes.
    """
    var bearer = good_parts()
    bearer.has_authorization = True
    expect(bearer, 403, "forbidden", "a bearer beside the cookie")
    var bearer_first = good_parts()
    bearer_first.has_authorization = True
    bearer_first.session = Optional[HeldSession]()
    expect(bearer_first, 403, "forbidden", "a bearer alone: checked before the session")

    var none = good_parts()
    none.session = Optional[HeldSession]()
    expect(none, 401, "sign_in_required", "no cookie or an unknown one")

    var foreign = good_parts()
    foreign.own_origin = False
    expect(foreign, 403, "csrf", "no, a foreign or an http origin, or a cross-site fetch")

    var must = good_parts()
    must.session = Optional[HeldSession](HeldSession("k", "operator", "c", True))
    expect(must, 403, "password_change_required", "a session that must change its password")

    var stranger = good_parts()
    stranger.session = Optional[HeldSession](HeldSession("k", "Not A Name", "c", False))
    expect(stranger, 403, "forbidden", "a user whose name is no operator's")

    for name in ["Upgrade", "Connection", "Sec-WebSocket-Key", "Sec-WebSocket-Version"]:
        var parts = good_parts()
        parts.head = websocket_head(headers_without(String(name)))
        expect(parts, 400, "bad_request", String("no ", name))
    var old = good_headers()
    old[2] = HeaderLine("Sec-WebSocket-Version", "12")
    var version = good_parts()
    version.head = websocket_head(old)
    expect(version, 400, "bad_request", "version 12")
    var http2 = good_parts()
    http2.http11 = False
    expect(http2, 400, "bad_request", "HTTP/2")

    for query in ["", "host=", "service=web"]:
        var parts = good_parts()
        parts.query = String(query)
        expect(parts, 400, "bad_request", String("the query '", query, "'"))

    var bare = good_parts()
    bare.configured = False
    expect(bare, 404, "not_configured", "a coordinator with no SSH CA")

    var orphan = good_parts()
    orphan.query = "service=x&host=node-07"
    orphan.shared = False
    expect(orphan, 500, "internal", "no listener handed the coordinator over")


def test_a_good_request_is_upgraded_with_the_accept_key_and_the_terminal_start() raises:
    """Proves: a good request is upgraded (`101`) with the accept key of its handshake key, and the start the terminal gets holds the
    session's user, key and CSRF token, the host of the query (among other parameters) and the patience given; the `101` carries
    `Connection: Upgrade`, `Upgrade: websocket`, the accept key and `Cache-Control: no-store`.

    Catches: a terminal started for another session or host than the request's, and an accept key that is not the handshake's.
    """
    var parts = good_parts()
    parts.query = "service=x&host=node-07"
    var route = terminal_route(parts, 10)
    assert_true(route.upgrades())
    assert_equal(route.status, 101)
    assert_equal(route.accept, String(ACCEPT))
    var start = route.start.value().copy()
    assert_equal(start.operator, "operator")
    assert_equal(start.session, "session-key")
    assert_equal(start.csrf, "the-csrf")
    assert_equal(start.host, "node-07")
    assert_equal(start.patience_secs, 10)
    var headers = upgrade_headers(route.accept)
    assert_equal(len(headers), 4)
    assert_equal(headers[0].name, "Connection")
    assert_equal(headers[0].value, "Upgrade")
    assert_equal(headers[1].name, "Upgrade")
    assert_equal(headers[1].value, "websocket")
    assert_equal(headers[2].name, "Sec-WebSocket-Accept")
    assert_equal(headers[2].value, String(ACCEPT))
    assert_equal(headers[3].name, "Cache-Control")
    assert_equal(headers[3].value, "no-store")


def test_the_host_of_a_query_is_the_first_host_parameter() raises:
    """Proves: the host is the value of `host=` among `&`-separated pairs; an empty one or none is no host.

    Catches: a host read from a pair that only ends with `host`, and an empty host taken as one.
    """
    assert_equal(host_of("host=a").value(), "a")
    assert_equal(host_of("x=1&host=b&y=2").value(), "b")
    assert_false(Bool(host_of("")))
    assert_false(Bool(host_of("host=")))
    assert_false(Bool(host_of("ghost=a")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
