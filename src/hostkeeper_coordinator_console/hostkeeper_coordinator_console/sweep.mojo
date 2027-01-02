"""The sweep, the drain and the start line of the console (`sweep.rs` of the Rust module): the lane calls `console_sweep` every
`SWEEP_EVERY_SECS`, `console_drain` at the stop, and `console_started` once at the start."""

from hostkeeper_console.close import Close
from hostkeeper_console.operators import Need
from hostkeeper_console.session import Limit

from hostkeeper_coordinator_fleet.credential import Credential, CredentialCheck
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_store.audit_actions import AuditOnly
from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_console.console import Console, console_audit
from hostkeeper_coordinator_console.sessions import coordinator_by, end_unattached, now_ns


trait Credentials(CredentialCheck):
    """What the sweep asks of the sign-ins: whether a credential still holds, and a session used by a stream (`touch_session`)."""

    def touch_session(self, key: String):
        """Uses the login session `key` as a request of its sign-in would: its idle clock restarts."""
        ...


def console_sweep[B: Backend, C: Credentials](mut console: Console, c: Coordinator[B], credentials: C):
    """One pass over the sessions: those not attached in time end; a stream that moved bytes since the last pass is seen active
    (and touches the login session it began under); a session past its idle or total limit is told to stop; so is one whose
    credential no longer holds or whose operator the file no longer names."""
    var now = now_ns(c)
    end_unattached(console, c, now)
    for i in range(len(console.table.live)):
        var host = console.table.hosts[i]
        var moved = console.table.live[i].moved.total()
        console.table.sessions.observe(host, moved, now)
        if moved != console.table.live[i].used_at:
            console.table.live[i].used_at = moved
            if console.table.live[i].credential.kind == Credential.SESSION:
                credentials.touch_session(console.table.live[i].credential.key)
    var due = console.table.sessions.due(now)
    for i in range(len(due)):
        var at = console.table.index_of(due[i][0])
        if at >= 0:
            var close = Close.IDLE if due[i][1] == Limit.IDLE else Close.TOTAL_LIMIT
            console.table.live[at].request_stop(close, coordinator_by())
    for i in range(len(console.table.live)):
        var session = console.table.sessions.get(console.table.hosts[i])
        if session:
            var by = session.value().opened_by
            var holds = credentials.credential_holds(by, console.table.live[i].credential)
            var listed = True
            try:
                _ = console.files.grant(by, Need.CONSOLE)
            except:
                listed = False
            if not (holds and listed):
                console.table.live[i].request_stop(Close.TOKEN_REVOKED, coordinator_by())


def console_drain(mut console: Console) -> Bool:
    """One look at the streams at the stop: each that is live is told to stop with `coordinator_stopping`; answers whether none is
    left. The lane calls it until it answers True or `DRAIN_GRACE_SECS` have passed."""
    if len(console.table.live) == 0:
        return True
    for i in range(len(console.table.live)):
        console.table.live[i].request_stop(Close.COORDINATOR_STOPPING, coordinator_by())
    return False


def console_started[B: Backend](console: Console, c: Coordinator[B]):
    """Writes the line that says every console session open before this start ended; with no operators file there is nothing to
    say."""
    if console.files.given():
        try:
            console_audit(
                c,
                AuditOnly.CONSOLE_COORDINATOR_START,
                coordinator_by(),
                Optional[String](),
                String("every console session open before this start ended"),
            )
        except:
            pass
