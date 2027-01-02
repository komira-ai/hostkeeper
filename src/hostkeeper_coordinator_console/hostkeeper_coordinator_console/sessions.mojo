"""`Console/Open`, `Console/List` and `Console/Close`, and the sessions that end on their own (`sessions.rs` of the Rust module)."""

from log import error
from hostkeeper_proto.console import (
    CloseConsoleRequest,
    CloseConsoleResponse,
    ConsoleAddress,
    ConsoleKind,
    ConsoleRefusal,
    ConsoleSession,
    ListConsoleSessionsRequest,
    ListConsoleSessionsResponse,
    OpenConsoleRequest,
    OpenConsoleResponse,
)
from hostkeeper_wire import HostId

from hostkeeper_console.close import Close
from hostkeeper_console.operators import Need
from hostkeeper_console.reason import audit_reason
from hostkeeper_console.session import Kind, Refused, SESSION_ID_BYTES, Session, SessionId, Sessions

from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.consts import COORDINATOR
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_coordinator_store.audit import AuditBy
from hostkeeper_coordinator_store.audit_actions import AuditOnly
from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_console.console import (
    By,
    Console,
    Device,
    ConsoleRefused,
    NANOS,
    console_audit,
    console_denied,
    console_device,
    console_grant_of,
    console_operator,
    host_id,
    refused,
    required_reason,
)


struct Opened(Copyable, Movable):
    """A session just opened: its id, kind, how long it waits for its stream (seconds) and the address of the device."""

    var id: SessionId
    var kind: Kind
    var window_secs: Int
    var address: ConsoleAddress

    def __init__(out self, id: SessionId, kind: Kind, window_secs: Int, var address: ConsoleAddress):
        self.id = id.copy()
        self.kind = kind
        self.window_secs = window_secs
        self.address = address^


def proto_kind(kind: Kind) -> ConsoleKind:
    """The proto kind of `kind`."""
    return ConsoleKind(ConsoleKind.CONSOLE_KIND_SERIAL if kind == Kind.SERIAL else ConsoleKind.CONSOLE_KIND_SCREEN)


def coordinator_by() -> By:
    """The coordinator as the maker of an audit line."""
    return By(String(COORDINATOR), Optional[String]())


def now_ns[B: Backend](c: Coordinator[B]) -> Int:
    """The coordinator's clock as the session table reads it: nanoseconds."""
    return c.core.now() * NANOS


def closed[
    B: Backend, A: AuditBy
](
    c: Coordinator[B],
    by: A,
    session: Session,
    cause: String,
    ended_unix: UInt64,
    more: List[Tuple[String, String]],
):
    """Writes the `console_close` line of `session`, best effort: the session has ended whether or not the line is kept."""
    var details = List[Tuple[String, String]]()
    details.append((String("session"), String(session.id)))
    details.append((String("kind"), session.kind.as_str()))
    details.append((String("opened_by"), session.opened_by))
    details.append((String("cause"), cause))
    details.append((String("ended_unix"), String(ended_unix)))
    for i in range(len(more)):
        details.append((more[i][0], more[i][1]))
    try:
        console_audit(c, AuditOnly.CONSOLE_CLOSE, by, Optional[String](session.host_id), audit_reason(String(), details))
    except:
        pass


def end_unattached[B: Backend](mut console: Console, c: Coordinator[B], now: Int):
    """Ends the sessions that were not attached within their window, each with a `console_close` line of the coordinator."""
    var window_secs = console.table.sessions.window() // NANOS
    var gone = console.table.sessions.expire(now)
    for i in range(len(gone)):
        var ended = gone[i].opened_unix + UInt64(window_secs)
        closed(c, coordinator_by(), gone[i], String("not_attached"), ended, List[Tuple[String, String]]())
        console.ended += 1


def open_session[
    B: Backend, E: EnrolledHosts, R: RandomSource
](
    mut console: Console,
    c: Coordinator[B],
    enrolled: E,
    mut random: R,
    caller: Caller,
    host_text: String,
    reason_text: String,
    serial: Bool,
) raises ConsoleRefused -> Opened:
    """Opens a session of the host's console: who may, the reason, the host's device, a free place, an id, and the audit line
    before the session exists. `serial` says the host must have a BMC (the probe's); otherwise a Mac's screen is as good."""
    var granted = console_grant_of(console, caller, Need.CONSOLE)
    var by = granted[0].copy()
    var grant = granted[1].copy()
    var host = host_id(host_text)
    var reason = required_reason(reason_text)
    var device: Device
    try:
        device = console_device(console, c, enrolled, host, grant.targets, serial)
    except why:
        raise console_denied(c, by, host, String("open"), reason, why)
    var now = now_ns(c)
    end_unattached(console, c, now)
    try:
        console.table.sessions.admit(String(host))
    except why:
        var cause = ConsoleRefusal.CONSOLE_REFUSAL_CONSOLE_BUSY if why == Refused.BUSY else ConsoleRefusal.CONSOLE_REFUSAL_TOO_MANY_SESSIONS
        raise console_denied(c, by, host, String("open"), reason, refused(cause))
    var bytes = List[UInt8](length=SESSION_ID_BYTES, fill=UInt8(0))
    if not random.fill(bytes):
        error["no session id could be drawn: the random source failed", "hostkeeper_coordinator_console.sessions"]()
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_STORE_FAILED)
    var id = SessionId(bytes)
    var details = List[Tuple[String, String]]()
    details.append((String("session"), String(id)))
    details.append((String("kind"), device.kind.as_str()))
    console_audit(c, AuditOnly.CONSOLE_OPEN, by, Optional[String](String(host)), audit_reason(reason, details))
    console.table.sessions.insert(
        Session(id, String(host), device.kind, by.name(), c.core.ops.unix_now(), now, reason)
    )
    return Opened(id, device.kind, console.table.sessions.window() // NANOS, device.first.to_proto())


def console_open[
    B: Backend, E: EnrolledHosts, R: RandomSource
](
    mut console: Console, c: Coordinator[B], enrolled: E, mut random: R, caller: Caller, request: OpenConsoleRequest
) raises ConsoleRefused -> OpenConsoleResponse:
    """`Console/Open`: opens a session of the host's console, to be attached within its window."""
    var opened = open_session(console, c, enrolled, random, caller, request.host_id, request.reason, False)
    var quiet = UInt64(console.quiet_secs) if opened.kind == Kind.SERIAL else UInt64(0)
    return OpenConsoleResponse(
        proto_kind(opened.kind), String(opened.id), UInt64(opened.window_secs), quiet, Optional[ConsoleAddress](opened.address.copy())
    )


def console_list[
    B: Backend
](
    mut console: Console, c: Coordinator[B], caller: Caller, request: ListConsoleSessionsRequest
) raises ConsoleRefused -> ListConsoleSessionsResponse:
    """`Console/List`: the open sessions, after those that were not attached in time have ended. A read: it is not audited."""
    _ = console_operator(console, caller, Need.CONSOLE)
    end_unattached(console, c, now_ns(c))
    var out = List[ConsoleSession]()
    for i in range(len(console.table.sessions)):
        var session = console.table.sessions.at(i)
        out.append(
            ConsoleSession(
                session.host_id,
                proto_kind(session.kind),
                session.opened_by,
                session.opened_unix,
                Bool(session.attachment),
                session.reason,
            )
        )
    return ListConsoleSessionsResponse(out^)


def console_close[
    B: Backend
](
    mut console: Console, c: Coordinator[B], caller: Caller, request: CloseConsoleRequest
) raises ConsoleRefused -> CloseConsoleResponse:
    """`Console/Close`: ends the host's session. One with a stream is told to stop, and the stream writes the line; one with none
    ends here."""
    var by = console_operator(console, caller, Need.CONSOLE)
    var host = host_id(request.host_id)
    end_unattached(console, c, now_ns(c))
    var at = console.table.index_of(String(host))
    if at >= 0:
        console.table.live[at].request_stop(Close.CLOSED_BY_OPERATOR, by)
        return CloseConsoleResponse()
    var session = console.table.sessions.close(String(host))
    if not session:
        raise console_denied(
            c, by, host, String("close"), String(), refused(ConsoleRefusal.CONSOLE_REFUSAL_NO_SESSION)
        )
    closed(c, by, session.value(), String("closed"), c.core.ops.unix_now(), List[Tuple[String, String]]())
    console.ended += 1
    return CloseConsoleResponse()
