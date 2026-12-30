# =============================================================================
# terminate.mojo -- the daemon's SIGTERM.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/terminate.rs: what `serve_until` waits for
# beside the daemon's exit for its own update, so that a SIGTERM ends the daemon after
# its clean-shutdown marker is judged rather than by the signal's default action.
#
# Deviations from the Rust: there is no async runtime, so the Rust `Terminated` future
# is a handle that is polled (`is_set`); `std::future::pending()` is `Terminated.never()`
# and `std::future::ready(())` is `Terminated.already()`. The signal is komira's
# `async_rt.reactor.graceful_shutdown`, a process-wide flag that is never cleared and
# that SIGINT sets too (komira's handler takes both): `sigterm` can be taken once per
# process, and a test that needs a fake uses `Terminated.flag`. The komira install
# answers only yes or no, so the text of a failure carries no operating-system error.
# =============================================================================

from async_rt.reactor.graceful_shutdown import install_sigterm_handler, shutdown_requested

from hostkeeper_steps.deadman import StopFlag

from hostkeeper_daemon.alerts import AlertSink


struct Terminated(Copyable, Movable):
    """The Rust `Terminated` future, as a handle: it is "set" once SIGTERM came (or, for the fakes, once the test said so)."""

    comptime NEVER: Int = 0
    """Never set: the signal could not be taken, and keeps its default action."""
    comptime PROCESS: Int = 1
    """Set when the process was sent SIGTERM."""
    comptime FLAG: Int = 2
    """Set when a test sets its flag."""

    var kind: Int
    """Which of the three this is."""
    var _flag: StopFlag
    """The flag of `FLAG` (a fresh unset one for the other kinds)."""

    def __init__(out self, kind: Int, var flag: StopFlag):
        self.kind = kind
        self._flag = flag^

    @staticmethod
    def never() -> Self:
        """A future that never ends (`std::future::pending()`)."""
        return Self(Self.NEVER, StopFlag())

    @staticmethod
    def already() -> Self:
        """A future that has ended (`std::future::ready(())`): tests."""
        var flag = StopFlag()
        flag.request()
        return Self(Self.FLAG, flag^)

    @staticmethod
    def flag(flag: StopFlag) -> Self:
        """A future that ends once `flag` is set: tests set it with `flag.request()`."""
        return Self(Self.FLAG, flag.copy())

    def is_set(self) -> Bool:
        """Whether the daemon was sent SIGTERM (or the test's flag is set)."""
        if self.kind == Self.PROCESS:
            return shutdown_requested()
        if self.kind == Self.FLAG:
            return self._flag.is_set()
        return False


def sigterm(log: AlertSink) -> Terminated:
    """The daemon's SIGTERM, taken from its default action from this call on: a `Terminated` that is set at the first one.
    When the signal cannot be taken, that is logged to `log` and the result is never set, the signal keeping its default
    action."""
    return sigterm_taken(install_sigterm_handler(), log)


def sigterm_taken(installed: Bool, log: AlertSink) -> Terminated:
    """`sigterm` once the install is answered: `installed` says whether the signal handler could be installed."""
    if installed:
        return Terminated(Terminated.PROCESS, StopFlag())
    log.emit(
        "error: SIGTERM is not taken, so the daemon stops at it with no clean-shutdown marker: the signal handler could not"
        " be installed"
    )
    return Terminated.never()
