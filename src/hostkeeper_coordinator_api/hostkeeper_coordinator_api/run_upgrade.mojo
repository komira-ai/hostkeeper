# =============================================================================
# run_upgrade.mojo -- what runs on a connection after its `101`: the console stream and the UI's terminal.
# =============================================================================
#
# The Rust spawns a task for each upgraded connection (`console::stream::run`, `ssh_terminal::run`) that keeps the listener's slot of the
# connection until it ends. Here the listener writes the `101` (or fails to) and calls `Handler.upgraded`, which calls `run_upgrade` with the
# connection as a `PollStream` (the TLS stream after the handshake, `TlsPoll` of accept.mojo) and the bytes the listener had read past the
# request, which are the client's first WebSocket frames. `run_upgrade` takes what the route made ready (the ticket's attach or start) and
# drives it to its end on the calling thread: it steps the stream, and every `SWEEP_EVERY_SECS` of the coordinator's clock the console's
# sweep (idle and total limits, revoked credentials) and, for a terminal, the tunnels' poll and relay. The connection counts against the
# listener's connections until the function returns, as the slot the Rust's `Hold` keeps.
#
# `start_console` and `start_terminal` are the same without the loop (the caller steps the returned run itself: the lane of step H14, and
# the tests, on the manual clock and a `DuplexConn`).
#
# A connection whose `101` could not be written (`written` false) ends what the route attached: a console session ends with the cause
# `not_upgraded` (the Rust drops its `Attached`); a terminal has attached nothing.
#
# Differences from the Rust: no task, no wake-up: the loop steps again at once when nothing moved (the listener's own convention: a
# bounded spin on non-blocking calls, sleeping nowhere; the lanes of step H14 decide how a stream waits).
# =============================================================================

from hostkeeper_coordinator_console.console import SWEEP_EVERY_SECS
from hostkeeper_coordinator_console.stream import StreamRun, finish_not_upgraded
from hostkeeper_coordinator_console.sweep import console_sweep
from hostkeeper_coordinator_fleet.stream_port import PollStream
from hostkeeper_coordinator_ssh.ssh_terminal import Terminal
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.credentials import apply_touches, credentials_of
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.ssh_tick import ssh_tick, terminal_step
from hostkeeper_coordinator_api.types import Upgrade

comptime TUNNEL_BUDGET: Int = 64
"""How many relay steps of the tunnels one round of a terminal's loop runs."""


def start_console[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, P: PollStream & Deinitable
](mut api: Api[B, E, K, S, C], ticket: UInt64, var stream: P, var ahead: List[UInt8]) -> Optional[StreamRun[P]]:
    """The console stream the ticket's attach runs on `stream`, fed `ahead` first; none when the ticket names nothing."""
    var attached = api.upgrades.take_console(ticket)
    if not attached:
        return Optional[StreamRun[P]]()
    return Optional[StreamRun[P]](StreamRun[P](attached.take(), stream^, ahead^))


def start_terminal[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, P: PollStream & Deinitable
](mut api: Api[B, E, K, S, C], ticket: UInt64, var stream: P, var ahead: List[UInt8]) -> Optional[Terminal[P]]:
    """The terminal the ticket's start runs on `stream`, begun at the monotonic clock (`now` of `Api`) and holding `ahead`, the bytes the listener read past the
    request, as what the browser already sent; none when the ticket names nothing."""
    var start = api.upgrades.take_terminal(ticket)
    if not start:
        return Optional[Terminal[P]]()
    var terminal = Terminal[P](stream^, start.take(), api.now())
    terminal.inbuf = ahead^
    return Optional[Terminal[P]](terminal^)


def sweep_console[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](mut api: Api[B, E, K, S, C]):
    """One pass of the console's sweep over the tokens, the accounts and the sessions, and the sessions the streams used pushed out."""
    var credentials = credentials_of(api)
    console_sweep(api.console, api.coordinator, credentials)
    apply_touches(api, credentials)


def _drive_console[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, P: PollStream & Deinitable
](mut api: Api[B, E, K, S, C], mut run: StreamRun[P]):
    var next = api.now()
    while not run.step(api.console, api.coordinator, api.enrolled):
        if api.now() >= next:
            sweep_console(api)
            next = api.now() + UInt64(SWEEP_EVERY_SECS)


def _drive_terminal[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, P: PollStream & Deinitable
](mut api: Api[B, E, K, S, C], mut terminal: Terminal[P]):
    while terminal_step(api, terminal):
        _ = ssh_tick(api, TUNNEL_BUDGET)


def run_upgrade[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, P: PollStream & Deinitable
](mut api: Api[B, E, K, S, C], var stream: P, upgrade: Upgrade, var ahead: List[UInt8], written: Bool = True):
    """Runs the stream `upgrade` names on `stream` to its end (the connection is closed after it); or, when the `101` was not written,
    ends what the route attached."""
    if upgrade.kind == Upgrade.CONSOLE:
        if not written:
            var attached = api.upgrades.take_console(upgrade.ticket)
            if attached:
                finish_not_upgraded(api.console, api.coordinator, attached.value())
            return
        var run = start_console(api, upgrade.ticket, stream^, ahead^)
        if run:
            _drive_console(api, run.value())
        return
    if not written:
        _ = api.upgrades.take_terminal(upgrade.ticket)
        return
    var terminal = start_terminal(api, upgrade.ticket, stream^, ahead^)
    if terminal:
        _drive_terminal(api, terminal.value())
