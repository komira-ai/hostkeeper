# =============================================================================
# testing_upgrade.mojo -- what the tests of the two WebSockets share: a rig with users, a console and the requests that open a stream.
# =============================================================================
#
# `World` is an `ApiRig` with the users of `with_users`, the operator token `TOKEN` (the operator `operator`) and a console whose operators file names alice,
# bob and `operator`; `opening`, `stream_of`, `with_cookie`, `bearer_offer` and `csrf_offer` build the requests of a WebSocket opening as a browser or a client
# sends them from the listener's own origin.
# =============================================================================

from encoding import base64_url_encode_nopad
from proto_codec import decode_proto, encode_proto

from hostkeeper_coordinator_console.testing import NODE, caller
from hostkeeper_proto.console import OpenConsoleRequest, OpenConsoleResponse

from hostkeeper_coordinator_api.limits import COOKIE_NAME
from hostkeeper_coordinator_api.login_testing import HOST, Signed, with_users
from hostkeeper_coordinator_api.operator_console import console_call
from hostkeeper_coordinator_api.testing import ApiRig
from hostkeeper_coordinator_api.testing_attach import ConsoleWorld, attach_console
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import ApiRequest, Header, Surface
from hostkeeper_coordinator_api.websocket_routes import CONSOLE_PREFIX

comptime TOKEN: StaticString = "operator-token-0123456789abcdef0123456789"
comptime KEY: StaticString = "dGhlIHNhbXBsZSBub25jZQ=="
"""The key of the RFC's sample handshake."""
comptime ACCEPT: StaticString = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
comptime PROTOCOL: StaticString = "hostkeeper.console.v1"
comptime OPERATORS: StaticString = '[[operator]]\nname = "alice"\n\n[[operator]]\nname = "bob"\n\n[[operator]]\nname = "operator"\n'


struct World(Movable):
    """A rig with users, the operator token and a console that names alice, bob and `operator`."""

    var rig: ApiRig
    var console: ConsoleWorld

    def __init__(out self, name: String, operators: String = String(OPERATORS)) raises:
        var rig = ApiRig()
        with_users(rig)
        rig.api.tokens = OperatorTokens.single(String(TOKEN))
        self.console = attach_console(rig, name, operators)
        self.rig = rig^

    def open(mut self, who: String, host: String = String(NODE)) raises -> String:
        """The id of a session `who` opened at `host` (`node-02` unless said)."""
        var answer = console_call(self.rig.api, "Open", caller(who), Span(encode_proto(OpenConsoleRequest(host, String("watch")))))
        return decode_proto[OpenConsoleResponse](answer.body.copy()).session.copy()


def b64(text: String) -> String:
    return base64_url_encode_nopad(text.as_bytes())


def opening(path: String, protocols: String, query: String = "") -> ApiRequest:
    """A WebSocket opening of `path` from the listener's own origin, offering `protocols`, with no credential but what the protocols carry."""
    var headers = List[Header]()
    headers.append(Header("host", String(HOST)))
    headers.append(Header("origin", String("https://", HOST)))
    headers.append(Header("upgrade", "websocket"))
    headers.append(Header("connection", "Upgrade"))
    headers.append(Header("sec-websocket-version", "13"))
    headers.append(Header("sec-websocket-key", String(KEY)))
    if protocols != "":
        headers.append(Header("sec-websocket-protocol", protocols))
    return ApiRequest("GET", path, Surface(Surface.CONTROL), List[UInt8](), headers^, query)


def with_cookie(var request: ApiRequest, session: Signed) -> ApiRequest:
    request.headers.append(Header("cookie", String(COOKIE_NAME, "=", session.id)))
    return request^


def stream_of(id: String, protocols: String) -> ApiRequest:
    return opening(String(CONSOLE_PREFIX, id), protocols)


def bearer_offer(token: String) -> String:
    return String(PROTOCOL, ", bearer.", b64(token))


def csrf_offer(session: Signed) -> String:
    return String(PROTOCOL, ", csrf.", session.csrf)


