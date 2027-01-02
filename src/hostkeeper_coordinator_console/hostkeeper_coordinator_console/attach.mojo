"""The attach of a stream to a session (`attach` of `route.rs` in the Rust module): the part of the WebSocket route that the table
decides. The api's route does the header checks (origin, protocol, bearer or login session, CSRF, the operators file) and calls
this with the operator's name and credential."""

from std.memory import ArcPointer

from hostkeeper_console.bridge import Moved
from hostkeeper_console.session import AttachRefused, Session, SessionId

from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_console.console import Console, Live, StopCell
from hostkeeper_coordinator_console.sessions import now_ns


struct Attached(Movable):
    """What a stream runs on: the session as attached, who peers it, the stop and the counters it shares with the table."""

    var session: Session
    var peer: Optional[String]
    """The client's address as text, when the listener knows it."""
    var stop: ArcPointer[StopCell]
    var moved: Moved
    var api_token: Optional[String]
    """The name of the API token the stream was attached with, if it was."""

    def __init__(
        out self,
        var session: Session,
        var peer: Optional[String],
        stop: ArcPointer[StopCell],
        moved: Moved,
        var api_token: Optional[String],
    ):
        self.session = session^
        self.peer = peer^
        self.stop = stop
        self.moved = moved.copy()
        self.api_token = api_token^


def console_attach[
    B: Backend
](
    mut console: Console,
    c: Coordinator[B],
    id: SessionId,
    by: String,
    credential: Credential,
    peer: Optional[String],
) raises AttachRefused -> Attached:
    """Attaches a stream to the session `id` that `by` opened: the session must exist, be `by`'s, be unattached and be within its
    window. The session then has a live entry, which the sweep and the calls that end it reach."""
    var session = console.table.sessions.attach(id, by, now_ns(c))
    var api_token = Optional[String]()
    if credential.kind == Credential.API_TOKEN:
        api_token = Optional[String](credential.name)
    var live = Live(id, Moved(), credential)
    var attached = Attached(session.copy(), peer, live.stop, live.moved, api_token^)
    console.table.add(session.host_id, live^)
    return attached^
