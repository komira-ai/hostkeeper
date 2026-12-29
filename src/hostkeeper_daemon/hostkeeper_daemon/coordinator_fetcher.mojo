# =============================================================================
# coordinator_fetcher.mojo -- the fetcher of the `coordinator` store.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/coordinator_store.rs (the Rust module is named `coordinator_store`; this one is
# not, so that it never clashes with the Mojo package `hostkeeper_coordinator_store`). It is the package layer's `Fetcher`
# (`hostkeeper_package.ports`) over the coordinator's agent listener, which the host reaches by its mutual TLS (`Fetch`, the
# seam of `fetch_seam`: the host's current certificate, the CA the config pins).
#
#   * What it asks. The URL it is given is the store's blob URL, a path of the coordinator (`/` and the entry's locator); the
#     path is sent as it is, and no credential, redirect or challenge of a `Request` is used: the coordinator is told who
#     the host is by its certificate.
#   * What it takes. At most `max_bytes` of body (the daemon passes `max_package_bytes`), in the time left to the transfer's
#     deadline on the injected clock. The sink is told no length (`None`), because the link gives the sink the body, not the
#     head.
#   * How it fails. A 404 and any other status is `NetError.status`; a body longer than the bound, a connection that failed
#     or was refused, a host with no certificate are `NetError.connect`; a short body is `NetError.truncated`; the deadline
#     is `NetError.deadline_exceeded`. The package layer defers every one of them as `fetch_failed`.
#
# Deviations from the Rust:
#   * The closure the Rust hands to `Fetch::get` is `_Bridge`, a `ByteSink` that holds the package layer's `Sink` through a
#     safe `Pointer` over the caller's `mut` argument (private to this module, in no public signature), and keeps whether
#     the sink was begun and whether it stopped the transfer.
#   * The Rust sink stops the transfer with `io::ErrorKind::Interrupted`; the bridge raises `IoError.other(STOPPED_TEXT)`
#     and remembers it stopped. A `GetError.SINK` is a stop when the bridge stopped, or when its text is `STOPPED_TEXT`
#     (what a `Fetch` that carries the error kind's text across reports for `Interrupted`).
# =============================================================================

from hostkeeper_package.ports import Fetcher, Got, Limit, NetError, Sink, Stop, Url, remaining_secs
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.clock import StepClock

from hostkeeper_daemon.fetch_seam import Answer, Bound, ByteSink, Fetch, GetError

comptime STOPPED_TEXT = "operation interrupted"
"""The text of the sink error that says the sink ended the transfer: Rust's `io::ErrorKind::Interrupted`."""


struct _Bridge[S: Sink, origin: Origin[mut=True]](ByteSink):
    """The `ByteSink` the coordinator's body is given to: it begins the package layer's sink once, before the first byte, and
    gives it each chunk; a sink that raises `Stop` ends the transfer with an error of this bridge's own."""

    var sink: Pointer[Self.S, Self.origin]
    var begun: Bool
    var stopped: Bool

    def __init__(out self, ref [Self.origin] sink: Self.S):
        self.sink = Pointer(to=sink)
        self.begun = False
        self.stopped = False

    def begin_once(mut self) raises Stop:
        """Tells the sink the transfer began, with no length, the first time only."""
        if not self.begun:
            self.begun = True
            self.sink[].begin(Optional[UInt64]())

    def chunk(mut self, bytes: Span[UInt8, _]) raises IoError:
        try:
            self.begin_once()
            self.sink[].chunk(List[UInt8](bytes))
        except:
            self.stopped = True
            raise IoError.other(STOPPED_TEXT)


struct CoordinatorFetcher[F: Fetch, C: StepClock](Fetcher, Copyable, Movable):
    """The `Fetcher` of the coordinator store."""

    var fetch: Self.F
    """The coordinator, as the mirror reads it."""
    var clock: Self.C
    """The clock the deadline of each transfer is read on."""
    var max_bytes: UInt64
    """The most bytes of a body."""

    def __init__(out self, var fetch: Self.F, var clock: Self.C, max_bytes: UInt64):
        """The coordinator read through `fetch`, a body at most `max_bytes` long, the deadline of each transfer read on
        `clock`."""
        self.fetch = fetch^
        self.clock = clock^
        self.max_bytes = max_bytes

    def get[S: Sink](self, url: Url, mut sink: S, limit: Limit) raises NetError -> Got:
        var bound = Bound(self.max_bytes, remaining_secs(limit.deadline, self.clock))
        var bridge = _Bridge(sink)
        var answer: Answer
        try:
            answer = self.fetch.get(url.as_str(), bound, bridge)
        except e:
            if e.kind == GetError.SINK:
                if bridge.stopped or e.text == STOPPED_TEXT:
                    return Got.stopped()
                raise NetError.io()
            if e.kind == GetError.STATUS:
                raise NetError.status(UInt16(e.code))
            if e.kind == GetError.TRUNCATED:
                raise NetError.truncated()
            if e.kind == GetError.DEADLINE:
                raise NetError.deadline_exceeded()
            raise NetError.connect()
        if answer.kind == Answer.NOT_FOUND:
            raise NetError.status(404)
        if bridge.begun:
            return Got.complete()
        try:
            bridge.begin_once()
        except:
            return Got.stopped()
        return Got.complete()
