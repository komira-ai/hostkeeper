# =============================================================================
# health.mojo -- whether the coordinator serves: `/healthz` and `/readyz`.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/health.rs: `Verdict`, `Serving`, `liveness`, `verdict` and the answer of the
# probes. A copy of `Serving` shares its state (the program sets it from its start, a listener's thread reads it); it only moves
# forward, starting then serving then draining.
#
# Differences from the Rust: `health_answer` is none for what is not a probe (the listener answers `404 not_found`); a HEAD is
# answered as a GET and the listener leaves the body out. The connection, `drain_on` and `serve` are the listener's and the
# program's.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_store.backend import Backend, Health
from sync import SpinMutex

from hostkeeper_coordinator_api.types import ApiResponse, Header

comptime HEALTH_PATH: StaticString = "/healthz"
"""The path of the liveness check."""
comptime READY_PATH: StaticString = "/readyz"
"""The path of the readiness check."""


struct Verdict(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What the health listener says of the coordinator."""

    comptime OK = Verdict(0)
    """Every listener is bound and serving, and the store takes writes: 200 `ok`."""
    comptime STARTING = Verdict(1)
    """Not every listener is bound yet: 503 `starting`."""
    comptime STORE_UNREACHABLE = Verdict(2)
    """The link to the database is lost: 503 `store_unreachable`."""
    comptime DRAINING = Verdict(3)
    """The coordinator was told to stop: 503 `draining`."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def token(self) -> String:
        """The body of the answer: `ok`, or the reason token."""
        if self.kind == Self.OK.kind:
            return String("ok")
        if self.kind == Self.STARTING.kind:
            return String("starting")
        if self.kind == Self.STORE_UNREACHABLE.kind:
            return String("store_unreachable")
        return String("draining")

    def status(self) -> Int:
        """200 for `OK`, 503 for any other."""
        return 200 if self.kind == Self.OK.kind else 503

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.token())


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

    def set(self):
        """Says that every listener is bound and serving, unless the coordinator is draining."""
        self._cell[].mutex.lock()
        if self._cell[].state < ServingCell.SET:
            self._cell[].state = ServingCell.SET
        self._cell[].mutex.unlock()

    def drain(self):
        """Says that the coordinator was told to stop: from now on it is draining."""
        self._cell[].mutex.lock()
        self._cell[].state = ServingCell.DRAINING
        self._cell[].mutex.unlock()

    def _state(self) -> UInt8:
        self._cell[].mutex.lock()
        var state = self._cell[].state
        self._cell[].mutex.unlock()
        return state

    def is_set(self) -> Bool:
        """Whether `set` or `drain` was called."""
        return self._state() != ServingCell.STARTING

    def is_draining(self) -> Bool:
        """Whether `drain` was called."""
        return self._state() == ServingCell.DRAINING


def liveness(serving: Serving) -> Verdict:
    """What the liveness check says: `STARTING` until every listener is bound, `OK` after, whatever the store and a drain say."""
    if serving.is_set():
        return Verdict.OK
    return Verdict.STARTING


def verdict[B: Backend](core: Core[B], serving: Serving) -> Verdict:
    """What the readiness check says: `DRAINING` first, then `STARTING`, then the store's health, from memory."""
    if serving.is_draining():
        return Verdict.DRAINING
    if not serving.is_set():
        return Verdict.STARTING
    if core.ops.health() == Health.UP:
        return Verdict.OK
    return Verdict.STORE_UNREACHABLE


def health_answer[B: Backend](core: Core[B], serving: Serving, method: String, path: String) -> Optional[ApiResponse]:
    """The answer to GET or HEAD of `/healthz` (the liveness verdict) or `/readyz` (the readiness verdict): the status, the token
    as plain text, `no-store`. None for any other path or method."""
    var asks = (path == HEALTH_PATH or path == READY_PATH) and (method == "GET" or method == "HEAD")
    if not asks:
        return Optional[ApiResponse]()
    var said = liveness(serving) if path == HEALTH_PATH else verdict(core, serving)
    var headers = List[Header]()
    headers.append(Header("content-type", "text/plain; charset=utf-8"))
    headers.append(Header("cache-control", "no-store"))
    return Optional[ApiResponse](ApiResponse(said.status(), headers^, List[UInt8](said.token().as_bytes())))
