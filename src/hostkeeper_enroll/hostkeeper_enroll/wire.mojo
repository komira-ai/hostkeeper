# =============================================================================
# wire.mojo -- what the daemon sends the coordinator during enrollment and
# renewal, and what it reads back, as plain types; and `CoordinatorEnroll`, the
# port that carries them.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/wire.rs. The contract is the
# coordinator's enrollment API (design section 5.7):
#
# - `Enroll` takes a PKCS#10 request for the host's key, the claims, the boot
#   image, for a host that was offline past expiry `renewal_of`, and on a Mac a
#   one-time nonce it holds (the coordinator ignores it); it answers the request
#   id and a state.
# - The request id is the lower-case hex SHA-256 of the key's DER
#   SubjectPublicKeyInfo.
# - A first `Poll` with an empty signature answers a coordinator nonce, 16 to 64
#   bytes, good for one use. The second `Poll` carries that nonce and an ECDSA
#   P-256/SHA-256 signature (DER) by the request key over `poll_message`. Before
#   approval it answers pending, not an error.
# - `Renew` carries a new request for the same key, sent by a host whose
#   certificate is still valid; its self-signature is the proof that the host
#   holds the key.
#
# Where the Rust crate has an enum with data, a struct here has a `kind` (one of
# its comptime constants) and the fields the kinds use; its static constructors
# make each kind. `MacNonce` lives here, not in `managed`, because Mojo has no
# cyclic imports and an `EnrollRequest` carries one.
# =============================================================================

from crypto import hex_lower, sha256

comptime POLL_CONTEXT = "hostkeeper-enroll-poll-v1"
"""The first part of the message a poll signs."""

comptime NONCE_MIN = 16
"""The shortest nonce a coordinator may give."""

comptime NONCE_MAX = 64
"""The longest nonce a coordinator may give."""

comptime MAX_HOST_ID = 64
"""The longest host id."""

comptime MAX_REASON = 64
"""The longest reason token."""

comptime MAC_NONCE_BYTES = 32
"""The length of a Mac nonce, in bytes."""


def sha256_list(bytes: Span[UInt8, _]) -> List[UInt8]:
    """The SHA-256 of `bytes` as 32 bytes in a list."""
    var digest = sha256(bytes)
    var out = List[UInt8]()
    for i in range(32):
        out.append(digest[i])
    return out^


struct RequestId(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The id of an enrollment request: the lower-case hex SHA-256 of the DER SubjectPublicKeyInfo of the request's key.
    One key has one id, so a reposted request is the same request.
    """

    var _id: String

    def __init__(out self, *, _checked: String):
        """For `of_spki` and `parse` alone, with 64 lower-case hex digits."""
        self._id = _checked.copy()

    @staticmethod
    def of_spki(spki_der: Span[UInt8, _]) -> RequestId:
        """The id of the key whose DER SubjectPublicKeyInfo is `spki_der`."""
        var digest = sha256_list(spki_der)
        return RequestId(_checked=hex_lower(Span(digest)))

    @staticmethod
    def parse(text: String) -> Optional[RequestId]:
        """A request id as the coordinator sends it: exactly 64 lower-case hex digits, or `None`."""
        var bytes = text.as_bytes()
        if len(bytes) != 64:
            return Optional[RequestId]()
        for i in range(64):
            var b = Int(bytes[i])
            var digit = b >= 48 and b <= 57
            var lower = b >= 97 and b <= 102
            if not (digit or lower):
                return Optional[RequestId]()
        return Optional[RequestId](RequestId(_checked=text))

    def as_str(self) -> String:
        """The 64 hex digits."""
        return self._id.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._id == other._id

    def __ne__(self, other: Self) -> Bool:
        return self._id != other._id

    def __lt__(self, other: Self) -> Bool:
        return self._id < other._id

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._id)


struct HostId(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The id the coordinator gave a host when an operator approved it; its certificate's subject is `host:<id>`. One to
    `MAX_HOST_ID` bytes of `A-Z a-z 0-9 . _ -`: it goes into certificate subjects and log lines, so it holds no space,
    separator or control character.
    """

    var _id: String

    def __init__(out self, *, _checked: String):
        """For `new` alone, with an id that keeps the grammar."""
        self._id = _checked.copy()

    @staticmethod
    def new(id: String) -> Optional[HostId]:
        """`id`, or `None` when it is not a host id."""
        var bytes = id.as_bytes()
        var count = len(bytes)
        if count < 1 or count > MAX_HOST_ID:
            return Optional[HostId]()
        for i in range(count):
            var b = Int(bytes[i])
            var alnum = (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
            if not (alnum or b == 46 or b == 95 or b == 45):
                return Optional[HostId]()
        return Optional[HostId](HostId(_checked=id))

    def as_str(self) -> String:
        """The id as text."""
        return self._id.copy()

    def subject(self) -> String:
        """The subject common name a certificate of this host carries: `host:<id>`."""
        return String("host:") + self._id

    def __eq__(self, other: Self) -> Bool:
        return self._id == other._id

    def __ne__(self, other: Self) -> Bool:
        return self._id != other._id

    def __lt__(self, other: Self) -> Bool:
        return self._id < other._id

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._id)


struct Reason(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why the coordinator denied a request or refused a renewal: the token of the closed reason of the coordinator's
    API (`duplicate_claim`, `pending_full`, ...), as the transport names it: one to `MAX_REASON` bytes of `a-z 0-9 _`.
    The daemon reports it and does not act on its value, so a reason the API adds later is carried without a change.
    """

    var _token: String

    def __init__(out self, *, _checked: String):
        """For `new` alone, with a token that keeps the grammar."""
        self._token = _checked.copy()

    @staticmethod
    def new(token: String) -> Optional[Reason]:
        """`token`, or `None` when it is not a reason token."""
        var bytes = token.as_bytes()
        var count = len(bytes)
        if count < 1 or count > MAX_REASON:
            return Optional[Reason]()
        for i in range(count):
            var b = Int(bytes[i])
            var lower = b >= 97 and b <= 122
            var digit = b >= 48 and b <= 57
            if not (lower or digit or b == 95):
                return Optional[Reason]()
        return Optional[Reason](Reason(_checked=token))

    def as_str(self) -> String:
        """The token."""
        return self._token.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._token == other._token

    def __ne__(self, other: Self) -> Bool:
        return self._token != other._token

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._token)


struct Claims(Copyable, Equatable, Movable):
    """What a host says about itself so that an operator can recognise it. Claims are not proof: they authorise nothing
    (design section 5.7, step 2). A claim a Linux host cannot read is absent; a Mac's serial and platform UUID are always
    present (see `claims`). `Claims()` is the Rust `Default`: every claim absent.
    """

    var machine_id: Optional[String]
    """`/etc/machine-id`."""
    var product_serial: Optional[String]
    """The DMI product serial."""
    var product_uuid: Optional[String]
    """The DMI product uuid."""
    var network_addresses: List[String]
    """The link-layer addresses of the host's network interfaces, sorted, without duplicates."""
    var mac_serial: Optional[String]
    """A Mac's serial number (`IOPlatformSerialNumber`)."""
    var platform_uuid: Optional[String]
    """A Mac's platform UUID (`IOPlatformUUID`)."""
    var bmc_mac: Optional[String]
    """The MAC address of the host's BMC, lower-case `aa:bb:cc:dd:ee:ff` (LAN configuration parameter 5); absent when it
    cannot be read, and on a Mac."""

    def __init__(out self):
        self.machine_id = Optional[String]()
        self.product_serial = Optional[String]()
        self.product_uuid = Optional[String]()
        self.network_addresses = List[String]()
        self.mac_serial = Optional[String]()
        self.platform_uuid = Optional[String]()
        self.bmc_mac = Optional[String]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.machine_id == other.machine_id
            and self.product_serial == other.product_serial
            and self.product_uuid == other.product_uuid
            and self.network_addresses == other.network_addresses
            and self.mac_serial == other.mac_serial
            and self.platform_uuid == other.platform_uuid
            and self.bmc_mac == other.bmc_mac
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct MacNonce(Copyable, Equatable, Movable, Writable):
    """A Mac nonce: `MAC_NONCE_BYTES` bytes, one hour and one use. What it writes shows no byte of it, so no log line or
    error carries it.
    """

    var _bytes: List[UInt8]

    def __init__(out self, *, _checked: List[UInt8]):
        """For `new` alone, with 32 bytes."""
        self._bytes = _checked.copy()

    @staticmethod
    def new(bytes: List[UInt8]) -> Optional[MacNonce]:
        """`bytes` as a nonce, or `None` when they are not `MAC_NONCE_BYTES` long."""
        if len(bytes) != MAC_NONCE_BYTES:
            return Optional[MacNonce]()
        return Optional[MacNonce](MacNonce(_checked=bytes))

    def as_bytes(self) -> List[UInt8]:
        """The bytes, for the `Enroll` request."""
        return self._bytes.copy()

    def digest(self) -> List[UInt8]:
        """The SHA-256 of the bytes (32 bytes): what the enroller keeps of a nonce it posted."""
        return sha256_list(Span(self._bytes))

    def __eq__(self, other: Self) -> Bool:
        return self._bytes == other._bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("MacNonce(..)")


struct EnrollRequest(Copyable, Equatable, Movable):
    """An `Enroll` request. It is a function of the key, the claims, the image, `renewal_of` and the Mac nonce only, so a
    repost of the same key is the same request.
    """

    var csr_der: List[UInt8]
    """The PKCS#10 request (DER) for the host's key, signed by it."""
    var claims: Claims
    var image: String
    """The boot image or installer the daemon came from."""
    var renewal_of: Optional[HostId]
    """The host this request returns, for a host whose certificate expired while it was offline."""
    var mac_nonce: Optional[MacNonce]
    """The one-time nonce a Mac holds for this request (the coordinator ignores it); `None` on any other post."""

    def __init__(
        out self,
        var csr_der: List[UInt8],
        var claims: Claims,
        var image: String,
        var renewal_of: Optional[HostId],
        var mac_nonce: Optional[MacNonce],
    ):
        self.csr_der = csr_der^
        self.claims = claims^
        self.image = image^
        self.renewal_of = renewal_of^
        self.mac_nonce = mac_nonce^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.csr_der == other.csr_der
            and self.claims == other.claims
            and self.image == other.image
            and self.renewal_of == other.renewal_of
            and self.mac_nonce == other.mac_nonce
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct EnrollState(Copyable, Equatable, Movable):
    """Where a request stands."""

    comptime PENDING: Int = 0
    """Waiting for an operator."""
    comptime DECIDED: Int = 1
    """Waiting for no one any more: approved (by an operator, or by the Mac nonce the post carried), issued or denied.
    The poll says which."""
    comptime DENIED: Int = 2
    """Denied, with a reason."""

    var kind: Int
    var reason: Optional[Reason]
    """The reason of a `DENIED` state."""

    def __init__(out self, kind: Int, var reason: Optional[Reason]):
        self.kind = kind
        self.reason = reason^

    @staticmethod
    def pending() -> Self:
        return Self(Self.PENDING, Optional[Reason]())

    @staticmethod
    def decided() -> Self:
        return Self(Self.DECIDED, Optional[Reason]())

    @staticmethod
    def denied(reason: Reason) -> Self:
        return Self(Self.DENIED, Optional[Reason](reason))

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct EnrollAnswer(Copyable, Equatable, Movable):
    """The coordinator's answer to `Enroll`."""

    var request_id: RequestId
    var state: EnrollState

    def __init__(out self, request_id: RequestId, var state: EnrollState):
        self.request_id = request_id
        self.state = state^

    def __eq__(self, other: Self) -> Bool:
        return self.request_id == other.request_id and self.state == other.state

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Poll(Copyable, Equatable, Movable):
    """A `Poll`: unsigned (empty `nonce` and `signature`) to get a nonce, then signed."""

    var request_id: RequestId
    var nonce: List[UInt8]
    var signature: List[UInt8]
    """ECDSA P-256/SHA-256, DER, over `poll_message`."""

    def __init__(out self, request_id: RequestId, var nonce: List[UInt8], var signature: List[UInt8]):
        self.request_id = request_id
        self.nonce = nonce^
        self.signature = signature^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.request_id == other.request_id
            and self.nonce == other.nonce
            and self.signature == other.signature
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Issued(Copyable, Equatable, Movable):
    """A certificate the coordinator issued, as it sent it. Nothing here is trusted until it is checked."""

    var host_id: String
    var cert_pem: String
    """The host certificate, PEM."""
    var ca_bundle_pem: String
    """The CA bundle, PEM, one or more certificates."""

    def __init__(out self, var host_id: String, var cert_pem: String, var ca_bundle_pem: String):
        self.host_id = host_id^
        self.cert_pem = cert_pem^
        self.ca_bundle_pem = ca_bundle_pem^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host_id == other.host_id
            and self.cert_pem == other.cert_pem
            and self.ca_bundle_pem == other.ca_bundle_pem
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PollAnswer(Copyable, Equatable, Movable):
    """The coordinator's answer to a `Poll`."""

    comptime CHALLENGE: Int = 0
    """The answer to an unsigned poll: the nonce to sign (`nonce`)."""
    comptime PENDING: Int = 1
    comptime DENIED: Int = 2
    """Denied, with `reason`."""
    comptime ISSUED: Int = 3
    """A certificate (`certificate`)."""

    var kind: Int
    var nonce: List[UInt8]
    """The nonce of a `CHALLENGE`."""
    var reason: Optional[Reason]
    """The reason of a `DENIED`."""
    var certificate: Optional[Issued]
    """What an `ISSUED` carries."""

    def __init__(
        out self,
        kind: Int,
        var nonce: List[UInt8],
        var reason: Optional[Reason],
        var certificate: Optional[Issued],
    ):
        self.kind = kind
        self.nonce = nonce^
        self.reason = reason^
        self.certificate = certificate^

    @staticmethod
    def challenge(var nonce: List[UInt8]) -> Self:
        return Self(Self.CHALLENGE, nonce^, Optional[Reason](), Optional[Issued]())

    @staticmethod
    def pending() -> Self:
        return Self(Self.PENDING, List[UInt8](), Optional[Reason](), Optional[Issued]())

    @staticmethod
    def denied(reason: Reason) -> Self:
        return Self(Self.DENIED, List[UInt8](), Optional[Reason](reason), Optional[Issued]())

    @staticmethod
    def issued(var certificate: Issued) -> Self:
        return Self(Self.ISSUED, List[UInt8](), Optional[Reason](), Optional[Issued](certificate^))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.nonce == other.nonce
            and self.reason == other.reason
            and self.certificate == other.certificate
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RenewRequest(Copyable, Equatable, Movable):
    """A `Renew` request: a new PKCS#10 request for the key the host holds."""

    var host_id: HostId
    var csr_der: List[UInt8]

    def __init__(out self, host_id: HostId, var csr_der: List[UInt8]):
        self.host_id = host_id
        self.csr_der = csr_der^

    def __eq__(self, other: Self) -> Bool:
        return self.host_id == other.host_id and self.csr_der == other.csr_der

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RenewAnswer(Copyable, Equatable, Movable):
    """The coordinator's answer to `Renew`."""

    comptime ISSUED: Int = 0
    """A certificate (`certificate`)."""
    comptime REFUSED: Int = 1
    """Refused, with `reason`."""

    var kind: Int
    var certificate: Optional[Issued]
    var reason: Optional[Reason]

    def __init__(out self, kind: Int, var certificate: Optional[Issued], var reason: Optional[Reason]):
        self.kind = kind
        self.certificate = certificate^
        self.reason = reason^

    @staticmethod
    def issued(var certificate: Issued) -> Self:
        return Self(Self.ISSUED, Optional[Issued](certificate^), Optional[Reason]())

    @staticmethod
    def refused(reason: Reason) -> Self:
        return Self(Self.REFUSED, Optional[Issued](), Optional[Reason](reason))

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.certificate == other.certificate and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct TransportError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The coordinator could not be reached, or answered with a transport error. Its text is the whole message."""

    var message: String

    def __init__(out self, message: String):
        self.message = message.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return self.message != other.message

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


trait CoordinatorEnroll(Deinitable, Movable):
    """The port to the coordinator's enrollment API.

    `presented_ca_der` connects and returns the CA certificate the coordinator's chain ends in, before anything is sent;
    the enroller compares its SHA-256 with the pinned `ca_sha256` and sends nothing when they differ. An implementation
    sends the calls that follow over that connection only, or refuses on any new connection whose CA is not the one it
    returned, so a call never goes to a coordinator whose CA was not checked.
    """

    def presented_ca_der(mut self) raises TransportError -> List[UInt8]:
        """The DER of the CA certificate the coordinator's certificate chain ends in."""
        ...

    def enroll(mut self, request: EnrollRequest) raises TransportError -> EnrollAnswer:
        ...

    def poll(mut self, poll: Poll) raises TransportError -> PollAnswer:
        ...

    def renew(mut self, request: RenewRequest) raises TransportError -> RenewAnswer:
        ...


def poll_message(request_id: RequestId, nonce: Span[UInt8, _]) -> List[UInt8]:
    """The bytes a signed poll signs: `POLL_CONTEXT`, `0x00`, the 64 hex characters of the request id, `0x00`, the
    nonce.
    """
    var context = String(POLL_CONTEXT)
    var context_bytes = context.as_bytes()
    var id = request_id.as_str()
    var id_bytes = id.as_bytes()
    var message = List[UInt8]()
    for i in range(len(context_bytes)):
        message.append(context_bytes[i])
    message.append(0)
    for i in range(len(id_bytes)):
        message.append(id_bytes[i])
    message.append(0)
    for i in range(len(nonce)):
        message.append(nonce[i])
    return message^
