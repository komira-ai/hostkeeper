# =============================================================================
# websocket_routes.mojo -- `GET /console/v1/stream/<session>` and `GET /v1/ssh/terminal?host=<host id>`: the openings of the two WebSockets.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/console/route.rs and the request half of crates/hostkeeper-coordinator/src/ssh_terminal_route.rs
# over this package's request (`terminal_route` of hostkeeper_coordinator_ssh decides the terminal's checks that are not the api's). Each
# answers `{"error":"<code>"}` with the status of the first check that fails, in the order of the Rust header of its module, before any upgrade
# and with no subprotocol; or `101 Switching Protocols` with the accept key, whose `Upgrade` ticket says what the listener hands the
# connection to once the answer is written (`Handler.upgraded`, run_upgrade.mojo).
#
# The console stream (`hostkeeper.console.v1`). The client offers the subprotocol and, since a browser's WebSocket cannot set `Authorization`,
# one credential in a subprotocol: `bearer.<the operator's token in base64url>`, or, for the signed-in web UI, `csrf.<the session's CSRF token>`
# beside the cookie. A `bearer.` offer, if there is any, is the credential, and the cookie is then not read. The `101` selects the protocol
# alone, so neither the token nor the CSRF token is echoed. The order of the checks, each answering `{"error":"<code>"}`:
#   400 bad_request (not an HTTP/1.1 WebSocket opening, or `hostkeeper.console.v1` not offered); 401 unauthorized (a `bearer.` offer that is not
#   an operator's token, or with none no cookie of a live session); 403 bad_origin (`Origin` missing or not `https://<authority>`); 403 csrf (a
#   session's cookie and no `csrf.` offer that is the session's token); 403 password_change_required; 403 forbidden (the session's user is no
#   operator's name); 403 no_console_access (the console operators file does not name the operator); 404 no_session (the path names no open
#   session, or its window has passed); 403 forbidden (another operator opened the session); 403 already_attached.
# The session is then attached (a second attach is refused from now on) and the `101` answered; the stream (hostkeeper_coordinator_console)
# takes the connection and contacts the device. The stream keeps the credential it attached with, which the sweep holds it to.
#
# The terminal (`GET /v1/ssh/terminal?host=`), on the private surface, for a coordinator that has sign-in: `terminal_route` of
# hostkeeper_coordinator_ssh over the parts read here; a coordinator that holds no SSH CA or no tunnels answers 404 `not_configured`.
#
# Differences from the Rust: the Rust `Shared` extension, the listener's `Hold` of the slot and its `Patience.release` are not here: the
# route holds the coordinator as every route does, the listener counts the connection open until the stream is over, and the upgraded
# connection is a non-blocking stream with no write deadline to release. A coordinator always has a sign-in here (`Api.sessions`), so the
# Rust case of a coordinator with no sign-in (no cookie is read) is not a case; the route is served on the private surface only (on the other
# surface it is not found). The 503 `unavailable` of a table of upgrades that is full (upgrades.mojo) has no Rust counterpart.
# =============================================================================

from encoding import base64_url_decode_nopad
from hostkeeper_console.operators import Denied as ConsoleDenied, Need
from hostkeeper_console.session import AttachRefused, SessionId
from hostkeeper_coordinator_console.attach import console_attach
from hostkeeper_coordinator_fleet.caller import Denied, Operator, TokenName
from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_coordinator_ssh.ssh_terminal_route import (
    HeldSession,
    HeaderLine,
    TerminalParts,
    host_of,
    terminal_route,
    upgrade_headers,
    websocket_head,
)
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis
from websocket import check_upgrade

from hostkeeper_coordinator_api.answers import error_answer
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.bearer import operator_of
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.limits import MAX_BEARER_BYTES
from hostkeeper_coordinator_api.login import Held, authority, held, same_origin
from hostkeeper_coordinator_api.sessions import key_of
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Upgrade
from hostkeeper_coordinator_api.utf8 import is_utf8, text_of

comptime CONSOLE_PREFIX: StaticString = "/console/v1/stream/"
"""The path every console stream is below: the session's id follows it."""

comptime CONSOLE_PROTOCOL: StaticString = "hostkeeper.console.v1"
"""The subprotocol of a console stream, the one the `101` selects."""

comptime TERMINAL_PATH: StaticString = "/v1/ssh/terminal"
"""The path of the UI's terminal."""

comptime TERMINAL_PATIENCE_SECS: UInt64 = 10
"""How long the terminal's first message may take (the listener's `CLIENT_PATIENCE` of listen.mojo, in seconds)."""

comptime _BEARER: StaticString = "bearer."
comptime _CSRF: StaticString = "csrf."
comptime _MAX_OFFER: Int = 2 * MAX_BEARER_BYTES
"""The most bytes of an offered bearer or CSRF token read, in base64url."""


def _offers(request: ApiRequest) -> List[String]:
    """The subprotocols the request offers, in order: each `Sec-WebSocket-Protocol` header split at commas and trimmed."""
    var out = List[String]()
    var values = request.headers_named("sec-websocket-protocol")
    for i in range(len(values)):
        for piece in values[i].split(","):
            out.append(String(String(piece).strip()))
    return out^


def _offer_with(offers: List[String], prefix: String) -> Optional[String]:
    """What follows `prefix` in the first offer that starts with it."""
    for i in range(len(offers)):
        if offers[i].startswith(prefix):
            return Optional[String](String(offers[i][byte = prefix.byte_length() :]))
    return Optional[String]()


def _bearer_of(var text: String) -> Optional[String]:
    """The token `text`, the rest of a `bearer.` offer, names: decoded from base64url (with or without its padding), if it is UTF-8 and
    not over the limit."""
    if text.byte_length() > _MAX_OFFER:
        return Optional[String]()
    var end = text.byte_length()
    while end > 0 and text.as_bytes()[end - 1] == UInt8(ord("=")):
        end -= 1
    try:
        var bytes = base64_url_decode_nopad(String(text[byte=0:end]))
        if not is_utf8(bytes):
            return Optional[String]()
        return Optional[String](text_of(bytes))
    except:
        return Optional[String]()


def _csrf_of(offers: List[String]) -> Optional[String]:
    """The CSRF token of the first `csrf.` offer, if it is not longer than a bearer."""
    var token = _offer_with(offers, String(_CSRF))
    if token and token.value().byte_length() > _MAX_OFFER:
        return Optional[String]()
    return token^


def _handshake_head(request: ApiRequest) -> String:
    """The head the handshake check reads: the four headers of the opening, in the order sent."""
    var lines = List[HeaderLine]()
    for i in range(len(request.headers)):
        var name = request.headers[i].name
        if name == "upgrade" or name == "connection" or name == "sec-websocket-version" or name == "sec-websocket-key":
            lines.append(HeaderLine(name, request.headers[i].value))
    return websocket_head(lines)


def _switching(accept: String, protocol: Optional[String], upgrade: Upgrade) -> ApiResponse:
    """The `101`: the headers of an upgrade, the selected subprotocol if there is one, and the ticket."""
    var lines = upgrade_headers(accept)
    var headers = List[Header]()
    for i in range(len(lines)):
        headers.append(Header(lines[i].name, lines[i].value))
        if protocol and lines[i].name == "Sec-WebSocket-Accept":
            headers.append(Header("Sec-WebSocket-Protocol", protocol.value()))
    return ApiResponse(101, headers^, List[UInt8](), Optional[Upgrade](upgrade.copy()))


def console_stream_answer[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest, id: String) -> ApiResponse:
    """The answer to a `GET` of the console stream of the session `id` (the path after `CONSOLE_PREFIX`): the refusal of the first check
    that fails, or the `101` whose ticket names the attach."""
    var opening = check_upgrade(_handshake_head(request))
    if Bool(opening.refusal) or request.http2:
        return error_answer(400, "bad_request")
    var offers = _offers(request)
    var offered = False
    for i in range(len(offers)):
        if offers[i] == String(CONSOLE_PROTOCOL):
            offered = True
    if not offered:
        return error_answer(400, "bad_request")
    # Who the client acts under: with a `bearer.` offer, the operator's token it is (and the cookie is not read); otherwise the live
    # session the cookie names.
    var operator = Optional[Operator]()
    var seated = Optional[Held]()
    var offered_bearer = _offer_with(offers, String(_BEARER))
    if offered_bearer:
        var token = _bearer_of(offered_bearer.take())
        if token:
            try:
                operator = Optional[Operator](operator_of(api, Optional[String](token.take())))
            except:
                pass
    else:
        seated = held(api, request)
    if not operator and not seated:
        return error_answer(401, "unauthorized")
    if not (Bool(request.header("origin")) and same_origin(request, authority(request))):
        return error_answer(403, "bad_origin")
    var name = String()
    var credential = Credential.token()
    if operator:
        name = operator.value().name()
        credential = Credential.of_bearer(operator.value())
    else:
        var token = _csrf_of(offers)
        if not token or not seated.value().view.csrf_matches(token.value()):
            return error_answer(403, "csrf")
        if seated.value().view.must_change:
            return error_answer(403, "password_change_required")
        try:
            name = TokenName.parse(seated.value().view.username).as_str()
        except:
            return error_answer(403, "forbidden")
        credential = Credential.session(key_of(seated.value().id))
    try:
        _ = api.console.files.grant(name, Need.CONSOLE)
    except:
        return error_answer(403, "no_console_access")
    var session_id: SessionId
    try:
        session_id = SessionId.parse(id)
    except:
        return error_answer(404, "no_session")
    if not api.upgrades.has_room():
        return error_answer(503, "unavailable")
    var peer = request.peer.address.copy()
    try:
        var attached = console_attach(api.console, api.coordinator, session_id, name, credential, peer)
        var ticket = api.upgrades.keep_console(attached^)
        return _switching(opening.accept_key, Optional[String](String(CONSOLE_PROTOCOL)), Upgrade(Upgrade.CONSOLE, ticket))
    except refused:
        if refused == AttachRefused.NO_SESSION:
            return error_answer(404, "no_session")
        if refused == AttachRefused.NOT_OPENER:
            return error_answer(403, "forbidden")
        return error_answer(403, "already_attached")


def ssh_terminal_answer[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) -> ApiResponse:
    """The answer to a `GET` of the UI's terminal: the refusal of the first check that fails, or the `101` whose ticket names the
    terminal's start."""
    var session = Optional[HeldSession]()
    var found = held(api, request)
    if found:
        session = Optional[HeldSession](
            HeldSession(key_of(found.value().id), found.value().view.username, found.value().view.csrf, found.value().view.must_change)
        )
    var parts = TerminalParts(
        Bool(request.header("authorization")),
        session^,
        Bool(request.header("origin")) and same_origin(request, authority(request)),
        not request.http2,
        _handshake_head(request),
        request.query,
        Bool(api.ssh) and Bool(api.tunnels),
        True,
    )
    var route = terminal_route(parts, TERMINAL_PATIENCE_SECS)
    if not route.upgrades():
        return ApiResponse.json(route.status, route.body())
    if not api.upgrades.has_room():
        return error_answer(503, "unavailable")
    var ticket = api.upgrades.keep_terminal(route.start.take())
    return _switching(route.accept, Optional[String](), Upgrade(Upgrade.TERMINAL, ticket))
