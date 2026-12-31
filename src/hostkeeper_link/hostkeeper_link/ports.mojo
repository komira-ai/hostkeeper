# =============================================================================
# ports.mojo -- the values the ports of the loop speak in, and the two ports its
# modules below `port_traits` need.
# =============================================================================
#
# The port of the types of crates/hostkeeper-link/src/ports.rs: why a heartbeat got
# no reply (`LinkError` and the faults it holds), the host's client identity and
# what the certificate source has, the stop flag and the tick of the wait, and the
# small records the loop reads from the step records, the observer and the held
# halts. The port traits are in `port_traits`, except `Log` and `OrderSink`, which
# `order_job` runs and which are here so that `order_job` and `port_traits` do not
# import each other (`port_traits` imports them again).
#
# Not ported: the faults of the cut ports (step H18, design section 4).
#
# Deviations from the Rust: an enum with data is a struct with a `kind`, the fields
# of every kind (those that do not apply to the kind hold a placeholder) and a
# static constructor per variant; `Oversize` is here, not in `beat_json`, because
# `LinkError` holds it and `beat_json` imports `beat`, which imports this module
# (`beat_json` imports it again); `StopFlag` is a lock over a flag where Rust has an
# `AtomicBool`; the byte and service limits are written here as numbers (the generated
# Mojo of hostkeeper_proto carries no constant), and the tests hold them to the wire's.
# =============================================================================

from hostkeeper_config import ServiceName, Version, debug_str
from hostkeeper_proto.host_health import ServiceRestarts
from hostkeeper_wire.wire import same_optional
from proto_codec import encode_proto
from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.names import Reason
from hostkeeper_link.order import Order, OrderResult
from hostkeeper_link.words import Health, Liveness

comptime MAX_SERVICES_PER_HEARTBEAT: Int = 16
"""The most services a heartbeat lists: the one limit of hostkeeper-proto, which the wire's reader keeps as `MAX_SERVICES`."""

comptime MAX_HEARTBEAT_BYTES: Int = 16 * 1024
"""The most bytes of a heartbeat: its JSON on the JSON route, its encoded message on the gRPC one."""


struct ReplyFault(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What a reply was refused for."""

    var _value: Int

    comptime UNKNOWN_KEY = ReplyFault(0)
    """`it holds a key the daemon does not know`."""
    comptime OVER_BOUND = ReplyFault(1)
    """`it is longer than the reply bound`."""
    comptime MALFORMED = ReplyFault(2)
    """`it is not a reply`."""

    def __init__(out self, value: Int):
        self._value = value

    def as_str(self) -> StaticString:
        if self._value == 0:
            return "it holds a key the daemon does not know"
        if self._value == 1:
            return "it is longer than the reply bound"
        return "it is not a reply"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Unsendable(Copyable, Equatable, Movable, Writable):
    """A fact of a heartbeat the JSON route's wire has no word for: its names and versions have narrower grammars than the
    daemon's (design 11.8)."""

    comptime SERVICE_NAME: Int = 0
    """The service name is not one the JSON heartbeat carries."""
    comptime VERSION: Int = 1
    """The version is not one the JSON heartbeat carries."""
    comptime BYTES: Int = 2
    """More bytes than the coordinator reads of a heartbeat. The loop keeps its heartbeat under the same bound, measured on its
    own JSON, which is longer than the wire's for any heartbeat this long: only a caller of the link that does not fit its
    heartbeat meets it."""

    var kind: Int
    var text: String
    """The service name or the version refused."""
    var len: Int
    """The bytes of the encoded heartbeat, for `BYTES`."""

    def __init__(out self, kind: Int, text: String, len: Int):
        self.kind = kind
        self.text = text.copy()
        self.len = len

    @staticmethod
    def service_name(name: String) -> Self:
        return Self(Self.SERVICE_NAME, name, 0)

    @staticmethod
    def version(version: String) -> Self:
        return Self(Self.VERSION, version, 0)

    @staticmethod
    def bytes(len: Int) -> Self:
        return Self(Self.BYTES, String(), len)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text and self.len == other.len

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SERVICE_NAME:
            writer.write(
                "the service name ",
                debug_str(self.text),
                " is not one the JSON heartbeat carries: 1 to 64 bytes of a-z, 0-9 and -",
            )
        elif self.kind == Self.VERSION:
            writer.write(
                "the version ",
                debug_str(self.text),
                " is not one the JSON heartbeat carries: a digit, then letters, digits and . + ~ -, at most 128 bytes",
            )
        else:
            writer.write("the encoded heartbeat is ", self.len, " bytes, more than ", MAX_HEARTBEAT_BYTES)


struct TrustFault(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What the TLS of the link refused."""

    var _value: Int

    comptime NO_PINNED_CA = TrustFault(0)
    """No certificate of the CA bundle has the SHA-256 the daemon config pins, or the bundle cannot be read: nothing is
    dialed."""
    comptime SERVER_CERTIFICATE = TrustFault(1)
    """What answered presented a certificate that does not chain to the pinned CA, or is not for the coordinator's name, or is
    not a server's."""
    comptime CLIENT_IDENTITY = TrustFault(2)
    """The host's certificate and key do not make a TLS client identity."""

    def __init__(out self, value: Int):
        self._value = value

    def as_str(self) -> StaticString:
        if self._value == 0:
            return "no certificate of the CA bundle has the SHA-256 the daemon config pins"
        if self._value == 1:
            return "what answered is not the coordinator: its certificate is refused"
        return "the client certificate and key are not a TLS identity"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Oversize(Copyable, Equatable, Movable, Writable):
    """Why a heartbeat is not sent: it lists too many services, or it is too long with every optional fact dropped."""

    comptime SERVICES: Int = 0
    """The heartbeat lists more than `MAX_SERVICES_PER_HEARTBEAT` services."""
    comptime BYTES: Int = 1
    """The heartbeat is longer than `MAX_HEARTBEAT_BYTES` with every optional fact dropped."""

    var kind: Int
    var count: Int
    """The services listed, for `SERVICES`."""
    var len: Int
    """The bytes of the heartbeat, for `BYTES`."""

    def __init__(out self, kind: Int, count: Int, len: Int):
        self.kind = kind
        self.count = count
        self.len = len

    @staticmethod
    def services(count: Int) -> Self:
        return Self(Self.SERVICES, count, 0)

    @staticmethod
    def bytes(len: Int) -> Self:
        return Self(Self.BYTES, 0, len)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.count == other.count and self.len == other.len

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SERVICES:
            writer.write("it lists ", self.count, " services, more than ", MAX_SERVICES_PER_HEARTBEAT)
        else:
            writer.write(
                "it is ", self.len, " bytes with every optional fact dropped, more than ", MAX_HEARTBEAT_BYTES
            )


struct LinkError(Copyable, Equatable, Movable, Writable):
    """Why a heartbeat got no reply."""

    comptime TRANSPORT: Int = 0
    """The coordinator could not be reached, or the connection failed."""
    comptime REFUSED: Int = 1
    """The coordinator answered with a refusal, by its token (`forbidden`)."""
    comptime BAD_REPLY: Int = 2
    """The coordinator's answer was not a reply the daemon reads."""
    comptime TOO_LARGE: Int = 3
    """The heartbeat was not sent: it is over its bound."""
    comptime UNSENDABLE: Int = 4
    """The heartbeat was not sent: the link's wire cannot carry one of its facts."""
    comptime UNTRUSTED: Int = 5
    """The heartbeat was not sent: the TLS of the link refused the coordinator or this host."""

    var kind: Int
    """Which error: `TRANSPORT`, `REFUSED`, `BAD_REPLY`, `TOO_LARGE`, `UNSENDABLE` or `UNTRUSTED`."""
    var io: ErrorKind
    """For `TRANSPORT`."""
    var reason: Reason
    """For `REFUSED`."""
    var fault: ReplyFault
    """For `BAD_REPLY`."""
    var oversize: Oversize
    """For `TOO_LARGE`."""
    var unsendable: Unsendable
    """For `UNSENDABLE`."""
    var trust: TrustFault
    """For `UNTRUSTED`."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.io = ErrorKind.OTHER
        self.reason = Reason.busy()
        self.fault = ReplyFault.MALFORMED
        self.oversize = Oversize(Oversize.SERVICES, 0, 0)
        self.unsendable = Unsendable(Unsendable.BYTES, String(), 0)
        self.trust = TrustFault.NO_PINNED_CA

    @staticmethod
    def transport(kind: ErrorKind) -> Self:
        var error = Self(Self.TRANSPORT)
        error.io = kind
        return error^

    @staticmethod
    def refused(var reason: Reason) -> Self:
        var error = Self(Self.REFUSED)
        error.reason = reason^
        return error^

    @staticmethod
    def bad_reply(fault: ReplyFault) -> Self:
        var error = Self(Self.BAD_REPLY)
        error.fault = fault
        return error^

    @staticmethod
    def too_large(oversize: Oversize) -> Self:
        var error = Self(Self.TOO_LARGE)
        error.oversize = oversize.copy()
        return error^

    @staticmethod
    def unsendable_fact(unsendable: Unsendable) -> Self:
        var error = Self(Self.UNSENDABLE)
        error.unsendable = unsendable.copy()
        return error^

    @staticmethod
    def untrusted(trust: TrustFault) -> Self:
        var error = Self(Self.UNTRUSTED)
        error.trust = trust
        return error^

    def is_transport(self) -> Bool:
        """Whether the coordinator could not be reached: the one error after which the link falls back."""
        return self.kind == Self.TRANSPORT

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.TRANSPORT:
            return self.io == other.io
        if self.kind == Self.REFUSED:
            return self.reason == other.reason
        if self.kind == Self.BAD_REPLY:
            return self.fault == other.fault
        if self.kind == Self.TOO_LARGE:
            return self.oversize == other.oversize
        if self.kind == Self.UNSENDABLE:
            return self.unsendable == other.unsendable
        return self.trust == other.trust

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TRANSPORT:
            writer.write("the coordinator could not be reached: ", self.io)
        elif self.kind == Self.REFUSED:
            writer.write("the coordinator refused the heartbeat: ", self.reason)
        elif self.kind == Self.BAD_REPLY:
            writer.write("the coordinator's reply is refused: ", self.fault)
        elif self.kind == Self.TOO_LARGE:
            writer.write("the heartbeat is not sent: ", self.oversize)
        elif self.kind == Self.UNSENDABLE:
            writer.write("the heartbeat is not sent: ", self.unsendable)
        else:
            writer.write("the heartbeat is not sent: ", self.trust)


struct BeatOutcome(Copyable, Equatable, Movable):
    """What one heartbeat came to. It is here, and not with the loop, because `BeatObserver` (a port, in `port_traits`) takes
    it and the loop imports `port_traits`."""

    comptime SENT: Int = 0
    """Sent, and the reply was taken."""
    comptime NOT_ENROLLED: Int = 1
    """No certificate: nothing was sent."""
    comptime NO_FACTS: Int = 2
    """The step records could not be read, or named a service twice: nothing was sent."""
    comptime NOT_SENT: Int = 3
    """Not sent, or sent with no reply."""

    var kind: Int
    var error: Optional[LinkError]
    """Why (`NOT_SENT`)."""

    def __init__(out self, kind: Int, var error: Optional[LinkError] = Optional[LinkError]()):
        self.kind = kind
        self.error = error^

    @staticmethod
    def sent() -> Self:
        return Self(Self.SENT)

    @staticmethod
    def not_enrolled() -> Self:
        return Self(Self.NOT_ENROLLED)

    @staticmethod
    def no_facts() -> Self:
        return Self(Self.NO_FACTS)

    @staticmethod
    def not_sent(var error: LinkError) -> Self:
        return Self(Self.NOT_SENT, Optional[LinkError](error^))

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.error.__bool__() and other.error.__bool__():
            return self.error.value() == other.error.value()
        return not self.error and not other.error

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ClientIdentity(Copyable, Equatable, Movable, Writable):
    """The host's client certificate and key, as the certificate source read them. The key never shows in a log: `write_to`
    prints the certificate's length only."""

    var _certificate: List[UInt8]
    var _key: List[UInt8]

    def __init__(out self, var certificate: List[UInt8], var key: List[UInt8]):
        self._certificate = certificate^
        self._key = key^

    def certificate(self) -> List[UInt8]:
        """The certificate chain, PEM."""
        return self._certificate.copy()

    def key(self) -> List[UInt8]:
        """The private key, PEM."""
        return self._key.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._certificate == other._certificate and self._key == other._key

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("ClientIdentity { certificate: ", len(self._certificate), " bytes, key: redacted }")


struct CertState(Copyable, Equatable, Movable, Writable):
    """What the certificate source has."""

    comptime ENROLLED: Int = 0
    """The pair to use for this heartbeat."""
    comptime NOT_ENROLLED: Int = 1
    """No usable pair: the loop says once what it waits for and makes no call."""

    var kind: Int
    var identity: Optional[ClientIdentity]
    """The pair, for `ENROLLED`."""
    var waiting_for: String
    """The path the source waits for, for `NOT_ENROLLED`."""

    def __init__(out self, kind: Int, var identity: Optional[ClientIdentity], waiting_for: String):
        self.kind = kind
        self.identity = identity^
        self.waiting_for = waiting_for.copy()

    @staticmethod
    def enrolled(var identity: ClientIdentity) -> Self:
        return Self(Self.ENROLLED, Optional[ClientIdentity](identity^), String())

    @staticmethod
    def not_enrolled(waiting_for: String) -> Self:
        return Self(Self.NOT_ENROLLED, None, waiting_for)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and same_optional(self.identity.copy(), other.identity.copy())
            and self.waiting_for == other.waiting_for
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.ENROLLED:
            writer.write("Enrolled(", self.identity.value(), ")")
        else:
            writer.write("NotEnrolled { waiting_for: ", debug_str(self.waiting_for), " }")


struct Tick(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What the loop does after a wait."""

    var _value: Int

    comptime BEAT = Tick(0)
    """Send the next heartbeat."""
    comptime STOP = Tick(1)
    """Stop the loop."""

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        if self._value == 0:
            writer.write("Beat")
        else:
            writer.write("Stop")


struct _Flag(Movable):
    var lock: SpinMutex
    var stopped: Bool

    def __init__(out self):
        self.lock = SpinMutex()
        self.stopped = False


struct StopFlag(Copyable, Movable):
    """Asks a `ClockSleeper` to stop the loop at the end of its wait. A handle: its copies are one flag."""

    var _flag: ArcPointer[_Flag]

    def __init__(out self):
        self._flag = ArcPointer[_Flag](_Flag())

    def stop(self):
        """Asks the loop to stop."""
        self._flag[].lock.lock()
        self._flag[].stopped = True
        self._flag[].lock.unlock()

    def is_stopped(self) -> Bool:
        """Whether `stop` was called on this flag or a copy of it."""
        self._flag[].lock.lock()
        var stopped = self._flag[].stopped
        self._flag[].lock.unlock()
        return stopped


struct RecordedDeferrals(Copyable, Equatable, Movable):
    """How the `verify` of the running update has deferred, as its step record says."""

    var attempt: UInt32
    """The run of `verify` the update is at, from 1."""
    var count: UInt32
    """How many runs of it deferred."""
    var reason: Optional[Reason]
    """The reason the last of them gave; none when it gave none, or one that is no token."""
    var detail: Optional[String]
    """The detail the last of them gave, cut to its bound; none when it gave none."""
    var age_secs: Optional[UInt64]
    """Seconds since the first of them; none when that cannot be measured (it was stamped in another boot)."""

    def __init__(
        out self,
        attempt: UInt32,
        count: UInt32,
        var reason: Optional[Reason] = None,
        var detail: Optional[String] = None,
        var age_secs: Optional[UInt64] = None,
    ):
        self.attempt = attempt
        self.count = count
        self.reason = reason^
        self.detail = detail^
        self.age_secs = age_secs^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.attempt == other.attempt
            and self.count == other.count
            and same_optional(self.reason.copy(), other.reason.copy())
            and same_optional(self.detail.copy(), other.detail.copy())
            and same_optional(self.age_secs.copy(), other.age_secs.copy())
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RecordedService(Copyable, Equatable, Movable):
    """One installed service, as its step record says."""

    var name: ServiceName
    var version: Version
    """The version the host runs."""
    var updating: Optional[Version]
    """The target of an update whose step record is not finished; none when none is."""
    var last_result: Optional[OrderResult]
    """The verdict of the last order the record finished that the host still has to report; the loop sends it after a
    restart until it is acknowledged."""
    var record_try: Optional[UInt64]
    """The try the step record holds, finished or not; none when the record names none or cannot be read."""
    var installer: Optional[String]
    """The installer the installed release came through (`apt`, for one); none for `hostkeeper-archive`. Sent on the gRPC
    route only."""
    var deferring: Optional[RecordedDeferrals]
    """The deferrals of `verify` while the running update waits in its verify window; none when no update runs, it is at
    another step, or its `verify` has not deferred."""

    def __init__(
        out self,
        var name: ServiceName,
        var version: Version,
        var updating: Optional[Version] = None,
        var last_result: Optional[OrderResult] = None,
        var record_try: Optional[UInt64] = None,
        var installer: Optional[String] = None,
        var deferring: Optional[RecordedDeferrals] = None,
    ):
        self.name = name^
        self.version = version^
        self.updating = updating^
        self.last_result = last_result^
        self.record_try = record_try^
        self.installer = installer^
        self.deferring = deferring^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.version == other.version
            and same_optional(self.updating.copy(), other.updating.copy())
            and same_optional(self.last_result.copy(), other.last_result.copy())
            and same_optional(self.record_try.copy(), other.record_try.copy())
            and same_optional(self.installer.copy(), other.installer.copy())
            and same_optional(self.deferring.copy(), other.deferring.copy())
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Drift(Copyable, Equatable, Movable):
    """A native package found at a version the daemon did not set, as the installer reports it. Each string is a package
    version (1 to 128 bytes of `[A-Za-z0-9.+~:_-]`); the heartbeat sends a drift with a string outside that grammar as no
    drift."""

    var found: Optional[String]
    """The version the package manager shows; none when the package is not installed."""
    var recorded: Optional[String]
    """The version the record of what was placed names; none when no record names the package."""

    def __init__(out self, var found: Optional[String] = None, var recorded: Optional[String] = None):
        self.found = found^
        self.recorded = recorded^

    def __eq__(self, other: Self) -> Bool:
        return same_optional(self.found.copy(), other.found.copy()) and same_optional(
            self.recorded.copy(), other.recorded.copy()
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _restarts_bytes(restarts: ServiceRestarts) -> List[UInt8]:
    """The bytes `restarts` encodes to; none when it cannot be encoded."""
    try:
        return encode_proto(restarts)
    except:
        return List[UInt8]()


def same_restarts(a: Optional[ServiceRestarts], b: Optional[ServiceRestarts]) -> Bool:
    """Whether `a` and `b` are both none or hold messages that encode to the same bytes."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    return _restarts_bytes(a.value()) == _restarts_bytes(b.value())


struct Observation(Copyable, Equatable, Movable):
    """How a service is now, as the observer saw it (design 5.8)."""

    var liveness: Liveness
    var version: Optional[Version]
    """The version the observer confirmed running; none when it could not tell."""
    var health: Health
    var health_detail: Optional[String]
    """Why the health is what it is. A token of `[a-z0-9_]`, 1 to 64 bytes, is also sent as the service's `health_reason` over
    gRPC; any other detail is not."""
    var drift: Optional[Drift]
    """The drift the service's installer found at this observation, if it found any."""
    var health_body: Optional[String]
    """The first bytes of the body of the health URL's answer that was not 2xx, at most 160 bytes (`ServiceBeat.health_body`);
    none when there is none."""
    var restarts: Optional[ServiceRestarts]
    """How the service's units have restarted (`ServiceBeat.restarts`); none where the service manager keeps no count."""

    def __init__(
        out self,
        liveness: Liveness,
        health: Health,
        var version: Optional[Version] = None,
        var health_detail: Optional[String] = None,
        var drift: Optional[Drift] = None,
        var health_body: Optional[String] = None,
        var restarts: Optional[ServiceRestarts] = None,
    ):
        self.liveness = liveness
        self.version = version^
        self.health = health
        self.health_detail = health_detail^
        self.drift = drift^
        self.health_body = health_body^
        self.restarts = restarts^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.liveness == other.liveness
            and same_optional(self.version.copy(), other.version.copy())
            and self.health == other.health
            and same_optional(self.health_detail.copy(), other.health_detail.copy())
            and same_optional(self.drift.copy(), other.drift.copy())
            and same_optional(self.health_body.copy(), other.health_body.copy())
            and same_restarts(self.restarts.copy(), other.restarts.copy())
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct HeldHalt(Copyable, Equatable, Movable):
    """A halt the daemon holds of a service: the service's step record ended in a halt, and every order of it is refused
    until a halt generation above `generation` comes."""

    var reason: Optional[Reason]
    """The halt's reason; none when the record names none, or one that is no token."""
    var generation: UInt64
    """The halt generation held."""
    var written_unix: Optional[UInt64]
    """When that generation was written, in unix seconds; none when no generation is written yet (it is 0), or the time cannot
    be read."""

    def __init__(
        out self,
        generation: UInt64,
        var reason: Optional[Reason] = None,
        var written_unix: Optional[UInt64] = None,
    ):
        self.reason = reason^
        self.generation = generation
        self.written_unix = written_unix^

    def __eq__(self, other: Self) -> Bool:
        return (
            same_optional(self.reason.copy(), other.reason.copy())
            and self.generation == other.generation
            and same_optional(self.written_unix.copy(), other.written_unix.copy())
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait Log(Copyable, Deinitable, Movable):
    """Where the loop's lines go. A log is a handle: its copies write to one place."""

    def line(self, text: String):
        """Writes one line (without its newline)."""
        ...


trait OrderSink(Copyable, Deinitable, Movable):
    """The executor. It checks and runs one order and returns its verdict; it may take minutes, and the loop runs it on a
    worker of its `Dispatch`. The try semantics (a resend answered from the record, `try_conflict`, `stale_try`) are the
    executor's."""

    def execute(mut self, order: Order, target: Version) -> OrderResult:
        """Runs `order`; its verdict names `target`, the version the loop gives it: the order's own, or for an `uninstall`,
        an `abort` and a `clear_record`, which name none, the version of the service the loop knows (the one it lists, or the
        target of the order an `abort` stops)."""
        ...
