# =============================================================================
# shared_api.mojo -- one `Api` shared by every thread of the program, one call at a time.
# =============================================================================
#
# The routes of hostkeeper_coordinator_api take `mut api: Api[...]` and are called one at a time. The program's threads (the connection lane's workers, the
# stream lane's threads, the reload, jobs and instance threads, the stop) all need that one `Api`, so it lives in a heap cell behind a `SpinMutex`, and a
# `SharedApi` is a handle to the cell (its copies share it). Each operation a thread needs is one method that takes the lock, makes the one call of the api
# package it stands for and gives the lock back. The lock is held for that whole call: no call waits for a peer on a socket, but a call that reaches the store
# waits, under the lock, for a session of the pool (see the first difference below). None calls another of these methods while it holds the lock (the mutex is
# not reentrant).
#
# `LockedHandler` is the `Handler` a connection is served with: `handle` is `SharedApi.route`. The program's connection lane serves the connection itself
# (conn_lane.mojo: it needs the TLS stream to hand an upgraded connection to the stream lane), so `upgraded` is never reached there; a caller that does
# reach it has its stream closed and what the route attached ended, as a `101` that could not be written.
#
# Differences from the Rust, stated:
#   * The Rust shares an `Arc<Coordinator>` whose stores each lock themselves; here the whole `Api` is behind one lock (the design of the api package: "one call
#     at a time"). A call that waits on the store therefore holds the lock while it waits; the lanes are sized so that only the workers of the connection lane
#     and the few threads of the ticks contend for it.
#   * `terminal_step` answers what `hostkeeper_coordinator_api.ssh_tick.terminal_step` answers (whether the terminal is still running), `console_step` what
#     `StreamRun.step` answers (whether the stream is over): the two answers are opposite, as in the api package's own drivers.
#   * `stop_waits` is `coordinator.core.waits.stop()`: the Mojo `Waits` has it.
#   * `health` (beyond the contract's list) answers the probes of the health listener over the same `Api`: the verdict reads the store's health through
#     `core.ops`, which lives in the `Api`. A probe therefore waits for a call in progress, where the Rust's health listener reads its coordinator without a lock.
#   * `upgrades_pending` (beyond the contract's list) is what the tests of the lanes read to see a stream begin.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_console.stream import StreamRun, finish_not_upgraded as finish_console_not_upgraded
from hostkeeper_coordinator_console.sweep import console_drain
from hostkeeper_coordinator_fleet.stream_port import PollStream
from hostkeeper_coordinator_ssh.ssh_terminal import Terminal
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis
from log import ArgStr, Field, info, warn
from sync import SpinMutex

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.health import Serving, health_answer
from hostkeeper_coordinator_api.initial_admin import Outcome as AdminOutcome, adopt_initial_admin
from hostkeeper_coordinator_api.reload import ReloadReport, reload_all
from hostkeeper_coordinator_api.route import route as route_request
from hostkeeper_coordinator_api.run_upgrade import (
    start_console as start_console_of,
    start_terminal as start_terminal_of,
    sweep_console as sweep_console_of,
)
from hostkeeper_coordinator_api.ssh_tick import (
    ssh_drain as ssh_drain_of,
    ssh_drain_step as ssh_drain_step_of,
    ssh_tick as ssh_tick_of,
    terminal_step as terminal_step_of,
)
from hostkeeper_coordinator_api.tls_source import TlsSource
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Handler, Upgrade

comptime _MODULE = "hostkeeper_coordinator.shared_api"


struct _ApiCell[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](Movable):
    """What the copies of a `SharedApi` share: the lock and the `Api` it guards."""

    var lock: SpinMutex
    var api: Api[Self.B, Self.E, Self.K, Self.S, Self.C]

    def __init__(out self, var api: Api[Self.B, Self.E, Self.K, Self.S, Self.C]):
        self.lock = SpinMutex()
        self.api = api^


def _console_step[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, P: PollStream & Deinitable
](mut api: Api[B, E, K, S, C], mut run: StreamRun[P]) -> Bool:
    return run.step(api.console, api.coordinator, api.enrolled)


def _console_drain[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](mut api: Api[B, E, K, S, C]) -> Bool:
    return console_drain(api.console)


def _stop_waits[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](api: Api[B, E, K, S, C]):
    api.coordinator.core.waits.stop()


def _finish_not_upgraded[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], upgrade: Upgrade):
    """What `run_upgrade` does for a `101` that was not written: a console session ends with the cause `not_upgraded`, a terminal's start is dropped."""
    if upgrade.kind == Upgrade.CONSOLE:
        var attached = api.upgrades.take_console(upgrade.ticket)
        if attached:
            finish_console_not_upgraded(api.console, api.coordinator, attached.value())
        return
    _ = api.upgrades.take_terminal(upgrade.ticket)


def _look_at_initial_admin[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](mut api: Api[B, E, K, S, C]):
    """One look at the initial-admin file: a change is logged at info, a refusal at warn (its text names the flag, never the password), as the Rust's
    `report` of `watch_every` does."""
    try:
        var outcome = adopt_initial_admin(api)
        if outcome == AdminOutcome(AdminOutcome.ADOPTED):
            info["the initial-admin file was looked at", _MODULE](Field("outcome", ArgStr("adopted")))
        elif outcome == AdminOutcome(AdminOutcome.EXPIRED):
            info["the initial-admin file was looked at", _MODULE](Field("outcome", ArgStr("expired")))
    except why:
        warn["the initial-admin file was not applied", _MODULE](Field("why", ArgStr(String(why))))


def _health[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C], method: String, path: String) -> Optional[ApiResponse]:
    return health_answer(api.coordinator.core, api.serving, method, path)


struct SharedApi[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](Copyable, Movable):
    """A handle to one `Api` behind one lock: a copy is another handle to the same. Every method takes the lock for its own duration only."""

    var _cell: ArcPointer[_ApiCell[Self.B, Self.E, Self.K, Self.S, Self.C]]

    def __init__(out self, var api: Api[Self.B, Self.E, Self.K, Self.S, Self.C]):
        """Puts `api` behind the lock; the handle and its copies are the only way to reach it."""
        self._cell = ArcPointer[_ApiCell[Self.B, Self.E, Self.K, Self.S, Self.C]](_ApiCell[Self.B, Self.E, Self.K, Self.S, Self.C](api^))

    def route(self, var request: ApiRequest) -> ApiResponse:
        """The answer to `request` (`route` of the api package), the call made under the lock."""
        self._cell[].lock.lock()
        var answer = route_request(self._cell[].api, request^)
        self._cell[].lock.unlock()
        return answer^

    def reload(self, mut sources: List[TlsSource]) -> ReloadReport:
        """One look at each TLS source, then the tokens, the operator keys and the console files (`reload_all` of the api package)."""
        self._cell[].lock.lock()
        var report = reload_all(self._cell[].api, sources)
        self._cell[].lock.unlock()
        return report^

    def serving(self) -> Serving:
        """A copy of the `Api`'s `Serving`: it shares its state, so `set` and `drain` made on it are the api's."""
        self._cell[].lock.lock()
        var serving = self._cell[].api.serving.copy()
        self._cell[].lock.unlock()
        return serving^

    def now(self) -> UInt64:
        """The coordinator's seconds since it started (the `now` of `Api`)."""
        self._cell[].lock.lock()
        var now = self._cell[].api.now()
        self._cell[].lock.unlock()
        return now

    def health(self, method: String, path: String) -> Optional[ApiResponse]:
        """The answer of the health listener to `method` `path` (`health_answer`): none for anything that is not a probe."""
        self._cell[].lock.lock()
        var answer = _health(self._cell[].api, method, path)
        self._cell[].lock.unlock()
        return answer^

    def upgrades_pending(self) -> Int:
        """How many upgrades a route made ready and no stream has taken yet (`Upgrades.count`)."""
        self._cell[].lock.lock()
        var count = self._cell[].api.upgrades.count()
        self._cell[].lock.unlock()
        return count

    # ---- the streams ---------------------------------------------------------------------------------------------------------

    def start_console[
        P: PollStream & Deinitable
    ](self, ticket: UInt64, var stream: P, var ahead: List[UInt8]) -> Optional[StreamRun[P]]:
        """The console stream the ticket's attach runs on `stream`, fed `ahead` first; none when the ticket names nothing."""
        self._cell[].lock.lock()
        var run = start_console_of(self._cell[].api, ticket, stream^, ahead^)
        self._cell[].lock.unlock()
        return run^

    def start_terminal[
        P: PollStream & Deinitable
    ](self, ticket: UInt64, var stream: P, var ahead: List[UInt8]) -> Optional[Terminal[P]]:
        """The terminal the ticket's start runs on `stream`, begun at the coordinator's clock; none when the ticket names nothing."""
        self._cell[].lock.lock()
        var terminal = start_terminal_of(self._cell[].api, ticket, stream^, ahead^)
        self._cell[].lock.unlock()
        return terminal^

    def console_step[P: PollStream & Deinitable](self, mut run: StreamRun[P]) -> Bool:
        """One step of `run` over the api's console and coordinator. True when the stream is over."""
        self._cell[].lock.lock()
        var over = _console_step(self._cell[].api, run)
        self._cell[].lock.unlock()
        return over

    def terminal_step[P: PollStream & Deinitable](self, mut terminal: Terminal[P]) -> Bool:
        """One round of `terminal` (`terminal_step` of the api package). True while the terminal is still running."""
        self._cell[].lock.lock()
        var running = terminal_step_of(self._cell[].api, terminal)
        self._cell[].lock.unlock()
        return running

    def sweep_console(self):
        """One pass of the console's sweep over the tokens, the accounts and the sessions."""
        self._cell[].lock.lock()
        sweep_console_of(self._cell[].api)
        self._cell[].lock.unlock()

    def finish_not_upgraded(self, upgrade: Upgrade):
        """Ends what a route attached for `upgrade` when no stream will run it: a console session ends with the cause `not_upgraded`, a terminal's start is
        dropped. Nothing when the ticket names nothing."""
        self._cell[].lock.lock()
        _finish_not_upgraded(self._cell[].api, upgrade)
        self._cell[].lock.unlock()

    # ---- the tunnels ---------------------------------------------------------------------------------------------------------

    def ssh_tick(self, budget: Int) -> Int:
        """One turn of the SSH tunnels: the poll when it is due, then at most `budget` relay steps; how many moved something. Nothing without tunnels."""
        self._cell[].lock.lock()
        var moved = ssh_tick_of(self._cell[].api, budget)
        self._cell[].lock.unlock()
        return moved

    def ssh_drain(self):
        """Begins the drain of the tunnels."""
        self._cell[].lock.lock()
        ssh_drain_of(self._cell[].api)
        self._cell[].lock.unlock()

    def ssh_drain_step(self) -> Bool:
        """One look at the tunnels' drain: whether it is over (with no tunnels it is)."""
        self._cell[].lock.lock()
        var over = ssh_drain_step_of(self._cell[].api)
        self._cell[].lock.unlock()
        return over

    # ---- the stop and the ticks ----------------------------------------------------------------------------------------------

    def console_drain(self) -> Bool:
        """One look at the console's streams at the stop: each live one is told to stop; whether none is left."""
        self._cell[].lock.lock()
        var drained = _console_drain(self._cell[].api)
        self._cell[].lock.unlock()
        return drained

    def stop_waits(self):
        """Ends every held `WaitConverged` wait, and each wait held from now on (`coordinator.waits.stop()`)."""
        self._cell[].lock.lock()
        _stop_waits(self._cell[].api)
        self._cell[].lock.unlock()

    def look_at_initial_admin(self):
        """One look at the initial-admin file. A look that fails is logged and never raises."""
        self._cell[].lock.lock()
        _look_at_initial_admin(self._cell[].api)
        self._cell[].lock.unlock()

    def reload_prerequisites(self):
        """One look at the host prerequisites file: a file that cannot be applied keeps the one in use (its outcome is not needed here)."""
        self._cell[].lock.lock()
        _ = self._cell[].api.prerequisites.reload()
        self._cell[].lock.unlock()


struct LockedHandler[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](Handler):
    """A `SharedApi` as the `Handler` a connection is served with: every request is routed under the lock."""

    var shared: SharedApi[Self.B, Self.E, Self.K, Self.S, Self.C]

    def __init__(out self, var shared: SharedApi[Self.B, Self.E, Self.K, Self.S, Self.C]):
        self.shared = shared^

    def handle(mut self, var request: ApiRequest) -> ApiResponse:
        return self.shared.route(request^)

    def upgraded[
        P: PollStream & Deinitable
    ](mut self, var stream: P, upgrade: Upgrade, var ahead: List[UInt8], written: Bool):
        """Not reached by the program's connection lane, which serves the connection itself; for a caller that does reach it: what the route attached is
        ended (`not_upgraded`) and the stream is closed."""
        self.shared.finish_not_upgraded(upgrade)
        stream.close()
