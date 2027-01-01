# =============================================================================
# operator_ssh.mojo -- `Ssh` of `hostkeeper.operator.v1` as the operator API answers it.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/grpc/operator_ssh.rs: `SignUserCert`, `Revoke`, `HostKeys` and `PinHostKeys` are answered
# over the signing and the tunnels the `Api` holds (`api.ssh`, `api.tunnels`) by the handlers of hostkeeper_coordinator_ssh, with the
# caller the router admitted, and a refusal is the status `refusals.mojo` makes of its value in `SshRefusal`. The adapter has no rule of its
# own. A coordinator that holds no SSH user CA answers what `SshRefusal` says of one that cannot: `not_configured`, FAILED_PRECONDITION.
#
# `Tunnel`, the stream, is not a method of the gateway's table and not a unary call: `ssh_tunnel_open_call` is its first half, the function
# fed the client's first frame that answers the id of the tunnel or the status of its refusal before any frame is answered; the client's
# further frames are offered to the tunnel (`Tunnels.offer_frame`), its answers taken from it (`Tunnels.take`) and the relay is stepped by
# `ssh_tick` (ssh_tick.mojo). The h2 serve that carries the frames is step H14's, so `Ssh/Tunnel` on the gRPC listener stays `UNIMPLEMENTED`
# (it is in no method table of this package).
#
# Differences from the Rust: the adapter takes the `Caller` that `operator_admit` made of the credential where the Rust reads tonic's request
# extensions; bytes that are no message are `invalid_request` (operator_support); the handlers that write to the book run as plain calls (the
# Rust runs them on a blocking thread); the connection of a held `Tunnel` (`ConnectionWaits::hold`) is the listener's hand-over, not this
# adapter's.
# =============================================================================

from hostkeeper_proto.ssh import (
    HostKeysRequest,
    PinHostKeysRequest,
    RevokeRequest,
    SignUserCertRequest,
    SshRefusal,
    TunnelFrame,
)

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_ssh.ssh_access import ssh_host_keys, ssh_pin_host_keys, ssh_tunnel_open
from hostkeeper_coordinator_ssh.ssh_sign import SshRefused, ssh_revoke, ssh_sign_user_cert
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer, GrpcStatus
from hostkeeper_coordinator_api.operator_support import answered, judge_caller, read_message, refused, unimplemented
from hostkeeper_coordinator_api.refusals import SVC_SSH, refusal_status


def ssh_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Ssh.<method>` of the encoded request `message` as `caller`: the response the handler answers, or the status of its refusal. A
    method that is none of the four unary ones is UNIMPLEMENTED with no message. The caller is judged before the bytes are read."""
    if method != "SignUserCert" and method != "HostKeys" and method != "PinHostKeys" and method != "Revoke":
        return unimplemented()
    var denied = judge_caller(SVC_SSH, caller)
    if denied:
        return denied.take()
    try:
        if method == "SignUserCert":
            var request = read_message[SignUserCertRequest](message)
            if not request:
                return refused(SVC_SSH, SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
            return answered(ssh_sign_user_cert(api.ssh, caller, request.take(), api.enrolled))
        if method == "Revoke":
            var request = read_message[RevokeRequest](message)
            if not request:
                return refused(SVC_SSH, SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
            return answered(ssh_revoke(api.ssh, caller, request.take()))
        if method == "HostKeys":
            var request = read_message[HostKeysRequest](message)
            if not request:
                return refused(SVC_SSH, SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
            return answered(ssh_host_keys(api.ssh, api.tunnels, caller, request.take(), api.enrolled))
        var request = read_message[PinHostKeysRequest](message)
        if not request:
            return refused(SVC_SSH, SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
        return answered(ssh_pin_host_keys(api.ssh, api.tunnels, caller, request.take(), api.enrolled))
    except why:
        return refused(SVC_SSH, why.number)


struct TunnelOpened(Movable):
    """What the first frame of `Ssh.Tunnel` came to: the id of the tunnel now running, or the status that refused it."""

    var id: Optional[UInt64]
    var status: Optional[GrpcStatus]

    def __init__(out self, var id: Optional[UInt64], var status: Optional[GrpcStatus]):
        self.id = id^
        self.status = status^

    def opened(self) -> Bool:
        return Bool(self.id)


def ssh_tunnel_open_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, first: Optional[TunnelFrame]) -> TunnelOpened:
    """`Ssh.Tunnel`'s first half: opens the tunnel the client's first frame (`first`: none for a stream that failed or ended before one)
    asks for, under the credential of the caller's bearer, at the coordinator's monotonic seconds (`now` of `Api`, the clock the tunnels count in). A refused tunnel is the status of its refusal before
    any frame is answered; an opened one is its id, and its first answer, `opened{login_user}`, is waiting (`Tunnels.take`)."""
    var denied = judge_caller(SVC_SSH, caller)
    if denied:
        return TunnelOpened(Optional[UInt64](), Optional[GrpcStatus](denied.take().status.copy()))
    try:
        var id = ssh_tunnel_open(api.ssh, api.tunnels, caller, first, api.enrolled, api.now())
        return TunnelOpened(Optional[UInt64](id), Optional[GrpcStatus]())
    except why:
        return TunnelOpened(Optional[UInt64](), Optional[GrpcStatus](refusal_status(SVC_SSH, why.number)))
