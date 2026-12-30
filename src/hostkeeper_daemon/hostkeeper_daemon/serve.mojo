# =============================================================================
# serve.mojo -- serving a started daemon: the loops, until the daemon is asked to exit or is sent SIGTERM.
# =============================================================================
#
# The port of `serve` and `serve_until` of crates/hostkeeper-daemon/src/start.rs (lines 400-440). The daemon serves nothing on the
# host: it binds no socket. What it does is seen through the coordinator, and orders reach it only in a heartbeat's answer. `serve`
# starts the enrollment and heartbeat loops (`ServeLoops.start`, the enrollment loop first) and returns once the daemon is asked to
# exit for its own update (`Restart`): then the loops are told to stop, and the binary exits with status 0. `serve_until` also
# returns at the daemon's SIGTERM (`Terminated`), after the clean-shutdown marker is judged (`ServeLoops.judge_shutdown`).
#
# Deviations from the Rust:
#   * There is no async runtime: the wait is a loop that reads the two flags every `SERVE_POLL_MS` real milliseconds (the poll
#     shape of every wait of this package). No test asserts a time: the tests set the flags.
#   * Rust's `Links` (the loops, their stop handle and the health keeper) is the trait `ServeLoops`, which step H18 implements;
#     `NoLoops` is the loops of a build that has none. The health keeper (step H21) is behind `judge_shutdown`.
#   * The wait between two looks is `Pause.wait` (`SleepPause`, `SERVE_POLL_MS` real milliseconds, in the daemon); `serve_paced` takes it
#     as a parameter so that a test makes a look that finds nothing, and then the flag set, without a clock.
#   * `started._lock` stays held until the function ends, as in Rust: `started^.end()` is the last thing done.
# =============================================================================

from hostkeeper_daemon._sys import sleep_ms
from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.start import Started
from hostkeeper_daemon.terminate import Terminated

comptime SERVE_POLL_MS: Int = 25
"""How long `serve_until` sleeps between two looks at the flags it waits for."""


trait Pause(Copyable, Movable, Deinitable):
    """How long `serve_paced` waits between two looks at the flags it waits for."""

    def wait(self):
        """Returns after the pause."""
        ...


struct SleepPause(Pause, Copyable, Movable):
    """The pause of the daemon: `SERVE_POLL_MS` real milliseconds."""

    def __init__(out self):
        pass

    def wait(self):
        """Sleeps `SERVE_POLL_MS`."""
        sleep_ms(SERVE_POLL_MS)


trait ServeLoops(Copyable, Movable, Deinitable):
    """What serving runs beside the daemon: its enrollment and heartbeat loops and its health keeper (step H18's `Links`)."""

    def start[P: DaemonPorts](self, daemon: Daemon[P]):
        """Starts the loops over `daemon` (`Links::start`)."""
        ...

    def judge_shutdown(self):
        """The daemon was sent SIGTERM: judges the clean-shutdown marker before the loops stop (`HealthKeeper::stopping`); nothing
        when there is no keeper."""
        ...

    def stop(self):
        """Tells the loops to stop."""
        ...


struct NoLoops(ServeLoops, Copyable, Movable):
    """The loops of a build that has none: nothing starts, nothing is judged, nothing stops."""

    def __init__(out self):
        pass

    def start[P: DaemonPorts](self, daemon: Daemon[P]):
        """Starts nothing."""
        pass

    def judge_shutdown(self):
        """Judges nothing."""
        pass

    def stop(self):
        """Stops nothing."""
        pass


def serve[P: DaemonPorts, L: ServeLoops](var started: Started[P], loops: L):
    """Serves `started`, holding its lock, until the daemon is asked to exit for its own update (`serve_until` with a SIGTERM
    that never comes)."""
    serve_until(started^, loops, Terminated.never())


def serve_until[P: DaemonPorts, L: ServeLoops](var started: Started[P], loops: L, terminated: Terminated):
    """`serve`, which also returns at `terminated`: then, before the loops are told to stop, the clean-shutdown marker is judged
    (`loops.judge_shutdown`). The state-directory lock is held until this returns."""
    serve_paced(started^, loops, terminated, SleepPause())


def serve_paced[
    P: DaemonPorts, L: ServeLoops, W: Pause
](var started: Started[P], loops: L, terminated: Terminated, pause: W):
    """`serve_until`, waiting `pause.wait()` between two looks at the flags."""
    var restart = started.daemon.ctx.restart.copy()
    loops.start(started.daemon_handle())
    var judged = False
    while True:
        if restart.requested():
            break
        if terminated.is_set():
            judged = True
            break
        pause.wait()
    if judged:
        loops.judge_shutdown()
    loops.stop()
    started^.end()
