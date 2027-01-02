# =============================================================================
# deadline.mojo -- the write deadline of a listener's connections.
# =============================================================================
#
# The port of `WriteDeadline` of crates/hostkeeper-coordinator/src/listen.rs. A response the peer does not read must not hold a connection (and its slot)
# for ever, and a peer that reads a long response slowly must not be cut off: the clock starts when a write first has to wait, stops when a write makes
# progress, and runs out when the patience has passed with no progress. `Deadline.limit(progressed)` is that rule over a komira `Clock`; the listener's
# stream asks it after each try to write.
#
# Differences from the Rust: the Rust wraps an `AsyncWrite` and forwards reads, flushes and shutdowns; this is the clock rule alone and wraps nothing, and
# `Patience.release`, which turns the deadline off for an upgraded console stream, is not a type here: an upgraded connection is handed over as a
# `PollStream` (accept.mojo `TlsStream`), whose writes never wait, so it has no deadline to turn off.
# =============================================================================

from clock import Clock as MonoClock


struct Deadline[C: MonoClock](Movable):
    """The no-progress limit of one connection's writes, over the clock `C`."""

    var _clock: Self.C
    var _patience_ns: UInt64
    var _started: Optional[UInt64]
    """The time the write that is waiting first had to wait; none while the last write made progress."""

    def __init__(out self, var clock: Self.C, patience_ns: UInt64):
        self._clock = clock^
        self._patience_ns = patience_ns
        self._started = Optional[UInt64]()

    def limit(mut self, progressed: Bool) -> Bool:
        """After a try to write: `progressed` says it moved bytes. True when a write has waited for the patience (the clock then starts again at the next wait);
        a write that progressed stops the clock, the first one that did not starts it."""
        if progressed:
            self._started = Optional[UInt64]()
            return False
        var now = self._clock.now_ns()
        if not self._started:
            self._started = Optional[UInt64](now)
            return False
        if now - self._started.value() >= self._patience_ns:
            self._started = Optional[UInt64]()
            return True
        return False
