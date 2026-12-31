# =============================================================================
# health.mojo -- whether the coordinator serves: `/healthz` and `/readyz`.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/health.rs. FOUNDATION SHELL: `Serving` below is the contract the `Api` is built
# over (api.mojo); the plain-routes work of this step adds `set`, `drain`, `is_set`, `is_draining`, `Verdict`, `liveness`,
# `verdict` and `answer`, and keeps every name here. A copy of `Serving` shares its state (the program sets it from its start, a
# listener's thread reads it).
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex


struct ServingCell(Movable):
    """What the copies of a `Serving` share."""

    comptime STARTING: UInt8 = 0
    comptime SET: UInt8 = 1
    comptime DRAINING: UInt8 = 2

    var mutex: SpinMutex
    var state: UInt8

    def __init__(out self):
        self.mutex = SpinMutex()
        self.state = Self.STARTING


struct Serving(Copyable, Movable):
    """Whether the coordinator is starting, serving or draining."""

    var _cell: ArcPointer[ServingCell]

    def __init__(out self):
        """A coordinator that is starting."""
        self._cell = ArcPointer[ServingCell](ServingCell())
