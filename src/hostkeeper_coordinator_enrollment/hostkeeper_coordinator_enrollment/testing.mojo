# =============================================================================
# testing.mojo -- what the coordinator's enrollment tests share: an enrollment over a store and a fixture CA with a clock the
# test sets, the requests of a host, and a host enrolled in one call.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/tests/support.rs, as far as the Rust support needs no coordinator,
# no scratch directory and no files: the `Rig` is an `Enrollment` over the store's records `R` (`MemoryRecords` for most
# tests, `PgRecords` for the golden test), the CA fixture the Rust crate checked in, a `SettableClock`, a `MemoryOps` the
# audit goes to, and a `FixedRandom`. It ships in the library, as `hostkeeper_oidc.testing` does, so the tests of every
# package that builds on this one can use it; nothing else in the package imports it. The tests of the host (keys, CSRs,
# poll signatures) are `hostkeeper_enrollment.testing`'s.
# =============================================================================

from hostkeeper_coordinator_enrollment.approve import ApproveInput
from hostkeeper_coordinator_enrollment.enrollment import Enrollment
from hostkeeper_coordinator_enrollment.ops import MemoryOps
from hostkeeper_coordinator_enrollment.random import FixedRandom
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.store_approve import approve as store_approve
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.testing import HostKey, NOW, SettableClock, decision, fixture_ca
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_proto.agent import Claims, EnrollRequest, PollRequest, PollState

comptime SERVER_NAME = "coordinator.example"
"""The DNS name of the coordinator's server certificate in the tests."""

comptime SERIAL = "C02XK1ABJG5J"
"""The serial number of the Mac of the tests."""

comptime LONG_BEFORE: UInt64 = 1_000_000_000
"""A time long before `NOW`, in unix seconds."""

comptime PLATFORM_UUID = "4C4C4544-0042-5A10-8048-B7C04F4E3332"
"""The platform UUID the Mac of the tests claims."""


struct Rig[R: Records](Movable):
    """An enrollment over the records `R`, its CA made by the fixture and its clock, ops port and random source its own."""

    var enrollment: Enrollment[Self.R, SettableClock, MemoryOps, FixedRandom]
    """The enrollment under test."""
    var clock: SettableClock
    """The enrollment's clock (a copy: setting it sets the enrollment's)."""
    var ops: MemoryOps
    """The ops port the enrollment audits through (a copy: it holds what the enrollment wrote)."""

    def __init__(
        out self,
        var enrollment: Enrollment[Self.R, SettableClock, MemoryOps, FixedRandom],
        var clock: SettableClock,
        var ops: MemoryOps,
    ):
        self.enrollment = enrollment^
        self.clock = clock^
        self.ops = ops^

    @staticmethod
    def memory(now: UInt64 = NOW) raises -> Rig[MemoryRecords]:
        """A rig over a store kept in memory, its clock at `now`."""
        return Rig[MemoryRecords].over(MemoryRecords(), now)

    @staticmethod
    def over(records: Self.R, now: UInt64) raises -> Self:
        """A rig over the store whose records are `records` (a handle: copies of it share the records), its clock at `now`."""
        var clock = SettableClock(now)
        var ops = MemoryOps()
        var enrollment = Enrollment[Self.R, SettableClock, MemoryOps, FixedRandom](
            EnrollmentStore[Self.R](records.copy()),
            fixture_ca(clock),
            clock.copy(),
            ops.copy(),
            FixedRandom(),
        )
        return Self(enrollment^, clock^, ops^)

    def enrollment_copy(self) raises -> Enrollment[Self.R, SettableClock, MemoryOps, FixedRandom]:
        """An enrollment over a copy of this rig's store, its CA made again by the fixture, its clock and ops port the rig's own
        (they share time and records), and its request TTL the rig's; what the rig keeps only in memory (poll nonces) is not carried."""
        var made = Enrollment[Self.R, SettableClock, MemoryOps, FixedRandom](
            self.enrollment.store.copy(),
            fixture_ca(self.clock),
            self.clock.copy(),
            self.ops.copy(),
            FixedRandom(),
        )
        made.request_ttl_secs = self.enrollment.request_ttl_secs
        return made^

    def with_request_ttl(var self, secs: UInt64) -> Self:
        """The same rig, whose enrollment expires a request no operator approved within `secs` seconds."""
        self.enrollment.request_ttl_secs = secs
        return self^

    def with_max_pending(var self, n: Int) -> Self:
        """The same rig, whose enrollment lets at most `n` requests wait for an operator."""
        self.enrollment.store.max_pending = n
        return self^


def enroll_request(key: HostKey, machine_id: String) raises -> EnrollRequest:
    """The `Enroll` of `key` from machine `machine_id`."""
    return EnrollRequest(
        key.pending_csr(),
        Optional[Claims](Claims(machine_id, String(), String(), List[String](), String(), String(), String())),
        String("hostkeeper-image-1"),
        String(),
        List[UInt8](),
        List[String](),
    )


def mac_request(key: HostKey, machine_id: String, serial: String, nonce: Span[UInt8, _]) raises -> EnrollRequest:
    """The `Enroll` of a Mac's `key` from machine `machine_id`, claiming `serial` and presenting `nonce`."""
    var request = enroll_request(key, machine_id)
    request.claims = Optional[Claims](
        Claims(machine_id, String(), String(), List[String](), serial, String(PLATFORM_UUID), String())
    )
    request.mac_nonce = List[UInt8](capacity=len(nonce))
    for i in range(len(nonce)):
        request.mac_nonce.append(nonce[i])
    return request^


def approval(key: HostKey, host: String) raises -> ApproveInput:
    """The operator's approval of `key`'s request as `host`, a storage host running `kbf`, by `operator`."""
    var services = List[String]()
    services.append("kbf")
    return ApproveInput(
        key.key_hash().to_hex(),
        key.key_hash().to_hex(),
        host,
        String("storage"),
        services^,
        False,
        String("new rack"),
        String(),
        String("operator"),
    )


def signed_poll(key: HostKey, id: KeyHash, nonce: Span[UInt8, _]) raises -> PollRequest:
    """A `Poll` of the request `id` over `nonce`, signed by `key`."""
    var given = List[UInt8](capacity=len(nonce))
    for i in range(len(nonce)):
        given.append(nonce[i])
    var signature = key.sign_poll(id, nonce)
    return PollRequest(id.to_hex(), given^, signature^)


def enrolled[
    R: Records
](mut rig: Rig[R], key: HostKey, machine_id: String, host: String) raises -> List[UInt8]:
    """`key` enrolled from machine `machine_id`, approved as `host` (role `web`, no service) and its certificate taken by a
    poll: the certificate, DER."""
    _ = rig.enrollment.enroll(enroll_request(key, machine_id))
    _ = store_approve(
        rig.enrollment.store, key.key_hash(), key.key_hash(), decision(host, False), rig.clock.now_unix()
    )
    var id = key.key_hash()
    var challenge = rig.enrollment.poll(PollRequest(id.to_hex(), List[UInt8](), List[UInt8]()))
    var issued = rig.enrollment.poll(signed_poll(key, id, Span(challenge.nonce)))
    if issued.state.number() != PollState.POLL_STATE_ISSUED:
        raise Error("the request was not issued")
    return issued.certificate_der.copy()


@fieldwise_init
struct AuditedLine(Copyable, Equatable, Movable, Writable):
    """An audit entry as the tests compare it: who, what, which host, and the reason."""

    var by: String
    var action: String
    var node: Optional[String]
    var reason: Optional[String]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.by == other.by
            and self.action == other.action
            and _same(self.node, other.node)
            and _same(self.reason, other.reason)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.by, " ", self.action, " ", self.node.or_else("-"), " ", self.reason.or_else("-"))


def _same(a: Optional[String], b: Optional[String]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


def audited(by: String, action: String, node: Optional[String], reason: String) -> AuditedLine:
    """An audit line by `by` of `action` about `node`, with `reason`."""
    return AuditedLine(by.copy(), action.copy(), node.copy(), Optional[String](reason.copy()))


def audit_of[R: Records](rig: Rig[R]) -> List[AuditedLine]:
    """Every entry the enrollment audited, oldest first, without its number."""
    var out = List[AuditedLine]()
    var entries = rig.ops.entries()
    for i in range(len(entries)):
        out.append(
            AuditedLine(
                entries[i].by.copy(), entries[i].action.copy(), entries[i].node_id.copy(), entries[i].reason.copy()
            )
        )
    return out^
