# =============================================================================
# ssh_terminal_route.mojo -- `GET /v1/ssh/terminal?host=<host id>`: the opening of the UI's Remote SSH.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ssh_terminal_route.rs (docs/design/ssh-through-coordinator.md, section 13). A browser
# asks for a WebSocket upgrade; what happens after the `101` is `ssh_terminal.mojo`.
#
# The route is on the private surface of a coordinator that has a sign-in, and answers before any byte is relayed, in the style of the
# other `/v1` routes: `{"error":"<code>"}`, in this order of checks, the first that fails answering:
#
# | answer | code                       | when                                                                                                        |
# |--------|----------------------------|-------------------------------------------------------------------------------------------------------------|
# | 403    | `forbidden`                | the request has an `Authorization` header (a bearer is not taken here, and the cookie beside it is not read) |
# | 401    | `sign_in_required`         | no cookie of a live session                                                                                  |
# | 403    | `csrf`                     | `Origin` is missing or is not `https://<authority>`, or `Sec-Fetch-Site` is present and not `same-origin`     |
# | 403    | `password_change_required` | the session's user must choose a new password first                                                         |
# | 403    | `forbidden`                | the session's user is no operator's name                                                                     |
# | 400    | `bad_request`              | the request is not an HTTP/1.1 WebSocket opening (`Upgrade`, `Connection`, version 13, key), or has no `host` |
# | 404    | `not_configured`           | the coordinator holds no SSH CA or no tunnels                                                                |
# | 500    | `internal`                 | the listener did not hand the route its coordinator                                                          |
#
# Then `101 Switching Protocols`, with the accept key, and the listener gives the upgraded connection to a `Terminal`
# (`ssh_terminal.mojo`), which keeps the listener's slot of it until it ends. The CSRF token cannot travel in a header a browser's
# WebSocket can set, so the terminal's first message carries it.
#
# What the route is a function of: the decision is `terminal_route(parts)` over what the api package read from the request (which
# session its cookie names, whether its origin is the listener's own, which of its headers the handshake reads), so that this package
# does not depend on the api package's request and session types. The api package calls `websocket_head` on the four headers, fills
# `TerminalParts`, answers the `TerminalRoute`'s refusal as `{"error":"<code>"}` with its status, or the `101` with
# `upgrade_headers(accept)`, and hands the upgraded connection to `Terminal` with `TerminalRoute.start`.
#
# Differences from the Rust code: the request is the parts of it the route reads (no `hyper::Request`); the `Hold` of the listener's
# slot is the api package's (it keeps the connection counted until `Terminal.is_done`); the `Shared` extension is `parts.shared`.
# =============================================================================

from websocket import check_upgrade

from hostkeeper_coordinator_fleet.caller import TokenName

from hostkeeper_coordinator_ssh.ssh_terminal import TerminalStart

comptime PATH: StaticString = "/v1/ssh/terminal"
"""The path of the route."""


struct HeaderLine(Copyable, Movable):
    """One header of a request or of the answer."""

    var name: String
    var value: String

    def __init__(out self, name: String, value: String):
        self.name = name.copy()
        self.value = value.copy()


def websocket_head(headers: List[HeaderLine]) -> String:
    """The head the handshake check reads: the request line and the given headers, one per line. The api package gives it the
    headers of the request (every one named `Upgrade`, `Connection`, `Sec-WebSocket-Version` and `Sec-WebSocket-Key`, in order)."""
    var head = String("GET / HTTP/1.1\r\n")
    for i in range(len(headers)):
        head += headers[i].name + ": " + headers[i].value + "\r\n"
    return head + "\r\n"


struct HeldSession(Copyable, Movable):
    """The live session the request's cookie named, as the route reads it."""

    var key: String
    """The session's key: the credential of the terminal's tunnel (the digest of its id)."""
    var username: String
    var csrf: String
    var must_change: Bool

    def __init__(out self, key: String, username: String, csrf: String, must_change: Bool):
        self.key = key.copy()
        self.username = username.copy()
        self.csrf = csrf.copy()
        self.must_change = must_change


struct TerminalParts(Copyable, Movable):
    """What the route reads of a `GET` of its path."""

    var has_authorization: Bool
    """The request has an `Authorization` header."""
    var session: Optional[HeldSession]
    """The live session its cookie names (none for no cookie, an unknown one, or a request with an `Authorization` header)."""
    var own_origin: Bool
    """It has an `Origin` header and it is the listener's own origin (`Origin` is `https://<authority>` and `Sec-Fetch-Site`, when
    there is one, is `same-origin`)."""
    var http11: Bool
    """It came over HTTP/1.1."""
    var head: String
    """The handshake's headers as `websocket_head` writes them."""
    var query: String
    """The query of its target, without the `?`."""
    var configured: Bool
    """The coordinator holds an SSH CA and tunnels."""
    var shared: Bool
    """The listener handed the route its coordinator."""

    def __init__(
        out self,
        has_authorization: Bool,
        var session: Optional[HeldSession],
        own_origin: Bool,
        http11: Bool,
        head: String,
        query: String,
        configured: Bool,
        shared: Bool,
    ):
        self.has_authorization = has_authorization
        self.session = session^
        self.own_origin = own_origin
        self.http11 = http11
        self.head = head.copy()
        self.query = query.copy()
        self.configured = configured
        self.shared = shared


struct TerminalRoute(Movable):
    """What the route decided: a refusal (`status` and the `code` of its body), or the upgrade (`status` is 101, `accept` the
    `Sec-WebSocket-Accept` value and `start` what the terminal is started with)."""

    var status: Int
    var code: String
    var accept: String
    var start: Optional[TerminalStart]

    def __init__(out self, status: Int, code: String, accept: String, var start: Optional[TerminalStart]):
        self.status = status
        self.code = code.copy()
        self.accept = accept.copy()
        self.start = start^

    @staticmethod
    def refused(status: Int, code: String) -> Self:
        return Self(status, code, String(), Optional[TerminalStart]())

    def upgrades(self) -> Bool:
        """Whether the request is upgraded."""
        return self.status == 101

    def body(self) -> String:
        """The body of a refusal."""
        return String('{"error":"') + self.code + '"}'


def host_of(query: String) -> Optional[String]:
    """The host the query names: `host=<id>`, among `&`-separated pairs. It is not decoded: a host id is plain, and what is not one is
    refused by the call that reads the host."""
    for pair in query.split("&"):
        var text = String(pair)
        if text.startswith("host="):
            var host = String(text[byte=5:])
            if host.byte_length() == 0:
                return Optional[String]()
            return Optional[String](host^)
    return Optional[String]()


def upgrade_headers(accept: String) -> List[HeaderLine]:
    """The headers of the `101`."""
    var out = List[HeaderLine]()
    out.append(HeaderLine("Connection", "Upgrade"))
    out.append(HeaderLine("Upgrade", "websocket"))
    out.append(HeaderLine("Sec-WebSocket-Accept", accept))
    out.append(HeaderLine("Cache-Control", "no-store"))
    return out^


def terminal_route(parts: TerminalParts, patience_secs: UInt64) -> TerminalRoute:
    """The route's decision for a `GET`: the refusal of the first check that fails, or the upgrade."""
    if parts.has_authorization:
        return TerminalRoute.refused(403, "forbidden")
    if not parts.session:
        return TerminalRoute.refused(401, "sign_in_required")
    if not parts.own_origin:
        return TerminalRoute.refused(403, "csrf")
    var session = parts.session.value().copy()
    if session.must_change:
        return TerminalRoute.refused(403, "password_change_required")
    try:
        _ = TokenName.parse(session.username)
    except:
        return TerminalRoute.refused(403, "forbidden")
    var upgrade = check_upgrade(parts.head)
    if Bool(upgrade.refusal) or not parts.http11:
        return TerminalRoute.refused(400, "bad_request")
    var host = host_of(parts.query)
    if not host:
        return TerminalRoute.refused(400, "bad_request")
    if not parts.configured:
        return TerminalRoute.refused(404, "not_configured")
    if not parts.shared:
        return TerminalRoute.refused(500, "internal")
    var start = TerminalStart(session.username, session.key, session.csrf, host.value(), patience_secs)
    return TerminalRoute(101, String(), upgrade.accept_key, Optional[TerminalStart](start^))
