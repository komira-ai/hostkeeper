# =============================================================================
# ssh_tick.mojo -- the ticks of the SSH tunnels and of the UI's terminals that the lane of the coordinator drives.
# =============================================================================
#
# What the Rust does on tasks and timers (the relay of each tunnel, the poll that closes the tunnels that must not go on, the drain at stop)
# is, here, ticks the caller drives with the coordinator's monotonic seconds (`now` of `Api`, as the Rust's tokio `Instant`; the session table's `touch` alone reads the wall clock; design decision 1: no threads, no async runtime): `ssh_tick` polls
# when the poll is due, as the Rust's poll loop does (`poll_tick`), and runs the relay of every tunnel for at most `budget` steps; `ssh_drain`
# begins the drain and `ssh_drain_step` looks at it; `terminal_step` is one round of a terminal over the `Api`'s signing, tunnels, hosts and
# sessions. The poll asks `credentials_of` (credentials.mojo) whether each tunnel's credential still holds.
#
# Differences from the Rust: the lanes that call these are step H14's; a test calls them on the manual clock.
# =============================================================================

from hostkeeper_coordinator_fleet.stream_port import PollStream
from hostkeeper_coordinator_ssh.ssh_terminal import Terminal
from hostkeeper_coordinator_ssh.ssh_tunnel_poll import drain_begin, drain_step, poll_tick, stop_all
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.credentials import ApiTouch, credentials_of
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.sessions import Sessions


def ssh_tick[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], budget: Int) -> Int:
    """One turn of the tunnels at the monotonic clock: the poll when it is due, then the relay of each tunnel for at most `budget` steps in
    all. How many steps moved something. Nothing when the coordinator holds no tunnels."""
    if not api.tunnels or not api.ssh:
        return 0
    var now = api.now()
    var credentials = credentials_of(api)
    _ = poll_tick(api.tunnels.value(), api.ssh.value(), credentials, api.enrolled, now)
    return api.tunnels.value().run(now, budget)


def ssh_drain[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](mut api: Api[B, E, K, S, C]):
    """Begins the drain of the tunnels: none is opened any more, and the ones held have their `drain` seconds."""
    if api.tunnels:
        drain_begin(api.tunnels.value(), api.now())


def ssh_drain_step[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](mut api: Api[B, E, K, S, C]) -> Bool:
    """One look at the drain: whether it is over. With no tunnels it is over."""
    if not api.tunnels:
        return True
    return drain_step(api.tunnels.value(), api.now())


def terminal_step[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, P: PollStream & Deinitable
](mut api: Api[B, E, K, S, C], mut terminal: Terminal[P]) -> Bool:
    """One round of `terminal` at the monotonic clock (its patience and its tunnel's timers; the session touch reads the wall clock) over the `Api`'s signing, tunnels, hosts and sessions (the session table is lent to the
    terminal for the round, so its `touch` is the table's). Whether the terminal is still running."""
    var lent = ApiTouch(Sessions(), api.unix_now())
    swap(lent.sessions, api.sessions)
    var running = terminal.step(api.ssh, api.tunnels, api.enrolled, lent, api.now())
    swap(lent.sessions, api.sessions)
    return running
