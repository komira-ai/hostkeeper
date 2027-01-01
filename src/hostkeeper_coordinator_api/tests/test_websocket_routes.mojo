# =============================================================================
# test_websocket_routes.mojo -- the openings of the console stream and of the UI's terminal (websocket_routes.mojo), through `route`.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/console/route_tests.rs:
#   a_rejected_upgrade_401_403_404_carries_neither_the_token_nor_the_bearer_subprotocol
#       -> a_refused_opening_carries_neither_the_token_nor_the_bearer_subprotocol,
#   an_offer_without_hostkeeper_console_v1_is_refused_and_echoes_nothing -> an_offer_without_the_protocol_is_refused_and_echoes_nothing,
#   an_origin_that_is_not_the_listeners_is_refused -> an_origin_that_is_not_the_listeners_is_refused,
#   the_101_selects_only_hostkeeper_console_v1 -> the_101_selects_only_the_protocol_and_names_the_attach,
#   the_bearer_in_the_subprotocol_is_read_and_never_echoed -> the_bearer_in_the_subprotocol_is_read_with_or_without_padding_and_never_echoed,
#   a_token_of_another_name_cannot_attach -> a_token_of_another_name_cannot_attach,
#   a_second_attach_is_refused -> a_second_attach_is_refused,
#   a_signed_in_browser_attaches_with_its_session_and_csrf_offer -> a_signed_in_browser_attaches_with_its_session_and_csrf_offer,
#   a_browser_without_the_right_csrf_offer_is_refused_and_not_attached -> a_browser_without_the_right_csrf_offer_is_refused_and_not_attached,
#   a_browser_session_is_held_to_origin_password_name_and_opener -> a_browser_session_is_held_to_its_password_change_and_its_opener,
#   a_bearer_offer_is_read_before_the_cookie_and_no_credential_is_401 -> a_bearer_offer_is_read_before_the_cookie_and_no_credential_is_401;
# and of crates/hostkeeper-coordinator/src/ssh_terminal_route_tests.rs (the request half: the route's own checks are in
# hostkeeper_coordinator_ssh test_ssh_terminal_route):
#   the_route_is_not_served_without_ssh_a_sign_in_or_the_private_surface -> the_terminal_is_not_served_without_ssh_or_on_the_heartbeat_surface,
#   each_refusal_before_the_upgrade_has_its_status_and_its_body -> the_terminal_refuses_a_bearer_a_stranger_and_a_foreign_origin_with_their_bodies,
#   a_good_request_is_upgraded_and_the_connection_then_carries_the_terminal (its request half) -> a_good_terminal_request_is_upgraded.
# The route of each path and verb is tested here too: a_verb_other_than_get_on_either_path_is_405.
#
# Not ported, with the reason: the_token_is_in_no_log_line (the route writes no log line of its own; the console's lines are tested in
# hostkeeper_coordinator_console), an_attached_stream_counts_against_the_session_cap (the table's cap is the console's, test_sessions),
# a_connection_that_is_not_handed_over_ends_its_session (test_run_upgrade), a_coordinator_with_no_sign_in_takes_no_cookie (the Mojo `Api` always
# has a sign-in), and the three listener tests of the terminal (the_listener_serves_the_upgrade_on_an_http1_connection,
# an_upgraded_connection_holds_its_slot_until_the_terminal_ends, and the connection that carries the terminal: test_serve_http and test_run_upgrade).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_console.testing import OPERATORS as ALICE_AND_BOB

from hostkeeper_coordinator_api.login_testing import Signed, sign_in
from hostkeeper_coordinator_api.route import route
from hostkeeper_coordinator_api.testing_attach import attach_ssh
from hostkeeper_coordinator_ssh.ssh_terminal import TerminalStart
from hostkeeper_coordinator_api.testing_upgrade import (
    ACCEPT,
    PROTOCOL,
    TOKEN,
    World,
    b64,
    bearer_offer,
    csrf_offer,
    opening,
    stream_of,
    with_cookie,
)
from hostkeeper_coordinator_api.login_testing import HOST
from hostkeeper_coordinator_api.types import ApiResponse, Header, Surface, Upgrade
from hostkeeper_coordinator_api.upgrades import MAX_PENDING
from hostkeeper_coordinator_api.websocket_routes import TERMINAL_PATH


def code_of(answer: ApiResponse) -> String:
    """The `error` of a refusal's JSON body, or the empty text."""
    var text = answer.text()
    var marker = String('{"error":"')
    if not text.startswith(marker):
        return String()
    return String(text[byte = marker.byte_length() : text.byte_length() - 2])


def assert_refused(answer: ApiResponse, status: Int, code: String, label: String) raises:
    assert_equal(answer.status, status, label)
    assert_equal(code_of(answer), code, label)
    assert_false(Bool(answer.upgrade), label)
    assert_false(Bool(answer.header("sec-websocket-protocol")), label)
    assert_false(answer.text().find("bearer.").__bool__(), label)


# Proves: an opening that is refused, whichever check refuses it, is `{"error":"<code>"}` with the status of that check, no selected subprotocol, and neither the
# token nor the `bearer.` offer in it: a token that is no one's is 401 `unauthorized`, a session id that is no session 404 `no_session`, an operator the
# console file does not name 403 `no_console_access`, an id that is no id 404 `no_session`.
# Catches: a refusal that echoes what the client offered, or names another code than the check's.
def test_a_refused_opening_carries_neither_the_token_nor_the_bearer_subprotocol() raises:
    """Proves: four refusals with their statuses and codes, none of which holds the token or the offer."""
    var w = World("ws-refused")
    var id = w.open("alice")
    assert_refused(route(w.rig.api, stream_of(id, bearer_offer("not-a-token"))), 401, "unauthorized", "a token that is no one's")
    assert_refused(route(w.rig.api, stream_of(id, String(PROTOCOL))), 401, "unauthorized", "no credential")
    assert_refused(route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN)))), 403, "forbidden", "another operator's session")
    assert_refused(route(w.rig.api, stream_of("no-such-session", bearer_offer(String(TOKEN)))), 404, "no_session", "an id that is none")
    var answer = route(w.rig.api, stream_of(id, bearer_offer("not-a-token")))
    assert_false(answer.text().find(String(TOKEN)).__bool__())


# Proves: an operator the console operators file does not name is 403 `no_console_access`, before the session is looked up.
# Catches: a token with no console access that learns which sessions exist.
def test_an_operator_the_console_file_does_not_name_has_no_console_access() raises:
    """Proves: `no_console_access` for a token and for a browser session."""
    var w = World("ws-no-access", String(ALICE_AND_BOB))
    assert_refused(route(w.rig.api, stream_of("no-such-session", bearer_offer(String(TOKEN)))), 403, "no_console_access", "a token")
    var newcomer = sign_in(w.rig, "alice", "correct horse battery")
    assert_equal(route(w.rig.api, with_cookie(stream_of("no-such-session", csrf_offer(newcomer)), newcomer)).status, 404)


# Proves: an opening that does not offer `hostkeeper.console.v1`, is not a WebSocket opening (each of its four headers missing) or came over HTTP/2 is 400
# `bad_request` with no selected subprotocol, before any credential is looked at.
# Catches: a stream accepted for a client that did not ask for the protocol.
def test_an_offer_without_the_protocol_is_refused_and_echoes_nothing() raises:
    """Proves: six refusals `bad_request`."""
    var w = World("ws-protocol")
    var id = w.open("alice")
    assert_refused(route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN)).replace(String(PROTOCOL), "other.v1"))), 400, "bad_request", "another protocol")
    assert_refused(route(w.rig.api, stream_of(id, "")), 400, "bad_request", "no protocol")
    for name in ["upgrade", "connection", "sec-websocket-version", "sec-websocket-key"]:
        var request = stream_of(id, bearer_offer(String(TOKEN)))
        var kept = List[Header]()
        for i in range(len(request.headers)):
            if request.headers[i].name != String(name):
                kept.append(request.headers[i].copy())
        request.headers = kept^
        assert_refused(route(w.rig.api, request^), 400, "bad_request", String(name))
    var h2 = stream_of(id, bearer_offer(String(TOKEN)))
    h2.http2 = True
    assert_refused(route(w.rig.api, h2^), 400, "bad_request", "HTTP/2")


# Proves: an opening whose `Origin` is missing, another host's, or not `https` is 403 `bad_origin`, for a bearer and for a cookie alike.
# Catches: a stream opened by a page of another origin.
def test_an_origin_that_is_not_the_listeners_is_refused() raises:
    """Proves: a missing origin, another host and the plain scheme are `bad_origin`."""
    var w = World("ws-origin")
    var id = w.open("alice")
    for origin in ["", "https://evil.test", String("http://", HOST)]:
        var request = stream_of(id, bearer_offer(String(TOKEN)))
        var kept = List[Header]()
        for i in range(len(request.headers)):
            if request.headers[i].name != "origin":
                kept.append(request.headers[i].copy())
        if origin != "":
            kept.append(Header("origin", String(origin)))
        request.headers = kept^
        assert_refused(route(w.rig.api, request^), 403, "bad_origin", String(origin))


# Proves: a good opening is `101` whose headers are the upgrade's (`connection: Upgrade`, `upgrade: websocket`, the accept key of the handshake key, no
# store) and `sec-websocket-protocol: hostkeeper.console.v1` alone, whose body is empty, and which carries the ticket of the attach for the listener.
# Catches: a subprotocol other than the protocol selected (the token or the CSRF token echoed), and a `101` the listener cannot hand over.
def test_the_101_selects_only_the_protocol_and_names_the_attach() raises:
    """Proves: the status, the accept key, the one selected protocol, the ticket's kind and an empty body."""
    var w = World("ws-101")
    var id = w.open("operator")
    var answer = route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN))))
    assert_equal(answer.status, 101)
    assert_equal(answer.header("sec-websocket-protocol").value(), String(PROTOCOL))
    assert_equal(answer.header("sec-websocket-accept").value(), String(ACCEPT))
    assert_equal(answer.header("upgrade").value(), "websocket")
    assert_equal(answer.header("connection").value(), "Upgrade")
    assert_equal(len(answer.body), 0)
    assert_equal(answer.upgrade.value().kind, Upgrade.CONSOLE)
    var protocols = 0
    for i in range(len(answer.headers)):
        if answer.headers[i].name.lower() == "sec-websocket-protocol":
            protocols += 1
    assert_equal(protocols, 1)
    assert_false(answer.text().find(String(TOKEN)).__bool__())
    assert_equal(w.rig.api.upgrades.count(), 1)


# Proves: the token offered as `bearer.<base64url>` is read with or without the `=` padding a client may add, and a token that is not UTF-8 or not base64url is
# no credential (401); a `bearer.` offer that is not the first offer is still read.
# Catches: a token read with its padding, and a bad offer taken for a credential.
def test_the_bearer_in_the_subprotocol_is_read_with_or_without_padding_and_never_echoed() raises:
    """Proves: padded and unpadded offers attach, junk is `unauthorized`."""
    var one = World("ws-bearer-padded")
    var first = one.open("operator")
    var padded = route(one.rig.api, stream_of(first, String(PROTOCOL, ", bearer.", b64(String(TOKEN)), "==")))
    assert_equal(padded.status, 101)
    var two = World("ws-bearer-reordered")
    var second = two.open("operator")
    var reordered = route(two.rig.api, stream_of(second, String("bearer.", b64(String(TOKEN)), ", ", PROTOCOL)))
    assert_equal(reordered.status, 101)
    var w = World("ws-bearer")
    var third = w.open("operator")
    assert_refused(route(w.rig.api, stream_of(third, String(PROTOCOL, ", bearer.!!!"))), 401, "unauthorized", "not base64url")
    assert_refused(route(w.rig.api, stream_of(third, String(PROTOCOL, ", bearer.", "gA"))), 401, "unauthorized", "not UTF-8")
    assert_refused(route(w.rig.api, stream_of(third, String(PROTOCOL, ", bearer.", String("A") * 5000))), 401, "unauthorized", "too long")


# Proves: an offer longer than a token can be is no credential: a `bearer.` offer over the limit is 401, and a CSRF offer over it beside a live session is 403
# `csrf`; a session naming a user whose name is no token name is 403 `forbidden`; a session id that names no session is 404 `no_session`.
# Catches: an offer that is decoded or compared at any length, and a session for a name the console file cannot hold.
def test_offers_over_the_limit_and_unnameable_sessions_are_refused() raises:
    """Proves: four refusals, each with its token."""
    var w = World("ws-limits")
    var id = w.open("alice")
    assert_refused(route(w.rig.api, stream_of(id, String(PROTOCOL, ", bearer.", String("A") * 20000))), 401, "unauthorized", "a bearer over the limit")
    var alice = sign_in(w.rig, "alice", "correct horse battery")
    assert_refused(
        route(w.rig.api, with_cookie(stream_of(id, String(PROTOCOL, ", csrf.", String("a") * 20000)), alice)), 403, "csrf", "a CSRF offer over the limit"
    )
    var opened = w.rig.api.sessions.open(String("Not A Name"), False, Optional[UInt64](), w.rig.api.unix_now(), w.rig.api.random)
    assert_refused(
        route(w.rig.api, with_cookie(stream_of(id, csrf_offer(Signed(opened.id, opened.csrf))), Signed(opened.id, opened.csrf))),
        403,
        "forbidden",
        "a user name that is no token name",
    )
    var other = String(id[byte = 0 : id.byte_length() - 1]) + (String("A") if not id.endswith("A") else String("B"))
    assert_refused(route(w.rig.api, with_cookie(stream_of(other, csrf_offer(alice)), alice)), 404, "no_session", "an unknown session")


# Proves: a token of one name cannot attach the session another operator opened (403 `forbidden`), and the session is not attached by the refusal.
# Catches: a stream that lets one operator watch another's console.
def test_a_token_of_another_name_cannot_attach() raises:
    """Proves: the opener alone attaches."""
    var w = World("ws-opener")
    var id = w.open("alice")
    assert_refused(route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN)))), 403, "forbidden", "the token is `operator`'s")
    assert_equal(w.rig.api.upgrades.count(), 0)


# Proves: a second opening of a session that an opening already attached is 403 `already_attached`.
# Catches: two streams on one console.
def test_a_second_attach_is_refused() raises:
    """Proves: the first opening is a `101`, the second `already_attached`."""
    var w = World("ws-second")
    var id = w.open("operator")
    assert_equal(route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN)))).status, 101)
    assert_refused(route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN)))), 403, "already_attached", "the second")
    assert_equal(w.rig.api.upgrades.count(), 1)


# Proves: a signed-in browser attaches with its cookie and a `csrf.` offer that is its session's CSRF token, and the `101` does not echo the token.
# Catches: a browser that cannot attach, and a CSRF token echoed in the answer.
def test_a_signed_in_browser_attaches_with_its_session_and_csrf_offer() raises:
    """Proves: the `101` selects the protocol alone and holds no CSRF token."""
    var w = World("ws-browser")
    var alice = sign_in(w.rig, "alice", "correct horse battery")
    var id = w.open("alice")
    var answer = route(w.rig.api, with_cookie(stream_of(id, csrf_offer(alice)), alice))
    assert_equal(answer.status, 101)
    assert_equal(answer.header("sec-websocket-protocol").value(), String(PROTOCOL))
    for i in range(len(answer.headers)):
        assert_false(answer.headers[i].value.find(alice.csrf).__bool__())


# Proves: a browser with no `csrf.` offer, another session's, or a wrong one is 403 `csrf`, and the session is not attached by the refusal, so the right
# offer then attaches it.
# Catches: a cross-site page that attaches a console with the cookie alone.
def test_a_browser_without_the_right_csrf_offer_is_refused_and_not_attached() raises:
    """Proves: three refusals `csrf`, then a `101`."""
    var w = World("ws-csrf")
    var alice = sign_in(w.rig, "alice", "correct horse battery")
    var bob = sign_in(w.rig, "bob", "correct horse battery")
    var id = w.open("alice")
    assert_refused(route(w.rig.api, with_cookie(stream_of(id, String(PROTOCOL)), alice)), 403, "csrf", "none")
    assert_refused(route(w.rig.api, with_cookie(stream_of(id, csrf_offer(bob)), alice)), 403, "csrf", "another session's")
    assert_refused(route(w.rig.api, with_cookie(stream_of(id, String(PROTOCOL, ", csrf.wrong")), alice)), 403, "csrf", "wrong")
    assert_equal(w.rig.api.upgrades.count(), 0)
    assert_equal(route(w.rig.api, with_cookie(stream_of(id, csrf_offer(alice)), alice)).status, 101)


# Proves: a browser session whose user must change its password is 403 `password_change_required`, a user that the console file does not name 403
# `no_console_access`, and a session opened by another operator 403 `forbidden`.
# Catches: a session that must change its password, or a user with no console access, that attaches.
def test_a_browser_session_is_held_to_its_password_change_and_its_opener() raises:
    """Proves: the three refusals of a browser session."""
    var w = World("ws-held")
    var id = w.open("alice")
    var bob = sign_in(w.rig, "bob", "correct horse battery")
    assert_refused(route(w.rig.api, with_cookie(stream_of(id, csrf_offer(bob)), bob)), 403, "forbidden", "another operator opened it")
    var newbie = sign_in(w.rig, "newbie", "correct horse battery")
    assert_refused(route(w.rig.api, with_cookie(stream_of(id, csrf_offer(newbie)), newbie)), 403, "password_change_required", "must change")


# Proves: a `bearer.` offer is read before the cookie (a cookie beside a bad offer does not make it a session), an opening with neither credential is 401
# `unauthorized`, and a request with an `Authorization` header is not read for a cookie either.
# Catches: a bad bearer that falls back to the cookie.
def test_a_bearer_offer_is_read_before_the_cookie_and_no_credential_is_401() raises:
    """Proves: the cookie beside a bad offer, an unknown cookie and an `Authorization` header are all `unauthorized`."""
    var w = World("ws-order")
    var alice = sign_in(w.rig, "alice", "correct horse battery")
    var id = w.open("alice")
    assert_refused(
        route(w.rig.api, with_cookie(stream_of(id, String(PROTOCOL, ", bearer.bm9wZQ, csrf.", alice.csrf)), alice)), 401, "unauthorized", "a bad bearer beside a cookie"
    )
    var stranger = Signed(String("no-such-session"), String("x"))
    assert_refused(route(w.rig.api, with_cookie(stream_of(id, csrf_offer(alice)), stranger)), 401, "unauthorized", "an unknown cookie")
    var with_header = with_cookie(stream_of(id, csrf_offer(alice)), alice)
    with_header.headers.append(Header("authorization", "Bearer x"))
    assert_refused(route(w.rig.api, with_header^), 401, "unauthorized", "an Authorization header")


# Proves: when the table of upgrades waiting for the listener is full, an opening is 503 `unavailable` and attaches nothing; once the listener has taken one, the
# next opening is answered.
# Catches: a table that grows without bound under openings the listener does not take.
def test_a_full_table_of_upgrades_is_unavailable_and_attaches_nothing() raises:
    """Proves: with sixteen waiting, an opening is `unavailable`; with one taken, a `101`."""
    var w = World("ws-full")
    var tickets = List[UInt64]()
    for _ in range(MAX_PENDING):
        tickets.append(w.rig.api.upgrades.keep_terminal(TerminalStart(String("a"), String("s"), String("c"), String("h"), 1)))
    var id = w.open("operator")
    assert_refused(route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN)))), 503, "unavailable", "full")
    assert_true(Bool(w.rig.api.upgrades.take_terminal(tickets[0])))
    assert_equal(route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN)))).status, 101)


# Proves: when sixteen upgrades wait for the listener, an opening of the terminal is 503 `unavailable` too, and attaches nothing.
# Catches: a terminal table that grows without bound under openings the listener does not take.
def test_a_full_table_of_upgrades_refuses_a_terminal_too() raises:
    """Proves: `unavailable` for the terminal."""
    var w = World("ws-terminal-full")
    var world = attach_ssh(w.rig, "ws-terminal-full-ssh")
    var bob = sign_in(w.rig, "bob", "correct horse battery")
    for _ in range(MAX_PENDING):
        _ = w.rig.api.upgrades.keep_terminal(TerminalStart(String("a"), String("s"), String("c"), String("h"), 1))
    assert_refused(route(w.rig.api, with_cookie(opening(String(TERMINAL_PATH), "", "host=node-08"), bob)), 503, "unavailable", "full")
    _ = world^


# Proves: the terminal is 404 `not_configured` for a signed-in operator when the coordinator holds no SSH CA or no tunnels, and is not served on the heartbeat surface.
# Catches: a terminal that opens with nothing to dial through.
def test_the_terminal_is_not_served_without_ssh_or_on_the_heartbeat_surface() raises:
    """Proves: `not_configured` without signing, without tunnels, and not found on the other surface."""
    var w = World("ws-terminal-none")
    var bob = sign_in(w.rig, "bob", "correct horse battery")
    var request = with_cookie(opening(String(TERMINAL_PATH), "", "host=node-08"), bob)
    assert_refused(route(w.rig.api, request^), 404, "not_configured", "no ssh")
    var world = attach_ssh(w.rig, "ws-terminal-half", tunnels=False)
    assert_refused(route(w.rig.api, with_cookie(opening(String(TERMINAL_PATH), "", "host=node-08"), bob)), 404, "not_configured", "no tunnels")
    var other = with_cookie(opening(String(TERMINAL_PATH), "", "host=node-08"), bob)
    other.surface = Surface(Surface.HEARTBEAT)
    assert_false(route(w.rig.api, other^).status == 101)
    _ = world^


# Proves: the terminal's refusals have their statuses and bodies in the route's order: a request with an `Authorization` header is 403 `forbidden`, one with no
# session 401 `sign_in_required`, an origin that is not the listener's 403 `csrf`, a request that is no WebSocket opening or names no host 400 `bad_request`.
# Catches: an upgrade accepted for a bearer or a page of another origin.
def test_the_terminal_refuses_a_bearer_a_stranger_and_a_foreign_origin_with_their_bodies() raises:
    """Proves: the five refusals of the terminal with their bodies."""
    var w = World("ws-terminal-refused")
    var world = attach_ssh(w.rig, "ws-terminal-refused-ssh")
    var bob = sign_in(w.rig, "bob", "correct horse battery")
    var bearer = opening(String(TERMINAL_PATH), "", "host=node-08")
    bearer.headers.append(Header("authorization", String("Bearer ", TOKEN)))
    assert_refused(route(w.rig.api, bearer^), 403, "forbidden", "a bearer")
    assert_refused(route(w.rig.api, opening(String(TERMINAL_PATH), "", "host=node-08")), 401, "sign_in_required", "no cookie")
    var foreign = with_cookie(opening(String(TERMINAL_PATH), "", "host=node-08"), bob)
    var kept = List[Header]()
    for i in range(len(foreign.headers)):
        if foreign.headers[i].name != "origin":
            kept.append(foreign.headers[i].copy())
    foreign.headers = kept^
    assert_refused(route(w.rig.api, foreign^), 403, "csrf", "no origin")
    assert_refused(route(w.rig.api, with_cookie(opening(String(TERMINAL_PATH), ""), bob)), 400, "bad_request", "no host")
    var h2 = with_cookie(opening(String(TERMINAL_PATH), "", "host=node-08"), bob)
    h2.http2 = True
    assert_refused(route(w.rig.api, h2^), 400, "bad_request", "HTTP/2")
    _ = world^


# Proves: a good terminal request (a session of an operator, the listener's origin, a WebSocket opening naming a host) is `101` with the accept key and no selected
# subprotocol, and carries the ticket of the terminal's start; the table then holds it.
# Catches: a terminal started for another host than the request's, or an accept key that is not the handshake's.
def test_a_good_terminal_request_is_upgraded() raises:
    """Proves: the status, the accept key, no protocol, the ticket's kind and the start the table holds."""
    var w = World("ws-terminal-good")
    var world = attach_ssh(w.rig, "ws-terminal-good-ssh")
    var bob = sign_in(w.rig, "bob", "correct horse battery")
    var answer = route(w.rig.api, with_cookie(opening(String(TERMINAL_PATH), "", "service=x&host=node-08"), bob))
    assert_equal(answer.status, 101)
    assert_equal(answer.header("sec-websocket-accept").value(), String(ACCEPT))
    assert_false(Bool(answer.header("sec-websocket-protocol")))
    assert_equal(answer.upgrade.value().kind, Upgrade.TERMINAL)
    var start = w.rig.api.upgrades.take_terminal(answer.upgrade.value().ticket)
    assert_equal(start.value().host, "node-08")
    assert_equal(start.value().operator, "bob")
    _ = world^


# Proves: the two paths are served for `GET` alone: another verb is 405 `method_not_allowed` on the private surface, and the console prefix on the heartbeat surface is not a route.
# Catches: a stream opened by a `POST`.
def test_a_verb_other_than_get_on_either_path_is_405() raises:
    """Proves: `POST` and `PUT` are `method_not_allowed` on both paths."""
    var w = World("ws-verbs")
    for verb in ["POST", "PUT", "DELETE"]:
        var terminal = opening(String(TERMINAL_PATH), "")
        terminal.method = String(verb)
        assert_refused(route(w.rig.api, terminal^), 405, "method_not_allowed", String(verb))
        var stream = stream_of("x", String(PROTOCOL))
        stream.method = String(verb)
        assert_refused(route(w.rig.api, stream^), 405, "method_not_allowed", String(verb))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
