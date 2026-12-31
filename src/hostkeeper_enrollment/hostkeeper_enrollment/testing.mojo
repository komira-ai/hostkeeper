# =============================================================================
# testing.mojo -- what the tests of the enrollment store (and of the packages over it) share.
# =============================================================================
#
# Shipped with the library, tiny and secret-free (the way `hostkeeper_oidc.testing` is): the port of `tests/support/mod.rs` of
# crates/hostkeeper-enrollment, and the few helpers the store's tests of this port use beyond it.
#
# - `NOW`: the time every test starts at, in unix seconds. `SettableClock`: a clock a test sets; a copy shares its time, so a test
#   keeps one while the CA holds the other.
# - `fixture_ca`: the CA the Rust crate wrote (`tests/fixtures/ca`, read from `fixtures/ca/` in the test's directory), over a clock.
# - `HostKey`: a host's P-256 key, as a daemon generates it, with its CSR, its key hash and its signatures (the poll's too).
# - `host_id`, `claims`, `new_request`, `renewal_request`, `mac_request` and `decision`: values of the store's types.
# - `approve_with`: a recorded approval with the approver, the reason and the time given one by one.
# - `forget_request`, `forget_issued` and `forget_host`: a record removed from the fake, as no writer of the store does.
# - `MemoryFactory`, `FlawedFactory[D]` and `FailingFactory`: what `run_all` is given to hold the fake, the fake with a defect, and
#   the fake whose one numbered operation fails, to the suite.
#
# Differences from the Rust support module:
# - rcgen and ring are komira's `crypto`: a key is held as its PKCS#8 DER (so a `HostKey` is copyable), a request is `csr_build`, a
#   signature is `ecdsa_p256_sign_deterministic` over the key's 32-byte scalar (read out of the PKCS#8; encoding only, no crypto is
#   written here), wrapped as the DER `SEQUENCE { INTEGER r, INTEGER s }` a poll carries. A signature is deterministic (RFC 6979).
# - There is no scratch directory, no `TestCa::new` (the CA is the Rust crate's fixture) and no log capture (komira `log` has none
#   at the pinned commit).
# - `host_id` panics (aborts) on a text outside the grammar, as the Rust `expect` does.
# =============================================================================

from std.memory import ArcPointer
from std.os import abort

from crypto.cert import P256PrivateKey, csr_build
from crypto.ecdsa_p256 import ecdsa_p256_sign_deterministic

from hostkeeper_enrollment.conformance import Subject, SubjectFactory
from hostkeeper_enrollment.conformance_flawed import Defect, FlawedSubject, Nth
from hostkeeper_enrollment.issue import Ca
from hostkeeper_enrollment.key import CaFiles
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import HostId, KeyHash, Role, ServiceName
from hostkeeper_enrollment.record_key import MacNonceHash, RecordKey
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.store_approve import ApprovalRecord, ApprovedHost, Decision, approve_recorded
from hostkeeper_enrollment.store_core import EnrollmentStore, NewRequest
from hostkeeper_enrollment.store_errors import ApproveError, StoreError
from hostkeeper_enrollment.validity import UnixClock
from hostkeeper_enrollment_store.store import Claims

comptime NOW: UInt64 = 1_800_000_000
"""The time every test starts at, in unix seconds."""

comptime _POLL_DOMAIN = "hostkeeper-enroll-poll-v1"
"""The domain that starts every poll message (`poll_message` of the store, written out again so that a test signs what the
documentation says and nothing else)."""


# =============================================================================
# The clock and the CA.
# =============================================================================


struct _Time(Movable):
    var now: UInt64

    def __init__(out self, now: UInt64):
        self.now = now


struct SettableClock(UnixClock, Copyable, Movable):
    """A clock a test sets. A copy shares its time."""

    var cell: ArcPointer[_Time]

    def __init__(out self, now: UInt64):
        """A clock that reads `now`."""
        self.cell = ArcPointer[_Time](_Time(now))

    def set(self, now: UInt64):
        """Makes the clock (and every copy of it) read `now`."""
        self.cell[].now = now

    def now_unix(self) -> UInt64:
        """The time the clock was last set to."""
        return self.cell[].now


def _read(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def fixture_ca(clock: SettableClock) raises -> Ca[SettableClock]:
    """The CA of the Rust crate's fixture (`fixtures/ca/ca.key` and `ca.cert` in the test's directory), signing at `clock`."""
    return Ca[SettableClock].load(
        CaFiles(String("fixtures/ca/ca.key"), String("fixtures/ca/ca.cert")),
        _read("fixtures/ca/ca.key"),
        _read("fixtures/ca/ca.cert"),
        clock.copy(),
    )


# =============================================================================
# A host's key.
# =============================================================================


def _der_integer(scalar: List[UInt8], at: Int) -> List[UInt8]:
    """The DER INTEGER of the 32 big-endian bytes of `scalar` from `at`: leading zeros dropped, a zero byte put in front of a
    high bit."""
    var first = at
    while first < at + 31 and scalar[first] == 0:
        first += 1
    var body = List[UInt8]()
    if scalar[first] >= 0x80:
        body.append(0)
    for i in range(first, at + 32):
        body.append(scalar[i])
    var out = List[UInt8]()
    out.append(0x02)
    out.append(UInt8(len(body)))
    out.extend(body^)
    return out^


struct HostKey(Copyable, Movable):
    """A host's P-256 key, as a daemon generates it. Held as its PKCS#8 DER, so a copy is the same key."""

    var pkcs8: List[UInt8]

    def __init__(out self, *, var _pkcs8: List[UInt8]):
        self.pkcs8 = _pkcs8^

    @staticmethod
    def new() raises -> Self:
        """A new key."""
        return Self(_pkcs8=P256PrivateKey.generate().pkcs8_der())

    @staticmethod
    def from_pkcs8(der: Span[UInt8, _]) raises -> Self:
        """The key of the PKCS#8 DER `der` (a fixture's)."""
        return Self(_pkcs8=P256PrivateKey.from_pkcs8_der(der).pkcs8_der())

    def _private(self) raises -> P256PrivateKey:
        return P256PrivateKey.from_pkcs8_der(Span(self.pkcs8))

    def csr(self, common_name: String) raises -> List[UInt8]:
        """A CSR of this key with the subject `CN=<common_name>`."""
        return csr_build(self._private(), common_name)

    def pending_csr(self) raises -> List[UInt8]:
        """A CSR of this key with the subject `CN=host:pending`, which a daemon sends before it has a host id."""
        return self.csr("host:pending")

    def spki(self) raises -> List[UInt8]:
        """The DER SubjectPublicKeyInfo of the key."""
        return self._private().public_key_der()

    def key_hash(self) raises -> KeyHash:
        """The SHA-256 of its SubjectPublicKeyInfo."""
        var spki = self.spki()
        return KeyHash.of_spki(Span(spki))

    def sign(self, message: Span[UInt8, _]) raises -> List[UInt8]:
        """An ECDSA P-256 / SHA-256 signature (ASN.1 DER) of `message`. The scalar is read out of the PKCS#8 (it follows
        `02 01 01 04 20`) and signed by komira; this function only frames the 32-byte scalar and the answer."""
        var at = -1
        for i in range(len(self.pkcs8) - 5):
            if (
                self.pkcs8[i] == 0x02
                and self.pkcs8[i + 1] == 0x01
                and self.pkcs8[i + 2] == 0x01
                and self.pkcs8[i + 3] == 0x04
                and self.pkcs8[i + 4] == 0x20
            ):
                at = i + 5
                break
        if at < 0:
            raise Error("the key's PKCS#8 holds no P-256 scalar")
        var scalar = List[UInt8]()
        for i in range(32):
            scalar.append(self.pkcs8[at + i])
        var rs = ecdsa_p256_sign_deterministic(Span(scalar), message)
        var pair = List[UInt8]()
        for i in range(64):
            pair.append(rs[i])
        var body = _der_integer(pair, 0)
        body.extend(_der_integer(pair, 32))
        var out = List[UInt8]()
        out.append(0x30)
        out.append(UInt8(len(body)))
        out.extend(body^)
        return out^

    def sign_poll(self, id: KeyHash, nonce: Span[UInt8, _]) raises -> List[UInt8]:
        """The signature of a poll for request `id` with `nonce`: over the domain, a 0x00 byte, the id as 64 lower-case hex
        characters, a 0x00 byte and the nonce."""
        var message = List[UInt8]()
        for b in String(_POLL_DOMAIN).as_bytes():
            message.append(b)
        message.append(0)
        for b in id.to_hex().as_bytes():
            message.append(b)
        message.append(0)
        for i in range(len(nonce)):
            message.append(nonce[i])
        return self.sign(Span(message))


# =============================================================================
# Values of the store's types.
# =============================================================================


def host_id(text: String) -> HostId:
    """`text` as a host id; aborts on one outside the grammar (a test's own mistake)."""
    try:
        return HostId.parse(text)
    except e:
        abort(String("a host id of a test: ") + String(e))


def claims(machine_id: String) -> Claims:
    """Claims with `machine_id` and nothing else."""
    return Claims(
        machine_id=machine_id.copy(),
        dmi_serial=String(),
        dmi_product_uuid=String(),
        addresses=List[String](),
        mac_serial=String(),
        mac_platform_uuid=String(),
        bmc_mac=String(),
    )


def new_request(key: HostKey, machine_id: String) raises -> NewRequest:
    """A first enrollment of `key` from machine `machine_id` (image `hostkeeper-image-1`)."""
    return NewRequest(
        csr_der=key.pending_csr(),
        claims=claims(machine_id),
        image=String("hostkeeper-image-1"),
        renewal_of=Optional[HostId](),
        mac_nonce_presented=False,
    )


def renewal_request(key: HostKey, machine_id: String, host: String) raises -> NewRequest:
    """A renewal of `host` by `key` from machine `machine_id`."""
    var out = new_request(key, machine_id)
    out.renewal_of = Optional[HostId](host_id(host))
    return out^


def mac_request(key: HostKey, machine_id: String, serial: String) raises -> NewRequest:
    """A first enrollment of a Mac: `new_request` claiming the Mac serial `serial` and presenting a Mac nonce."""
    var out = new_request(key, machine_id)
    out.claims.mac_serial = serial.copy()
    out.mac_nonce_presented = True
    return out^


def decision(host: String, replace: Bool) -> Decision:
    """The decision to approve as `host` with the role `web` and the service `api`, in no host group."""
    var role = Role(_checked=String("web"))
    var services = List[ServiceName]()
    services.append(ServiceName(_checked=String("api")))
    return Decision(
        host_id=host_id(host),
        role=role^,
        services=services^,
        replace=replace,
        host_group=Optional[String](),
    )


def approve_with[
    R: Records
](
    mut store: EnrollmentStore[R],
    id: KeyHash,
    key: KeyHash,
    decided: Decision,
    approver: String,
    reason: String,
    at: UInt64,
    nonce: Optional[MacNonceHash],
    since: Optional[UInt64],
) raises ApproveError -> ApprovedHost:
    """`approve_recorded` of request `id` by `key`, recorded by `approver` for `reason` at `at`, consuming `nonce` (checked at
    `at`) when there is one; `since` is when the Mac's current enrollment began."""
    var record = ApprovalRecord(approver.copy(), at, reason.copy(), nonce.copy(), since.copy())
    return approve_recorded(store, id, key, decided, record^)


# =============================================================================
# The fake, edited.
# =============================================================================


def forget_request(records: MemoryRecords, id: KeyHash) raises:
    """Removes the request record `id` from the fake."""
    records.forget(RecordKey.request(id))


def forget_issued(records: MemoryRecords, id: KeyHash) raises:
    """Removes the certificate record of request `id` from the fake."""
    records.forget(RecordKey.issued(id))


def forget_host(records: MemoryRecords, host: HostId) raises:
    """Removes the host record `host` from the fake."""
    records.forget(RecordKey.host_key(host))


# =============================================================================
# The suite's subjects.
# =============================================================================


struct MemorySubject(Subject):
    """The fake as the conformance suite's subject: every open is the same records."""

    comptime R = MemoryRecords

    var records: MemoryRecords

    def __init__(out self):
        self.records = MemoryRecords()

    def open(self) raises StoreError -> MemoryRecords:
        return self.records.copy()

    def fail_next_commit(self) raises StoreError:
        self.records.fail_at(self.records.count() + 1)


struct MemoryFactory(SubjectFactory, Copyable, Movable):
    """Makes a fake of its own for each clause."""

    comptime Made = MemorySubject

    def __init__(out self):
        pass

    def fresh(self) raises StoreError -> MemorySubject:
        return MemorySubject()


struct FlawedFactory[D: Defect](SubjectFactory, Copyable, Movable):
    """Makes a fake with the defect `D` of its own for each clause."""

    comptime Made = FlawedSubject[Self.D]

    def __init__(out self):
        pass

    def fresh(self) raises StoreError -> FlawedSubject[Self.D]:
        return FlawedSubject[Self.D]()


struct FailingFactory(SubjectFactory, Copyable, Movable):
    """Makes a fake of its own for each clause, whose operation numbered `fail_at` (counted from 1: the records' own, the
    subject's `open` and its `fail_next_commit`) fails; 0 makes no subject at all."""

    comptime Made = FlawedSubject[Nth]

    var fail_at: Int

    def __init__(out self, fail_at: Int):
        self.fail_at = fail_at

    def fresh(self) raises StoreError -> FlawedSubject[Nth]:
        if self.fail_at == 0:
            raise StoreError.io(String("memory"), String("no subject"))
        var subject = FlawedSubject[Nth]()
        subject.cell[].shared[].fail_at = self.fail_at
        return subject^
