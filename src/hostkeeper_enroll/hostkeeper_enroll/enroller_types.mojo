# =============================================================================
# enroller_types.mojo -- what the enroller is configured with, reaches, and
# says: its settings, its ports, the outcome of a step, the host's enrollment,
# and why a step failed.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/enroller.rs, lines 70 to 212. A Rust
# enum with data is a struct with a `kind` (one of its comptime constants), the
# fields its kinds use and one static constructor per kind; `write_to` writes
# the text the Rust `Display` gives. The ports are type parameters, as the
# other packages of this repository take theirs, and `Ports` bundles the seven
# of an `Enroller`.
#
# `StepResult` is the Rust `Result<Outcome, Error>` of a step as one value: the
# loop hands it to the renewal state and to its hooks.
# =============================================================================

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_steps.clock import StepClock

from hostkeeper_enroll.claims import ClaimsError, ClaimsSource
from hostkeeper_enroll.key import Entropy, HostKey, KeyError
from hostkeeper_enroll.managed import ManagedPreferences
from hostkeeper_enroll.store_types import Store, StoreError
from hostkeeper_enroll.validity import WallClock
from hostkeeper_enroll.verify import Refusal
from hostkeeper_enroll.wire import (
    CoordinatorEnroll,
    HostId,
    NONCE_MAX,
    NONCE_MIN,
    Reason,
    RequestId,
    TransportError,
)

comptime RETRY_SECS = UInt64(5)
"""The seconds between two steps of the loop, whatever the step did."""

comptime NOT_ENROLLED = "not enrolled; waiting for approval"
"""The line the loop logs, once, while the host waits for approval."""


@fieldwise_init
struct Settings(Copyable, Equatable, Movable):
    """What the enroller is configured with."""

    var ca_sha256: Sha256Hex
    """The SHA-256 of the CA certificate, from the daemon config."""
    var image: String
    """The boot image or installer the daemon came from, sent with the request."""

    def __eq__(self, other: Self) -> Bool:
        return self.ca_sha256 == other.ca_sha256 and self.image == other.image

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Ports[
    C: CoordinatorEnroll,
    S: Store,
    K: ClaimsSource,
    E: Entropy,
    W: WallClock,
    T: StepClock,
    M: ManagedPreferences,
](Movable):
    """Everything the enroller reaches outside itself."""

    var coordinator: Self.C
    var store: Self.S
    var claims: Self.K
    var entropy: Self.E
    var wall: Self.W
    """Read only for certificate validity."""
    var clock: Self.T
    """Paces the retries."""
    var managed: Optional[Self.M]
    """A Mac's managed preferences, where an enrollment nonce may be left; `None` on a host without them (Linux)."""


@fieldwise_init
struct Identity(Copyable, Equatable, Movable):
    """The host's certificate generation, as stored."""

    var host_id: HostId
    var generation: UInt64
    var not_before: UInt64
    var not_after: UInt64
    var cert: String
    """The path of the certificate."""
    var ca: String
    """The path of the CA bundle."""
    var key: String
    """The path of the key."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host_id == other.host_id
            and self.generation == other.generation
            and self.not_before == other.not_before
            and self.not_after == other.not_after
            and self.cert == other.cert
            and self.ca == other.ca
            and self.key == other.key
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Outcome(Copyable, Equatable, Movable, Writable):
    """What one step did."""

    comptime IDLE: Int = 0
    """The certificate is valid and renewal is not due."""
    comptime PENDING: Int = 1
    """The request is posted and not yet approved."""
    comptime ENROLLED: Int = 2
    """A request was approved and its certificate stored, first or through `renewal_of`."""
    comptime RENEWED: Int = 3
    """The certificate was renewed and the new one stored."""

    var kind: Int
    var identity: Optional[Identity]
    """The generation `ENROLLED` and `RENEWED` stored."""

    def __init__(out self, kind: Int, var identity: Optional[Identity]):
        self.kind = kind
        self.identity = identity^

    @staticmethod
    def idle() -> Self:
        return Self(Self.IDLE, Optional[Identity]())

    @staticmethod
    def pending() -> Self:
        return Self(Self.PENDING, Optional[Identity]())

    @staticmethod
    def enrolled(var identity: Identity) -> Self:
        return Self(Self.ENROLLED, Optional[Identity](identity^))

    @staticmethod
    def renewed(var identity: Identity) -> Self:
        return Self(Self.RENEWED, Optional[Identity](identity^))

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.identity == other.identity

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IDLE:
            writer.write("Idle")
        elif self.kind == Self.PENDING:
            writer.write("Pending")
        elif self.kind == Self.ENROLLED:
            writer.write("Enrolled(generation ", self.identity.value().generation, ")")
        else:
            writer.write("Renewed(generation ", self.identity.value().generation, ")")


struct Enrollment(Copyable, Equatable, Movable, Writable):
    """Where the host is in its enrollment, as the pki directory says: what the daemon's admin `Status` reports."""

    comptime UNENROLLED: Int = 0
    """No certificate generation and no pending key: no request was made yet."""
    comptime PENDING: Int = 1
    """No certificate generation, and a pending key, whose request id is the `key_sha256` the coordinator lists."""
    comptime ENROLLED: Int = 2
    """`current` is a certificate of this host: its host id and the last second it is valid (earlier than now for an
    expired one, which the next step enrolls again `renewal_of` the host)."""
    comptime UNREADABLE: Int = 3
    """The pki directory cannot be read, or its `current` generation or pending key is not a certificate and key of
    this host: why, as a step would say it."""

    var kind: Int
    var key_sha256: Optional[RequestId]
    """The request id of `PENDING`."""
    var host_id: Optional[HostId]
    """The host of `ENROLLED`."""
    var not_after: UInt64
    """The last second of `ENROLLED`."""
    var reason: String
    """The text of `UNREADABLE`."""

    def __init__(
        out self,
        kind: Int,
        var key_sha256: Optional[RequestId],
        var host_id: Optional[HostId],
        not_after: UInt64,
        var reason: String,
    ):
        self.kind = kind
        self.key_sha256 = key_sha256^
        self.host_id = host_id^
        self.not_after = not_after
        self.reason = reason^

    @staticmethod
    def unenrolled() -> Self:
        return Self(Self.UNENROLLED, Optional[RequestId](), Optional[HostId](), 0, String())

    @staticmethod
    def pending(key_sha256: RequestId) -> Self:
        return Self(Self.PENDING, Optional[RequestId](key_sha256), Optional[HostId](), 0, String())

    @staticmethod
    def enrolled(host_id: HostId, not_after: UInt64) -> Self:
        return Self(Self.ENROLLED, Optional[RequestId](), Optional[HostId](host_id), not_after, String())

    @staticmethod
    def unreadable(var reason: String) -> Self:
        return Self(Self.UNREADABLE, Optional[RequestId](), Optional[HostId](), 0, reason^)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.key_sha256 == other.key_sha256
            and self.host_id == other.host_id
            and self.not_after == other.not_after
            and self.reason == other.reason
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNENROLLED:
            writer.write("Unenrolled")
        elif self.kind == Self.PENDING:
            writer.write("Pending { key_sha256: ", self.key_sha256.value(), " }")
        elif self.kind == Self.ENROLLED:
            writer.write("Enrolled { host_id: ", self.host_id.value(), ", not_after: ", self.not_after, " }")
        else:
            writer.write("Unreadable(", self.reason, ")")


struct ProtocolError(Copyable, Equatable, Movable, Writable):
    """How the coordinator broke the enrollment protocol."""

    comptime OTHER_REQUEST: Int = 0
    comptime NO_CHALLENGE: Int = 1
    comptime NONCE_LENGTH: Int = 2
    comptime CHALLENGE_AGAIN: Int = 3

    var kind: Int
    var sent: RequestId
    """The request id of `OTHER_REQUEST`: the one sent."""
    var answered: RequestId
    """The request id of `OTHER_REQUEST`: the one answered."""
    var length: Int
    """The length of the nonce of `NONCE_LENGTH`."""

    def __init__(out self, kind: Int, sent: RequestId, answered: RequestId, length: Int):
        self.kind = kind
        self.sent = sent
        self.answered = answered
        self.length = length

    @staticmethod
    def other_request(sent: RequestId, answered: RequestId) -> Self:
        return Self(Self.OTHER_REQUEST, sent, answered, 0)

    @staticmethod
    def no_challenge() -> Self:
        return Self(Self.NO_CHALLENGE, RequestId(_checked=String()), RequestId(_checked=String()), 0)

    @staticmethod
    def nonce_length(length: Int) -> Self:
        return Self(Self.NONCE_LENGTH, RequestId(_checked=String()), RequestId(_checked=String()), length)

    @staticmethod
    def challenge_again() -> Self:
        return Self(Self.CHALLENGE_AGAIN, RequestId(_checked=String()), RequestId(_checked=String()), 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.sent == other.sent
            and self.answered == other.answered
            and self.length == other.length
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.OTHER_REQUEST:
            writer.write("it answered for request ", self.answered, ", not ", self.sent)
        elif self.kind == Self.NO_CHALLENGE:
            writer.write("it answered an unsigned poll without a nonce")
        elif self.kind == Self.NONCE_LENGTH:
            writer.write("its nonce has ", self.length, " bytes, not ", NONCE_MIN, " to ", NONCE_MAX)
        else:
            writer.write("it answered a signed poll with another nonce")


struct EnrollError(Copyable, Movable, Writable):
    """Why a step failed. A failed step changes nothing it has not finished, and is retried."""

    comptime UNTRUSTED_COORDINATOR: Int = 0
    comptime TRANSPORT: Int = 1
    comptime STORE: Int = 2
    comptime KEY: Int = 3
    comptime CLAIMS: Int = 4
    comptime CORRUPT: Int = 5
    comptime DENIED: Int = 6
    comptime RENEW_REFUSED: Int = 7
    comptime PROTOCOL: Int = 8
    comptime REFUSED: Int = 9

    var kind: Int
    var presented: String
    """The SHA-256 of `UNTRUSTED_COORDINATOR`."""
    var transport: Optional[TransportError]
    var store: Optional[StoreError]
    var key: Optional[KeyError]
    var claims: Optional[ClaimsError]
    var generation: UInt64
    """The generation of `CORRUPT`."""
    var reason: Optional[Reason]
    """The reason of `DENIED` and `RENEW_REFUSED`."""
    var protocol: Optional[ProtocolError]
    var refusal: Optional[Refusal]

    def __init__(out self, kind: Int):
        self.kind = kind
        self.presented = String()
        self.transport = Optional[TransportError]()
        self.store = Optional[StoreError]()
        self.key = Optional[KeyError]()
        self.claims = Optional[ClaimsError]()
        self.generation = 0
        self.reason = Optional[Reason]()
        self.protocol = Optional[ProtocolError]()
        self.refusal = Optional[Refusal]()

    @staticmethod
    def untrusted_coordinator(presented: String) -> Self:
        var e = Self(Self.UNTRUSTED_COORDINATOR)
        e.presented = presented.copy()
        return e^

    @staticmethod
    def from_transport(cause: TransportError) -> Self:
        var e = Self(Self.TRANSPORT)
        e.transport = Optional[TransportError](cause)
        return e^

    @staticmethod
    def from_store(cause: StoreError) -> Self:
        var e = Self(Self.STORE)
        e.store = Optional[StoreError](cause.copy())
        return e^

    @staticmethod
    def from_key(cause: KeyError) -> Self:
        var e = Self(Self.KEY)
        e.key = Optional[KeyError](cause.copy())
        return e^

    @staticmethod
    def from_claims(cause: ClaimsError) -> Self:
        var e = Self(Self.CLAIMS)
        e.claims = Optional[ClaimsError](cause.copy())
        return e^

    @staticmethod
    def corrupt(generation: UInt64) -> Self:
        var e = Self(Self.CORRUPT)
        e.generation = generation
        return e^

    @staticmethod
    def denied(reason: Reason) -> Self:
        var e = Self(Self.DENIED)
        e.reason = Optional[Reason](reason)
        return e^

    @staticmethod
    def renew_refused(reason: Reason) -> Self:
        var e = Self(Self.RENEW_REFUSED)
        e.reason = Optional[Reason](reason)
        return e^

    @staticmethod
    def from_protocol(cause: ProtocolError) -> Self:
        var e = Self(Self.PROTOCOL)
        e.protocol = Optional[ProtocolError](cause.copy())
        return e^

    @staticmethod
    def from_refusal(cause: Refusal) -> Self:
        var e = Self(Self.REFUSED)
        e.refusal = Optional[Refusal](cause.copy())
        return e^

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNTRUSTED_COORDINATOR:
            writer.write(
                "the coordinator presents a CA whose SHA-256 is ",
                self.presented,
                ", not the pinned ca_sha256; nothing was sent",
            )
        elif self.kind == Self.TRANSPORT:
            writer.write("the coordinator could not be reached: ", self.transport.value())
        elif self.kind == Self.STORE:
            writer.write(self.store.value())
        elif self.kind == Self.KEY:
            writer.write("the host key: ", self.key.value())
        elif self.kind == Self.CLAIMS:
            writer.write("the host's claims: ", self.claims.value())
        elif self.kind == Self.CORRUPT:
            writer.write(
                "the pki directory's generation ", self.generation, " is not a certificate and key of this host"
            )
        elif self.kind == Self.DENIED:
            writer.write("enrollment denied: ", self.reason.value())
        elif self.kind == Self.RENEW_REFUSED:
            writer.write("renewal refused: ", self.reason.value())
        elif self.kind == Self.PROTOCOL:
            writer.write("the coordinator broke the enrollment protocol: ", self.protocol.value())
        else:
            writer.write("the issued certificate was refused: ", self.refusal.value())


struct StepResult(Copyable, Movable):
    """What a step came to: an outcome, or the error that stopped it. The Rust `Result<Outcome, Error>`."""

    var outcome: Optional[Outcome]
    var error: Optional[EnrollError]

    def __init__(out self, var outcome: Optional[Outcome], var error: Optional[EnrollError]):
        self.outcome = outcome^
        self.error = error^

    @staticmethod
    def done(var outcome: Outcome) -> Self:
        return Self(Optional[Outcome](outcome^), Optional[EnrollError]())

    @staticmethod
    def failed(var error: EnrollError) -> Self:
        return Self(Optional[Outcome](), Optional[EnrollError](error^))

    def is_ok(self) -> Bool:
        return Bool(self.outcome)


struct Fit(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """How the current generation's certificate stands against what the coordinator's CA issues now."""

    comptime AS_ISSUED: Int = 0
    """It passes every check of the verifier and is as the CA issues it now."""
    comptime UNLIKE: Int = 1
    """It passes every check but is not as the CA issues it now: renewed early."""
    comptime RETURN: Int = 2
    """It names this host and certifies its key, but is not of the pinned CA or not for client authentication, so it
    cannot authenticate a renewal: returned with `renewal_of`."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


struct Held(Movable):
    """The current generation, read."""

    var number: UInt64
    var host_id: HostId
    var not_before: UInt64
    var not_after: UInt64
    var key: HostKey
    var key_der: List[UInt8]
    """The PKCS#8 DER the key was read from: a step that enrolls again reads a second key from it, as the borrowed one
    stays with the held generation."""
    var fit: Fit

    def __init__(
        out self,
        number: UInt64,
        host_id: HostId,
        not_before: UInt64,
        not_after: UInt64,
        var key: HostKey,
        var key_der: List[UInt8],
        fit: Fit,
    ):
        self.number = number
        self.host_id = host_id
        self.not_before = not_before
        self.not_after = not_after
        self.key = key^
        self.key_der = key_der^
        self.fit = fit
