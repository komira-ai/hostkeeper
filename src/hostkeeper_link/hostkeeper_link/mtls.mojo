# =============================================================================
# mtls.mojo -- the link to the coordinator over JSON on mutual TLS.
# =============================================================================
#
# The port of `JsonMtlsLink`, `handshaken` and `client_config` use of crates/hostkeeper-link/src/mtls.rs (the endpoint, the
# pinned roots and the TLS configuration are `trust`; the request and the answer are `http_answer`; the connection is `dial`
# and `stream_io`). One heartbeat is one POST over a new TLS connection (HTTP/1.1, `Connection: close`), and the bound of the
# call (`CALL_SECS`) starts after the lookup, on the link's clock.
#
# The addresses of `Reach` are tried in order: each has an equal share of the call for its connect and its handshake (never
# less than a second, never more than is left); the first whose handshake completes is the coordinator, which the reach
# remembers, and the rest of the call (the request and the reply) has what is left of the whole bound. A failure after the
# handshake ends the call. The TLS configuration, which holds the identity, is built before any dial: an identity TLS cannot
# use is `UNTRUSTED(CLIENT_IDENTITY)` with nothing dialed.
#
# Deviations from the Rust: the constructor does not raise (the endpoint is the reach's, checked where the reach is made);
# the transport is komira's connector, so there is no `Transport` argument; the socket is bounded by `stream_io` on the
# link's clock where Rust's `Bounded` read the same clock.
# =============================================================================

from std.memory import ArcPointer

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import Reactor
from http_core.tls import TlsConfig
from sync import SpinMutex

from hostkeeper_config.daemon import DaemonConfig, Sha256Hex
from hostkeeper_steps._sys import IoError, join
from hostkeeper_steps.clock import StepClock

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.beat import Heartbeat
from hostkeeper_link.dial import CALL_SECS, TlsLine, dial_tls
from hostkeeper_link.http_answer import HEAD_MAX, REPLY_MAX, answer_of, request_bytes
from hostkeeper_link.order import Reply
from hostkeeper_link.pki import CA, CURRENT
from hostkeeper_link.port_traits import CoordinatorLink, Lookup
from hostkeeper_link.ports import ClientIdentity, LinkError, Log, MAX_HEARTBEAT_BYTES, ReplyFault, Unsendable
from hostkeeper_link.reach import Candidate, Reach, link_error_of
from hostkeeper_link.stream_io import new_reactor, left_of, read_to_end, share_of, write_all
from hostkeeper_link.trust import client_config, pinned_roots
from hostkeeper_link.wire_map import Update, heartbeat as wire_heartbeat, refusal_line, reply as wire_reply


comptime ALPN_HTTP1: StaticString = "http/1.1"


def handshaken[
    L: Lookup, G: Log, C: StepClock
](
    reach: Reach[L, G],
    trust_pem: String,
    identity: ClientIdentity,
    alpn: String,
    clock: C,
    mut reactor: Reactor[NoopSink],
    mut deadline_out: UInt64,
) raises LinkError -> TlsLine:
    """The first address of `reach` whose TLS handshake completes with `alpn` offered, which the reach is told of; the bound
    of the call ends at `deadline_out` (the call's seconds after the lookup, on `clock`). The error of the last address when
    none completes."""
    var first = Optional[TlsConfig]()
    first = Optional[TlsConfig](client_config(trust_pem, identity, alpn))
    var candidates: List[Candidate]
    try:
        candidates = reach.candidates()
    except e:
        raise link_error_of(e)
    var deadline = clock.mono_secs() + CALL_SECS
    deadline_out = deadline
    var share = share_of(left_of(clock, deadline), len(candidates))
    var last = LinkError.transport(ErrorKind.NOT_FOUND)
    for i in range(len(candidates)):
        var left = left_of(clock, deadline)
        if left == 0:
            last = LinkError.transport(ErrorKind.TIMED_OUT)
            continue
        var mine = share
        if left < mine:
            mine = left
        var config: TlsConfig
        if first:
            config = first.take()
            first = None
        else:
            config = client_config(trust_pem, identity, alpn)
        try:
            var line = dial_tls(config^, reach.name(), candidates[i].addr, mine, reactor)
            reach.reached(candidates[i])
            return line^
        except e:
            last = e^
    raise last^


struct _Dropped(Movable):
    var lock: SpinMutex
    var update: Optional[Update]

    def __init__(out self):
        self.lock = SpinMutex()
        self.update = None


struct JsonMtlsLink[L: Lookup, G: Log, C: StepClock](CoordinatorLink, Copyable, Movable):
    """The link to the coordinator over JSON on mutual TLS."""

    var _reach: Reach[Self.L, Self.G]
    var _pin: Sha256Hex
    var _ca_bundle: String
    var _clock: Self.C
    var _log: Self.G
    var _dropped: ArcPointer[_Dropped]

    def __init__(
        out self,
        config: DaemonConfig,
        pki: String,
        var reach: Reach[Self.L, Self.G],
        var clock: Self.C,
        var log: Self.G,
    ):
        """The link to the coordinator `reach` names, trusting the CA of the pki directory `pki` whose SHA-256 `config` pins,
        within the bound of each call on `clock`, logging to `log`."""
        self._reach = reach^
        self._pin = config.ca_sha256.copy()
        self._ca_bundle = join(join(pki, String(CURRENT)), String(CA))
        self._clock = clock^
        self._log = log^
        self._dropped = ArcPointer[_Dropped](_Dropped())

    def _exchange(self, identity: ClientIdentity, body: List[UInt8]) raises LinkError -> List[UInt8]:
        """Posts `body` over a new connection and returns every byte of the answer, up to the bound."""
        var trust = pinned_roots(self._ca_bundle, self._pin)
        var reactor = new_reactor()
        var deadline = UInt64(0)
        var line = handshaken(self._reach, trust, identity, String(ALPN_HTTP1), self._clock, reactor, deadline)
        var request = request_bytes(self._reach.endpoint().authority, Span(body))
        var raw = List[UInt8]()
        try:
            write_all(line.stream, reactor, self._clock, deadline, Span(request))
            var limit = HEAD_MAX + REPLY_MAX
            raw = read_to_end(line.stream, reactor, self._clock, deadline, limit + 1)
            if len(raw) > limit:
                raise LinkError.bad_reply(ReplyFault.OVER_BOUND)
        except e:
            line^.close()
            raise e^
        line^.close()
        return raw^

    def note(self, var update: Optional[Update]):
        """Logs an update of the answer that is not run, once, and again when it changes."""
        self._dropped[].lock.lock()
        var line = Optional[String]()
        if update:
            var same = False
            if self._dropped[].update:
                same = self._dropped[].update.value() == update.value()
            if not same:
                line = Optional[String](refusal_line(update.value()))
        self._dropped[].update = update^
        self._dropped[].lock.unlock()
        if line:
            self._log.line(line.value())

    def heartbeat(mut self, identity: ClientIdentity, beat: Heartbeat) raises LinkError -> Reply:
        var body: String
        try:
            body = wire_heartbeat(beat).write()
        except e:
            raise LinkError.unsendable_fact(e^)
        if body.byte_length() > MAX_HEARTBEAT_BYTES:
            raise LinkError.unsendable_fact(Unsendable.bytes(body.byte_length()))
        var raw = self._exchange(identity, List[UInt8](body.as_bytes()))
        var mapped = wire_reply(answer_of(Span(raw)))
        self.note(mapped.update.copy())
        return mapped.reply.copy()
