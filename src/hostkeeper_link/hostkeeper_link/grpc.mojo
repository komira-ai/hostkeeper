# =============================================================================
# grpc.mojo -- the link to the coordinator over gRPC on mutual TLS.
# =============================================================================
#
# The port of `GrpcMtlsLink` of crates/hostkeeper-link/src/grpc.rs. One heartbeat is one unary call of
# `hostkeeper.agent.v1.Coordinator/Heartbeat` over a new connection, h2 on TLS, to the coordinator at an address of its reach
# (`grpc_call.GrpcCaller`). The request is the protobuf of `proto_map.heartbeat`, refused as unsendable above
# `MAX_HEARTBEAT_BYTES` before anything is dialed; the reply is read up to `GRPC_REPLY_MAX` and mapped by
# `proto_map.reply`, whose dropped order is logged once, and again when it changes. A reply that does not decode is malformed.
#
# Deviations from the Rust: the constructor does not raise; `bounded_by` takes whole seconds. A call is bounded by `dial.CALL_SECS` unless it is.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_config.daemon import DaemonConfig, Sha256Hex
from hostkeeper_proto.agent import HeartbeatRequest, HeartbeatResponse
from hostkeeper_steps._sys import join
from hostkeeper_steps.clock import StepClock
from proto_codec import decode_proto, encode_proto
from sync import SpinMutex

from hostkeeper_link.beat import Heartbeat
from hostkeeper_link.grpc_call import GrpcCaller
from hostkeeper_link.order import Reply
from hostkeeper_link.pki import CA, CURRENT
from hostkeeper_link.port_traits import CoordinatorLink, Lookup
from hostkeeper_link.ports import ClientIdentity, LinkError, Log, MAX_HEARTBEAT_BYTES, ReplyFault, Unsendable
from hostkeeper_link.proto_map import Dropped, heartbeat as proto_heartbeat, reply as proto_reply
from hostkeeper_link.reach import Reach
from hostkeeper_link.trust import pinned_roots

comptime HEARTBEAT_PATH_GRPC: StaticString = "/hostkeeper.agent.v1.Coordinator/Heartbeat"
"""The method the heartbeat is called at."""

comptime GRPC_REPLY_MAX: Int = 1024 * 1024
"""The most bytes of a response message that are read."""


struct _Dropped(Movable):
    var lock: SpinMutex
    var order: Optional[Dropped]

    def __init__(out self):
        self.lock = SpinMutex()
        self.order = None


struct GrpcMtlsLink[L: Lookup, G: Log, C: StepClock](CoordinatorLink, Copyable, Movable):
    """The link to the coordinator over gRPC on mutual TLS."""

    var _caller: GrpcCaller[Self.L, Self.G, Self.C]
    var _pin: Sha256Hex
    var _ca_bundle: String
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
        self._caller = GrpcCaller[Self.L, Self.G, Self.C](reach^, clock^)
        self._pin = config.ca_sha256.copy()
        self._ca_bundle = join(join(pki, String(CURRENT)), String(CA))
        self._log = log^
        self._dropped = ArcPointer[_Dropped](_Dropped())

    def bounded_by(var self, secs: UInt64) -> Self:
        """The same link with every call bounded by `secs` seconds instead of `CALL_SECS`: the bound komira's HTTP client keeps
        as its request timeout."""
        self._caller.set_bound(secs)
        return self^

    def note(self, var order: Optional[Dropped]):
        """Logs an order of the response that is not run, once, and again when it changes."""
        self._dropped[].lock.lock()
        var line = Optional[String]()
        if order:
            var same = False
            if self._dropped[].order:
                same = self._dropped[].order.value() == order.value()
            if not same:
                line = Optional[String](
                    "error: the coordinator's " + order.value().what + " is not run: " + order.value().why
                )
        self._dropped[].order = order^
        self._dropped[].lock.unlock()
        if line:
            self._log.line(line.value())

    def heartbeat(mut self, identity: ClientIdentity, beat: Heartbeat) raises LinkError -> Reply:
        var request: HeartbeatRequest
        try:
            request = proto_heartbeat(beat)
        except e:
            raise LinkError.unsendable_fact(e^)
        var body = List[UInt8]()
        try:
            body = encode_proto(request)
        except:
            raise LinkError.unsendable_fact(Unsendable.bytes(MAX_HEARTBEAT_BYTES + 1))
        if len(body) > MAX_HEARTBEAT_BYTES:
            raise LinkError.unsendable_fact(Unsendable.bytes(len(body)))
        var trust = pinned_roots(self._ca_bundle, self._pin)
        var bytes = self._caller.call(
            String(HEARTBEAT_PATH_GRPC), Span(body), trust, Optional[ClientIdentity](identity.copy()), GRPC_REPLY_MAX
        )
        var response: HeartbeatResponse
        try:
            response = decode_proto[HeartbeatResponse](bytes^)
        except:
            raise LinkError.bad_reply(ReplyFault.MALFORMED)
        var mapped = proto_reply(response)
        self.note(mapped.dropped.copy())
        return mapped.reply.copy()
