# =============================================================================
# rpc.mojo -- what `Enroll`, `Poll` and `Renew` of `hostkeeper.agent.v1.Coordinator` are made of, apart from the store.
# =============================================================================
#
# The port of the parts of crates/hostkeeper-coordinator/src/enrollment/rpc.rs that need no `Enrollment`: `Method` (the
# three methods and their gRPC paths), `MAX_MESSAGE_BYTES`, `Enrolled`, the decoding of a request message and the answers
# a request's state is told as. The handlers themselves (`Enrollment.enroll`, `poll`, `renew` and `call`) are methods of
# `Enrollment` and live with it in enrollment.mojo, which re-exports `Method` and `MAX_MESSAGE_BYTES`.
#
# - `Enroll` and `Poll` need no client certificate: the host has none yet. The caller is authenticated by the key it
#   proves: the CSR's self-signature, then the signed nonce.
# - `Renew` needs the host's client certificate, one this CA issued: the host is the one it names, and the new
#   certificate is for the key it certifies.
#
# Differences from the Rust:
#   * `call` takes the body already read and the peer's client certificate as an optional DER (PLAN S7): reading the body
#     with its byte limit and its patience is the listener's (step H11). Its limit is the same `MAX_MESSAGE_BYTES`, and a
#     body over it is `malformed`.
#   * `Method` is a struct over a `kind` constant (Mojo has no enum with a `Copy` and `Eq` derive); `ALL` is `all_methods`.
# =============================================================================

from proto_codec import Serializable, decode_proto

from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_proto.agent import EnrollResponse

comptime MAX_MESSAGE_BYTES = 8192
"""The most bytes of one request message read: a CSR is at most 4096 bytes, and the rest of an `Enroll` (the claims, the
image, a host id) fits in as many again."""


struct Method(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A method of `hostkeeper.agent.v1.Coordinator` that `Enrollment.call` answers."""

    comptime ENROLL: UInt8 = 0
    """Ask for a certificate."""
    comptime POLL: UInt8 = 1
    """Ask whether a request was approved, and take its certificate."""
    comptime RENEW: UInt8 = 2
    """A new certificate for the key the host holds."""

    var kind: UInt8

    def __init__(out self, kind: UInt8):
        self.kind = kind

    def path(self) -> String:
        """The method's gRPC path."""
        if self.kind == Self.ENROLL:
            return String("/hostkeeper.agent.v1.Coordinator/Enroll")
        if self.kind == Self.POLL:
            return String("/hostkeeper.agent.v1.Coordinator/Poll")
        return String("/hostkeeper.agent.v1.Coordinator/Renew")

    def needs_certificate(self) -> Bool:
        """Whether a caller must present a client certificate: `Renew` only."""
        return self.kind == Self.RENEW

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.path())


def all_methods() -> List[Method]:
    """Every method, in the proto's order."""
    var out = List[Method]()
    out.append(Method(Method.ENROLL))
    out.append(Method(Method.POLL))
    out.append(Method(Method.RENEW))
    return out^


struct Enrolled(Copyable, Movable):
    """What an `Enroll` did (`Enrollment.enrolled`)."""

    var response: EnrollResponse
    """The answer to the host."""
    var request_id: KeyHash
    """The request's id: the SHA-256 of the CSR's key."""

    def __init__(out self, var response: EnrollResponse, var request_id: KeyHash):
        self.response = response^
        self.request_id = request_id^


def decode_message[M: Serializable](bytes: Span[UInt8, _]) raises RpcError -> M:
    """`bytes` as the message `M`; `RpcError.malformed()` when they are not one."""
    var copy = List[UInt8](capacity=len(bytes))
    for i in range(len(bytes)):
        copy.append(bytes[i])
    try:
        return decode_proto[M](copy^)
    except:
        raise RpcError.malformed()
