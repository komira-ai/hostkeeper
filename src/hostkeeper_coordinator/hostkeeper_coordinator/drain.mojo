# =============================================================================
# drain.mojo -- the stop of `serve`, stepped on the coordinator's clock.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/config_stop.rs (`stopped`), whose module doc is the order kept here. From SIGTERM or SIGINT the health
# listener answers `/readyz` `503 draining`, so an edge that checks it stops choosing this coordinator, and for `--drain-delay-secs` every listener goes
# on accepting and serving. The delay starts at the signal, not at the start. Then, in this order:
#
#   1. the heartbeat, private and LAN listeners accept no more connections (`stop_accepting`), and each open connection is told to finish;
#   2. every held `Releases.WaitConverged` call is answered as at its `wait_secs` (`stop_waits`);
#   3. the console's streams close and clean up (`console_drained`), for `DRAIN_GRACE_SECS` at most;
#   4. the SSH tunnels end on their own or are closed after `--ssh-drain-s` (`ssh_drained`, which begins the drain on its first call);
#   5. once no connection of those listeners is open (`open_connections`), the stop is over and the process exits 0.
#
# The periodic work and the health listener go on until then. Nothing here checks the delay against the edge's values: the deploy does, once. A listener
# whose socket broke (`serving_failed`) ends the stop with its error at any step, before the signal too, with nothing drained.
#
# Differences from the Rust, stated:
#   * The Rust awaits futures on tokio's clock; a `Drain` is a state machine the caller steps with the coordinator's monotonic seconds (`signalled` at the
#     signal, `step` on every look after it), and it reads no clock of its own, so a test gives it the seconds it wants.
#   * What the stop drives is the trait `Stopping`, which the program implements over its health handle, `Graceful`, the waits, the console, the tunnels and
#     its listeners' threads; a test implements it with a recorder.
#   * The Rust's stop signal can fail (the signal handler cannot be read) and that is an `Io`; the Mojo program polls `shutdown_requested()` (or a test's
#     `Stop`), which cannot fail, so `Drain` has no failed signal: the error of a broken listener is what ends a stop early.
#   * The Rust console drain is `Coordinator::console_drain(DRAIN_GRACE)`, which gives up inside the call after 40 seconds; here the grace is the
#     stop's: `console_drained` is asked again on every step until it says True or `DRAIN_GRACE_SECS` after the stop began accepting no more, and then
#     the stop goes on to the tunnels. `DRAIN_GRACE_SECS` is the 40 of hostkeeper_coordinator_console.console, written again here so that this module
#     imports no package but `start_error`.
# =============================================================================

from hostkeeper_coordinator.start_error import StartError

comptime DRAIN_GRACE_SECS: UInt64 = 40
"""How long after the stop began accepting no more the console's streams are given to end: then the stop goes on without them."""

comptime _WAITING: Int = 0
"""No signal yet."""
comptime _DELAY: Int = 1
"""Signalled and drained; the listeners serve on until the delay has passed."""
comptime _CONSOLE: Int = 2
"""Not accepting, the waits answered; the console's streams are ending."""
comptime _SSH: Int = 3
"""The console is done; the tunnels are ending."""
comptime _CLOSING: Int = 4
"""The tunnels are done; the open connections are ending."""
comptime _DONE: Int = 5
"""The stop is over."""


trait Stopping(Movable, Deinitable):
    """What the stop drives: the program's health handle, listeners, waits, console and tunnels."""

    def drain(mut self):
        """The health listener says draining (`/readyz` 503), once, at the signal."""
        ...

    def stop_accepting(mut self):
        """The listeners accept no more connections, and each open one is told to finish (`Graceful.stop`)."""
        ...

    def stop_waits(mut self):
        """Every held `Releases.WaitConverged` call is answered as at its `wait_secs`."""
        ...

    def console_drained(mut self) -> Bool:
        """One look at the console's streams, each told to stop; True when none is left."""
        ...

    def ssh_drained(mut self) -> Bool:
        """One look at the SSH tunnels: the drain begins on the first call, and the answer is True when it is over (at once with no tunnels)."""
        ...

    def open_connections(self) -> Int:
        """How many connections of the listeners are open."""
        ...

    def serving_failed(self) -> Optional[String]:
        """Why a listener's socket broke, or nothing while they all serve."""
        ...


struct Drain[S: Stopping](Movable):
    """The stop of `serve`, a state machine stepped on the coordinator's monotonic seconds."""

    var stopping: Self.S
    """What the stop drives; the caller keeps using it (its listeners, its health) through the drain."""
    var delay_secs: UInt64
    """`--drain-delay-secs`: how long after the signal the listeners serve on."""
    var _phase: Int
    var _signal_at: UInt64
    var _console_from: UInt64

    def __init__(out self, var stopping: Self.S, delay_secs: UInt64):
        self.stopping = stopping^
        self.delay_secs = delay_secs
        self._phase = _WAITING
        self._signal_at = 0
        self._console_from = 0

    def signalled(mut self, now: UInt64):
        """The stop signal came at `now`: the health listener drains at once. The delay counts from here. A second call changes nothing."""
        if self._phase != _WAITING:
            return
        self._signal_at = now
        self._phase = _DELAY
        self.stopping.drain()

    def is_signalled(self) -> Bool:
        """Whether `signalled` has been called."""
        return self._phase != _WAITING

    def step(mut self, now: UInt64) raises StartError -> Bool:
        """One look at `now`: moves the stop as far as it can go and answers True when it is over. Before the signal it only looks for a broken listener.

        Raises an io `StartError` with the reason of a listener whose socket broke, at any step before the stop is over."""
        if self._phase == _DONE:
            return True
        var failed = self.stopping.serving_failed()
        if failed:
            raise StartError.io(failed.value())
        if self._phase == _WAITING:
            return False
        if self._phase == _DELAY:
            if now < self._signal_at or now - self._signal_at < self.delay_secs:
                return False
            self.stopping.stop_accepting()
            self.stopping.stop_waits()
            self._console_from = now
            self._phase = _CONSOLE
        if self._phase == _CONSOLE:
            if not self.stopping.console_drained():
                if now < self._console_from or now - self._console_from < DRAIN_GRACE_SECS:
                    return False
            self._phase = _SSH
        if self._phase == _SSH:
            if not self.stopping.ssh_drained():
                return False
            self._phase = _CLOSING
        if self.stopping.open_connections() > 0:
            return False
        self._phase = _DONE
        return True
