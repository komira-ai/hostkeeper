# =============================================================================
# negotiated.mojo -- the link that speaks gRPC to a coordinator that says it serves it, and JSON to any other.
# =============================================================================
#
# The port of crates/hostkeeper-link/src/negotiated.rs. The daemon announces `grpc-v1` in every heartbeat, on either route.
# The first heartbeat goes over JSON, because nothing is known of the coordinator yet. A reply that advertises `grpc-v1` makes
# the next heartbeats go over gRPC; a gRPC heartbeat that fails with a transport error is sent again, at once, over JSON (a
# gRPC route that is down must not silence the host); a transport error of the JSON route, and a reply that does not advertise
# `grpc-v1`, make the next heartbeat go over JSON. Any other error changes nothing.
#
# Deviations from the Rust: the flag is a handle shared by the copies of the link (an `ArcPointer` under komira's spin lock).
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_link.beat import Heartbeat
from hostkeeper_link.order import Reply
from hostkeeper_link.port_traits import CoordinatorLink
from hostkeeper_link.ports import ClientIdentity, LinkError
from hostkeeper_link.words import Feature


struct _Flag(Movable):
    var lock: SpinMutex
    var use_grpc: Bool

    def __init__(out self):
        self.lock = SpinMutex()
        self.use_grpc = False


struct NegotiatedLink[J: CoordinatorLink & Copyable, R: CoordinatorLink & Copyable](CoordinatorLink, Copyable, Movable):
    """The link that takes the route the coordinator's last reply advertised."""

    var _json: Self.J
    var _grpc: Self.R
    var _flag: ArcPointer[_Flag]

    def __init__(out self, var json: Self.J, var grpc: Self.R):
        self._json = json^
        self._grpc = grpc^
        self._flag = ArcPointer[_Flag](_Flag())

    def uses_grpc(self) -> Bool:
        """Whether the next heartbeat goes over gRPC."""
        self._flag[].lock.lock()
        var out = self._flag[].use_grpc
        self._flag[].lock.unlock()
        return out

    def _store(self, value: Bool):
        self._flag[].lock.lock()
        self._flag[].use_grpc = value
        self._flag[].lock.unlock()

    def heartbeat(mut self, identity: ClientIdentity, beat: Heartbeat) raises LinkError -> Reply:
        var reply = Optional[Reply]()
        var failure = Optional[LinkError]()
        try:
            if self.uses_grpc():
                try:
                    reply = Optional[Reply](self._grpc.heartbeat(identity, beat))
                except e:
                    if not e.is_transport():
                        raise e^
                    reply = Optional[Reply](self._json.heartbeat(identity, beat))
            else:
                reply = Optional[Reply](self._json.heartbeat(identity, beat))
        except e:
            failure = Optional[LinkError](e^)
        if failure:
            if failure.value().is_transport():
                self._store(False)
            raise failure.take()
        var features = reply.value().features.copy()
        var advertised = False
        for i in range(len(features)):
            if features[i] == Feature.GRPC_V1:
                advertised = True
        self._store(advertised)
        return reply.take()
