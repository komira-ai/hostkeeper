# =============================================================================
# identity.mojo -- who a client certificate names, and whether that host is admitted.
# =============================================================================
#
# The port of `Enrollment::identity_of`, `Enrollment::admission` and the `Admission` enum of
# crates/hostkeeper-coordinator/src/enrollment/mod.rs, which the heartbeat path asks (design 6.1). `identity_of` answers one
# `Admission` for a client certificate: `ADMITTED` with the identity the certificate names, `DENIED` (the host is denied,
# or its deny row cannot be read: refused before its body is read), or `UNKNOWN` for a certificate that is no host's.
#
# Differences from the Rust:
#   * One answer for the two questions the Rust asks in turn (`identity_of`, then `admission` of the host it names), in the
#     order the Rust asks them: the host's approval is read first (one read), then its deny row (one read, and the
#     retiring mark with it). `retiring` is true for a denied host whose update may still be in flight (the Rust
#     `Admission::Retiring`): its heartbeat is read for its final report, then refused `denied`.
#   * `UNKNOWN` is also the answer for a host the store cannot read (logged), as the Rust's `None`: a certificate that cannot
#     be judged names nobody and is never admitted. `identity` is set for `ADMITTED` and for `DENIED` when the certificate
#     names a known host, which the final report of a retiring host needs.
#   * The host id conversions live in host_names.mojo.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_coordinator_enrollment.enrollment import Enrollment
from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.host_names import store_host, to_wire_host
from hostkeeper_coordinator_enrollment.ops import EnrollmentOps
from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_enrollment.names import HostId, Role
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.validity import UnixClock
from hostkeeper_wire.identity import Identity
from hostkeeper_wire.names import HostId as WireHostId, RoleName

comptime _MODULE = "hostkeeper_coordinator_enrollment.identity"


struct Admission(Copyable, Movable):
    """What the heartbeat path does with a caller."""

    comptime ADMITTED: UInt8 = 0
    """Not denied: the heartbeat is read and answered."""
    comptime DENIED: UInt8 = 1
    """Denied (retiring or final), or the deny row cannot be read: refused `denied`; read for its final report first when
    `retiring`."""
    comptime UNKNOWN: UInt8 = 2
    """The certificate names no host this coordinator approved."""

    var kind: UInt8
    var identity: Optional[Identity]
    """Who the certificate names, when it names a host the store approved for its key."""
    var retiring: Bool
    """For `DENIED`: the host is denied while an update may still be in flight."""

    def __init__(out self, kind: UInt8, var identity: Optional[Identity], retiring: Bool):
        self.kind = kind
        self.identity = identity^
        self.retiring = retiring

    @staticmethod
    def unknown() -> Self:
        """The answer for a certificate that names nobody."""
        return Self(Self.UNKNOWN, Optional[Identity](), False)


def admission_of[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](mut enrollment: Enrollment[R, C, O, G], host: HostId) -> Admission:
    """Whether the heartbeat of `host` is answered (`ADMITTED`), read for its final report then refused (`DENIED`,
    `retiring`), or refused (`DENIED`): a denied host is refused at once, and a deny row that cannot be read refuses
    (logged), except for a host read as not denied, which is admitted whatever its retiring mark reads (the Rust's first
    arm `(Ok(false), _)`). The identity is not set."""
    # Both reads are made, then judged in the Rust's arm order: a host that is not denied is admitted whatever its retiring
    # mark reads; otherwise a read that failed refuses.
    var denied = False
    var denied_read = True
    var retiring = False
    var retiring_read = True
    var why = String()
    try:
        denied = enrollment.store.is_denied(host)
    except e:
        denied_read = False
        why = String(e)
    try:
        retiring = enrollment.store.is_retiring(host)
    except e:
        retiring_read = False
        if denied_read:
            why = String(e)
    if denied_read and not denied:
        return Admission(Admission.ADMITTED, Optional[Identity](), False)
    if denied_read and retiring_read:
        return Admission(Admission.DENIED, Optional[Identity](), retiring)
    error["cannot read a deny row: refused", _MODULE](Field("why", ArgStr(why)), Field("host_id", ArgStr(host.as_str())))
    return Admission(Admission.DENIED, Optional[Identity](), False)


def admission[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](mut enrollment: Enrollment[R, C, O, G], host: WireHostId) -> Admission:
    """`admission_of` for a host as the heartbeat route spells it; a host the store would not read is admitted (the Rust
    `map_or(Admitted, ...)`: it is no host of this store)."""
    var id = store_host(host)
    if not id:
        return Admission(Admission.ADMITTED, Optional[Identity](), False)
    return admission_of(enrollment, id.value())


def identity_of[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](mut enrollment: Enrollment[R, C, O, G], der: Span[UInt8, _]) raises RpcError -> Admission:
    """Who a client certificate this CA issued names: the host of its subject `host:<id>`, with the role the host was
    approved for, and whether that host is admitted. `UNKNOWN` for a certificate the CA did not sign as a host's, a host the
    store holds no approval of, a certificate of a key the host id is no longer approved for (an approval with `replace` gave
    it to another key), a role the heartbeat's grammar does not read, or a host row that cannot be read (logged)."""
    var certificate = enrollment.ca.bundle().host_certificate(der)
    if not certificate:
        return Admission.unknown()
    var host = certificate.value().host_id.copy()
    var role: Optional[Role]
    try:
        role = enrollment.store.host_role_for(host, certificate.value().key.key_hash())
    except e:
        error["cannot read an enrolled host", _MODULE](
            Field("why", ArgStr(String(e))), Field("host_id", ArgStr(host.as_str()))
        )
        return Admission.unknown()
    if not role:
        return Admission.unknown()
    var wire_host = to_wire_host(host)
    var wire_role: RoleName
    try:
        wire_role = RoleName.parse(role.value().as_str())
    except:
        return Admission.unknown()
    var named = Identity(wire_host^, wire_role^)
    var held = admission_of(enrollment, host)
    return Admission(held.kind, Optional[Identity](named^), held.retiring)
