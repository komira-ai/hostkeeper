# =============================================================================
# restart.mojo -- the daemon's exit for its own update, asked for and waited on.
# =============================================================================
#
# The port of `Restart` in crates/hostkeeper-daemon/src/selfupdate.rs (lines 205-230): the
# daemon exits so that the service manager starts the new binary. Whoever finishes the
# update asks for the exit (`request`); `serve` waits for it beside SIGTERM.
#
# Deviations from the Rust: `tokio::sync::Notify` has no Mojo twin (no async runtime, no
# `Condvar`): the flag sits behind a `SpinMutex` in an `ArcPointer`, so copies of a `Restart`
# share it, and a waiter polls it with `sleep_ms(1)` slices, the shape of the dead-man's
# wait. `wait_slice` is new: it blocks for at most one slice and says whether the exit was
# asked for, so that `serve` polls it together with the SIGTERM flag.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_daemon._sys import sleep_ms


struct _RestartState(Movable):
    """The flag and the lock that guards it."""

    var lock: SpinMutex
    var asked: Bool

    def __init__(out self):
        self.lock = SpinMutex()
        self.asked = False


struct Restart(Copyable, Movable):
    """Whether the daemon was asked to exit for its own update. A handle: copies share the flag."""

    var _state: ArcPointer[_RestartState]

    def __init__(out self):
        """No exit asked for."""
        self._state = ArcPointer[_RestartState](_RestartState())

    def request(self):
        """Asks for the exit."""
        self._state[].lock.lock()
        self._state[].asked = True
        self._state[].lock.unlock()

    def requested(self) -> Bool:
        """Whether the exit was asked for."""
        self._state[].lock.lock()
        var asked = self._state[].asked
        self._state[].lock.unlock()
        return asked

    def wait(self):
        """Returns once the exit was asked for: at once when it already was."""
        while not self.requested():
            sleep_ms(1)

    def wait_slice(self) -> Bool:
        """Blocks at most one slice (a millisecond) and says whether the exit was asked for."""
        if self.requested():
            return True
        sleep_ms(1)
        return self.requested()
