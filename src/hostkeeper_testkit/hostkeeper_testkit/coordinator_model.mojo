# =============================================================================
# coordinator_model.mojo -- the stand-in coordinator's logic, with no network and no thread.
# =============================================================================
#
# The port of the `Coordinator` and its `Handle` of crates/hostkeeper-enroll/tests/enroll/support.rs (the enrollment
# logic: rows made once per key, the operator's approval and denial, challenges and signed polls, one issuance per
# approval, renewals) and of the `Double` of crates/hostkeeper-enroll/src/grpc/server.rs (the scripts, the record and the
# defaults of a well-behaved coordinator), over the proto messages: the gRPC stand-in (`grpc_stand_in`) decodes a request,
# calls the method of its RPC here and encodes the answer or the status, and a test calls the same methods in process.
#
# A `CoordinatorModel` is a handle: its copies share one state behind a spin lock, so the test that approves a request and
# the server that answers its polls act on the same rows. Every method takes the lock and gives it back on every path (a
# refusal is caught while the lock is held and raised after it is released).
#
# Two modes. `CoordinatorModel(pki)` is the logic of the Rust test coordinator (checks the CSR, keeps rows, issues certificates from the
# pki's CA). `CoordinatorModel.double(pki)` answers the fixed defaults of the Rust gRPC double and checks nothing, because
# the tests of the gRPC client assert exactly those answers. In both, scripts are answered first, in call order, and the
# record holds every call.
#
# No client certificate is visible here (the gRPC route of the stand-in checks none), so a `Renew` finds its host by the key
# of its CSR, where the Rust test coordinator found it by the host id its request carried.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from connect import (
    GRPC_STATUS_FAILED_PRECONDITION,
    GRPC_STATUS_INTERNAL,
    GRPC_STATUS_INVALID_ARGUMENT,
    GRPC_STATUS_NOT_FOUND,
    GRPC_STATUS_RESOURCE_EXHAUSTED,
    GRPC_STATUS_UNAUTHENTICATED,
    GRPC_STATUS_UNAVAILABLE,
)
from crypto.cert import DerTime, der_parse_tlv, x509_parse_certificate

from hostkeeper_enrollment import (
    BadName,
    Certificate,
    CsrDefect,
    HOST_VALIDITY_SECS,
    HostId,
    KeyHash,
    P256Key,
    ProfileError,
    check_request,
)
from hostkeeper_proto.agent import (
    EnrollRequest,
    EnrollResponse,
    EnrollState,
    HeartbeatRequest,
    HeartbeatResponse,
    HostFacts,
    HostPrerequisites,
    OperatorKeys,
    Order,
    PollRequest,
    PollResponse,
    PollState,
    RenewRequest,
    RenewResponse,
    RepositorySet,
    SshAccess,
    VerdictAck,
)
from hostkeeper_testkit.p256_sign import poll_message
from hostkeeper_testkit.tls_pki import TestPki

comptime RPC_HEARTBEAT: Int = 0
"""The `Heartbeat` RPC."""
comptime RPC_ENROLL: Int = 1
"""The `Enroll` RPC."""
comptime RPC_POLL: Int = 2
"""The `Poll` RPC; as a target of `lose_reply_of`, the unsigned poll."""
comptime RPC_RENEW: Int = 3
"""The `Renew` RPC."""
comptime RPC_POLL_SIGNED: Int = 4
"""A target of `lose_reply_of` only: the signed poll. `calls()` records both polls as `RPC_POLL`."""


def rpc_name(rpc: Int) -> String:
    """The name the Rust test support gives the call of `rpc` in the text of a lost reply."""
    if rpc == RPC_HEARTBEAT:
        return String("Heartbeat")
    if rpc == RPC_ENROLL:
        return String("Enroll")
    if rpc == RPC_POLL:
        return String("UnsignedPoll")
    if rpc == RPC_RENEW:
        return String("Renew")
    return String("SignedPoll")


struct Refusal(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A status the coordinator answers: the gRPC code and the message, which for a coordinator's own refusal is one token
    (the agent proto's `CoordinatorRefusal`)."""

    var code: UInt8
    """The gRPC status code."""
    var message: String
    """The message the client reads after `[grpc:<code>] `."""

    def __init__(out self, code: UInt8, message: String):
        self.code = code
        self.message = message.copy()

    @staticmethod
    def bad_csr() -> Self:
        """The CSR does not parse, is over the cap or is not signed by its own key."""
        return Self(GRPC_STATUS_INVALID_ARGUMENT, String("bad_csr"))

    @staticmethod
    def key_not_p256() -> Self:
        """The key of the CSR is not an ECDSA P-256 key."""
        return Self(GRPC_STATUS_INVALID_ARGUMENT, String("key_not_p256"))

    @staticmethod
    def pending_full() -> Self:
        """An `Enroll` of a new request while the pending queue is full."""
        return Self(GRPC_STATUS_RESOURCE_EXHAUSTED, String("pending_full"))

    @staticmethod
    def unknown_request() -> Self:
        """A `Poll` for a request id the coordinator holds no request for."""
        return Self(GRPC_STATUS_NOT_FOUND, String("unknown_request"))

    @staticmethod
    def bad_signature() -> Self:
        """A signed `Poll` whose signature does not verify, or whose nonce was not given or was used."""
        return Self(GRPC_STATUS_UNAUTHENTICATED, String("bad_signature"))

    @staticmethod
    def renewal_not_allowed() -> Self:
        """A `Renew` whose CSR is not for the key of an enrolled host."""
        return Self(GRPC_STATUS_FAILED_PRECONDITION, String("renewal_not_allowed"))

    @staticmethod
    def token(code: UInt8, message: String) -> Self:
        """A status of `code` with the message `message`."""
        return Self(code, message)

    @staticmethod
    def lost(rpc: String) -> Self:
        """The reply to the call `rpc` was lost: the status a client reads as a failure of the transport."""
        return Self(GRPC_STATUS_UNAVAILABLE, String("the reply to ") + rpc + " was lost")

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code and self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message, " (status ", Int(self.code), ")")


struct Scripted[T: Copyable & Deinitable](Copyable, Movable):
    """One scripted answer: a message, or a status."""

    var message: Optional[Self.T]
    """The message answered, when it is one."""
    var refusal: Optional[Refusal]
    """The status answered, when it is one."""

    def __init__(out self, var message: Optional[Self.T], var refusal: Optional[Refusal]):
        self.message = message^
        self.refusal = refusal^

    @staticmethod
    def answer(var message: Self.T) -> Self:
        """An answer that is the message `message`."""
        return Self(Optional[Self.T](message^), Optional[Refusal]())

    @staticmethod
    def status(var refusal: Refusal) -> Self:
        """An answer that is the status `refusal`."""
        return Self(Optional[Self.T](), Optional[Refusal](refusal^))


struct Call(Copyable, Movable):
    """One request the coordinator received: the RPC, and the request in the field of its kind. Both polls are `RPC_POLL`."""

    var rpc: Int
    var heartbeat: Optional[HeartbeatRequest]
    var enroll: Optional[EnrollRequest]
    var poll: Optional[PollRequest]
    var renew: Optional[RenewRequest]

    def __init__(
        out self,
        rpc: Int,
        var heartbeat: Optional[HeartbeatRequest],
        var enroll: Optional[EnrollRequest],
        var poll: Optional[PollRequest],
        var renew: Optional[RenewRequest],
    ):
        self.rpc = rpc
        self.heartbeat = heartbeat^
        self.enroll = enroll^
        self.poll = poll^
        self.renew = renew^

    @staticmethod
    def of_heartbeat(request: HeartbeatRequest) -> Self:
        return Self(
            RPC_HEARTBEAT,
            Optional[HeartbeatRequest](request.copy()),
            Optional[EnrollRequest](),
            Optional[PollRequest](),
            Optional[RenewRequest](),
        )

    @staticmethod
    def of_enroll(request: EnrollRequest) -> Self:
        return Self(
            RPC_ENROLL,
            Optional[HeartbeatRequest](),
            Optional[EnrollRequest](request.copy()),
            Optional[PollRequest](),
            Optional[RenewRequest](),
        )

    @staticmethod
    def of_poll(request: PollRequest) -> Self:
        return Self(
            RPC_POLL,
            Optional[HeartbeatRequest](),
            Optional[EnrollRequest](),
            Optional[PollRequest](request.copy()),
            Optional[RenewRequest](),
        )

    @staticmethod
    def of_renew(request: RenewRequest) -> Self:
        return Self(
            RPC_RENEW,
            Optional[HeartbeatRequest](),
            Optional[EnrollRequest](),
            Optional[PollRequest](),
            Optional[RenewRequest](request.copy()),
        )


comptime _PENDING: Int = 0
comptime _APPROVED: Int = 1
comptime _DENIED: Int = 2

comptime _DOUBLE_NONCE_BYTE: UInt8 = 9
comptime _DOUBLE_NONCE_LEN: Int = 32
comptime _DOUBLE_RENEWED = "a renewed certificate"
comptime _DOUBLE_BUNDLE = "a bundle"


def empty_heartbeat_response() -> HeartbeatResponse:
    """A heartbeat answer that carries nothing: no order, no feature, no data."""
    return HeartbeatResponse(
        Optional[Order](),
        List[String](),
        Dict[String, UInt64](),
        List[VerdictAck](),
        Optional[RepositorySet](),
        Optional[HostFacts](),
        Optional[OperatorKeys](),
        Optional[HostPrerequisites](),
        Optional[SshAccess](),
        List[String](),
    )


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def _csr_spki(csr_der: Span[UInt8, _]) -> List[UInt8]:
    """The SubjectPublicKeyInfo of a DER PKCS#10 request as it arrived (the third member of the request info); empty when
    the bytes are not DER of that shape."""
    var out = List[UInt8]()
    try:
        var top = der_parse_tlv(csr_der, 0)
        var info = der_parse_tlv(csr_der, top.value_pos)
        var pos = info.value_pos
        for _ in range(2):
            pos = der_parse_tlv(csr_der, pos).end_pos
        var end = der_parse_tlv(csr_der, pos).end_pos
        for i in range(pos, end):
            out.append(csr_der[i])
    except:
        return List[UInt8]()
    return out^


def request_id_of(csr_der: Span[UInt8, _]) raises ProfileError -> String:
    """The request id of the key a CSR is for: the SHA-256 of its SubjectPublicKeyInfo, in hex. Nothing else of the request
    is checked."""
    var spki = _csr_spki(csr_der)
    if len(spki) == 0:
        raise ProfileError.bad_csr(CsrDefect(CsrDefect.NOT_DER))
    return KeyHash.of_spki(Span(spki)).to_hex()


def _unix_of(t: DerTime) -> UInt64:
    """Unix seconds of a certificate time (days from the civil date, then the time of day)."""
    var y = Int(t.year)
    var m = Int(t.month)
    var d = Int(t.day)
    if m <= 2:
        y -= 1
    var era = y // 400
    var yoe = y - era * 400
    var mp = (m + 9) % 12
    var doy = (153 * mp + 2) // 5 + d - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    var days = era * 146097 + doe - 719468
    return UInt64(days * 86400 + Int(t.hour) * 3600 + Int(t.minute) * 60 + Int(t.second))


def _not_after_of(certificate_der: Span[UInt8, _]) -> UInt64:
    """The last second a certificate is valid; 0 when it does not parse."""
    try:
        return _unix_of(x509_parse_certificate(certificate_der).not_after)
    except:
        return 0


struct _Row(Copyable, Movable):
    """One request: its key, where the operator left it, and the certificate last issued for it."""

    var request_id: String
    var key: P256Key
    var state: Int
    var host_id: String
    var reason: String
    var issued: Optional[Certificate]

    def __init__(out self, request_id: String, var key: P256Key):
        self.request_id = request_id.copy()
        self.key = key^
        self.state = _PENDING
        self.host_id = String()
        self.reason = String()
        self.issued = Optional[Certificate]()


@fieldwise_init
struct _ScriptedIssue(Copyable, Movable):
    """Bytes the next issuance for `host_id` (any host, when empty) returns instead of the CA's certificate."""

    var der: List[UInt8]
    var host_id: String


struct _ModelState(Movable):
    var lock: SpinMutex
    var double: Bool
    var rows: List[_Row]
    var nonces: List[List[UInt8]]
    var next_nonce: UInt64
    var nonce_len: Int
    var pending_limit: Optional[Int]
    var lose: Int
    var answer_id: Optional[String]
    var unsigned_answer: Optional[PollResponse]
    var signed_answer: Optional[PollResponse]
    var renew_refusal: Optional[String]
    var approve_on_mac_nonce: Optional[String]
    var issues: List[_ScriptedIssue]
    var heartbeats: List[Scripted[HeartbeatResponse]]
    var enrolls: List[Scripted[EnrollResponse]]
    var polls: List[Scripted[PollResponse]]
    var renews: List[Scripted[RenewResponse]]
    var calls: List[Call]

    def __init__(out self, double: Bool):
        self.lock = SpinMutex()
        self.double = double
        self.rows = List[_Row]()
        self.nonces = List[List[UInt8]]()
        self.next_nonce = 0
        self.nonce_len = 32
        self.pending_limit = Optional[Int]()
        self.lose = -1
        self.answer_id = Optional[String]()
        self.unsigned_answer = Optional[PollResponse]()
        self.signed_answer = Optional[PollResponse]()
        self.renew_refusal = Optional[String]()
        self.approve_on_mac_nonce = Optional[String]()
        self.issues = List[_ScriptedIssue]()
        self.heartbeats = List[Scripted[HeartbeatResponse]]()
        self.enrolls = List[Scripted[EnrollResponse]]()
        self.polls = List[Scripted[PollResponse]]()
        self.renews = List[Scripted[RenewResponse]]()
        self.calls = List[Call]()

    def find(self, request_id: String) -> Int:
        for i in range(len(self.rows)):
            if self.rows[i].request_id == request_id:
                return i
        return -1

    def pending_count(self) -> Int:
        var n = 0
        for i in range(len(self.rows)):
            if self.rows[i].state == _PENDING:
                n += 1
        return n

    def lose_check(mut self, rpc: Int) raises Refusal:
        """Raises the loss of the reply to `rpc`, once, when a test asked for it; the work of the call is done."""
        if self.lose == rpc:
            self.lose = -1
            raise Refusal.lost(rpc_name(rpc))

    def ca_pem(self, pki: ArcPointer[TestPki]) raises Refusal -> String:
        """The CA's certificate as PEM, the bundle an answer carries."""
        try:
            return pki[].ca_pem()
        except e:
            raise Refusal.token(GRPC_STATUS_INTERNAL, String(e))

    def issue(mut self, pki: ArcPointer[TestPki], key: P256Key, host_id: String) raises Refusal -> Certificate:
        """A certificate for `key` as `host_id`: a scripted one when a test queued bytes, else the CA's."""
        for i in range(len(self.issues)):
            if self.issues[i].host_id.byte_length() == 0 or self.issues[i].host_id == host_id:
                var scripted = self.issues.pop(i)
                var not_after = _not_after_of(Span(scripted.der))
                return Certificate(scripted.der.copy(), UInt64(0), UInt64(0), not_after)
        var id: HostId
        try:
            id = HostId.parse(host_id)
        except e:
            raise Refusal.token(GRPC_STATUS_INTERNAL, String(e))
        var serial = pki[].issue_serial()
        try:
            return pki[].ca.issue_host(id, key, HOST_VALIDITY_SECS, serial)
        except e:
            raise Refusal.token(GRPC_STATUS_INTERNAL, String(e))

    def heartbeat(mut self, request: HeartbeatRequest) raises Refusal -> HeartbeatResponse:
        self.calls.append(Call.of_heartbeat(request))
        if len(self.heartbeats) > 0:
            var step = self.heartbeats.pop(0)
            if step.refusal:
                raise step.refusal.take()
            return step.message.take()
        return empty_heartbeat_response()

    def enroll(mut self, pki: ArcPointer[TestPki], request: EnrollRequest) raises Refusal -> EnrollResponse:
        self.calls.append(Call.of_enroll(request))
        if len(self.enrolls) > 0:
            var step = self.enrolls.pop(0)
            if step.refusal:
                raise step.refusal.take()
            return step.message.take()
        if self.double:
            try:
                return EnrollResponse(request_id_of(Span(request.csr_der)), EnrollState(EnrollState.ENROLL_STATE_PENDING))
            except:
                raise Refusal.bad_csr()
        var verified: P256Key
        try:
            verified = check_request(Span(request.csr_der)).key()
        except e:
            if e.token() == "key_not_p256":
                raise Refusal.key_not_p256()
            raise Refusal.bad_csr()
        var id = verified.key_hash().to_hex()
        var now = pki[].clock.now_unix()
        var at = self.find(id)
        if at < 0:
            if Bool(self.pending_limit) and self.pending_count() >= self.pending_limit.value():
                raise Refusal.pending_full()
            self.rows.append(_Row(id, verified^))
            at = len(self.rows) - 1
        # A return (`renewal_of`) opens a new episode only when the certificate last issued for the key has expired; a
        # repost within an episode keeps its approval.
        var expired = False
        if self.rows[at].issued:
            expired = self.rows[at].issued.value().not_after < now
        if request.renewal_of.byte_length() > 0 and expired:
            self.rows[at].state = _PENDING
            self.rows[at].issued = Optional[Certificate]()
        if Bool(self.approve_on_mac_nonce) and len(request.mac_nonce) > 0 and self.rows[at].state == _PENDING:
            self.rows[at].state = _APPROVED
            self.rows[at].host_id = self.approve_on_mac_nonce.value().copy()
        var state = EnrollState(EnrollState.ENROLL_STATE_UNSPECIFIED)
        if self.rows[at].state == _PENDING:
            state = EnrollState(EnrollState.ENROLL_STATE_PENDING)
        var answered = id.copy()
        if self.answer_id:
            answered = self.answer_id.value().copy()
        self.lose_check(RPC_ENROLL)
        return EnrollResponse(answered^, state)

    def _nonce(mut self) -> List[UInt8]:
        self.next_nonce += 1
        var out = List[UInt8]()
        for i in range(self.nonce_len):
            var shift = UInt64((7 - i % 8) * 8)
            out.append(UInt8((self.next_nonce >> shift) & 0xFF))
        self.nonces.append(out.copy())
        return out^

    def poll(mut self, pki: ArcPointer[TestPki], request: PollRequest) raises Refusal -> PollResponse:
        self.calls.append(Call.of_poll(request))
        if len(self.polls) > 0:
            var step = self.polls.pop(0)
            if step.refusal:
                raise step.refusal.take()
            return step.message.take()
        var signed = len(request.signature) > 0
        if self.double:
            if signed:
                return PollResponse(PollState(PollState.POLL_STATE_PENDING), List[UInt8](), String(), String(), List[UInt8]())
            var fixed = List[UInt8]()
            for _ in range(_DOUBLE_NONCE_LEN):
                fixed.append(_DOUBLE_NONCE_BYTE)
            return PollResponse(PollState(PollState.POLL_STATE_UNSPECIFIED), List[UInt8](), String(), String(), fixed^)
        if not signed:
            if self.unsigned_answer:
                return self.unsigned_answer.value().copy()
            var nonce = self._nonce()
            self.lose_check(RPC_POLL)
            return PollResponse(PollState(PollState.POLL_STATE_UNSPECIFIED), List[UInt8](), String(), String(), nonce^)
        var at = -1
        for i in range(len(self.nonces)):
            if self.nonces[i] == request.nonce:
                at = i
                break
        if at < 0:
            raise Refusal.bad_signature()
        _ = self.nonces.pop(at)
        var row = self.find(request.request_id)
        if row < 0:
            raise Refusal.unknown_request()
        var message = poll_message(request.request_id, Span(request.nonce))
        if not self.rows[row].key.verify(Span(message), Span(request.signature)):
            raise Refusal.bad_signature()
        if self.signed_answer:
            return self.signed_answer.value().copy()
        var answer = PollResponse(PollState(PollState.POLL_STATE_PENDING), List[UInt8](), String(), String(), List[UInt8]())
        if self.rows[row].state == _DENIED:
            answer.state = PollState(PollState.POLL_STATE_DENIED)
        elif self.rows[row].state == _APPROVED:
            if not self.rows[row].issued:
                var key = self.rows[row].key.copy()
                var host_id = self.rows[row].host_id.copy()
                self.rows[row].issued = Optional[Certificate](self.issue(pki, key, host_id))
            answer.state = PollState(PollState.POLL_STATE_ISSUED)
            answer.certificate_der = self.rows[row].issued.value().der.copy()
            answer.host_id = self.rows[row].host_id.copy()
            answer.ca_bundle_pem = self.ca_pem(pki)
        self.lose_check(RPC_POLL_SIGNED)
        return answer^

    def renew(mut self, pki: ArcPointer[TestPki], request: RenewRequest) raises Refusal -> RenewResponse:
        self.calls.append(Call.of_renew(request))
        if len(self.renews) > 0:
            var step = self.renews.pop(0)
            if step.refusal:
                raise step.refusal.take()
            return step.message.take()
        if self.double:
            return RenewResponse(_bytes_of(String(_DOUBLE_RENEWED)), String(_DOUBLE_BUNDLE))
        var key: P256Key
        try:
            key = check_request(Span(request.csr_der)).key()
        except e:
            if e.token() == "key_not_p256":
                raise Refusal.key_not_p256()
            raise Refusal.bad_csr()
        var at = -1
        for i in range(len(self.rows)):
            if self.rows[i].state == _APPROVED and self.rows[i].key == key:
                at = i
                break
        if at < 0:
            raise Refusal.renewal_not_allowed()
        if self.renew_refusal:
            raise Refusal.token(GRPC_STATUS_FAILED_PRECONDITION, self.renew_refusal.value())
        var host_id = self.rows[at].host_id.copy()
        var issued = self.issue(pki, key, host_id)
        self.lose_check(RPC_RENEW)
        return RenewResponse(issued.der.copy(), self.ca_pem(pki))


struct CoordinatorModel(Copyable, Movable):
    """The stand-in coordinator's enrollment logic, scripts and record. A handle: its copies share one state."""

    var _state: ArcPointer[_ModelState]
    var _pki: ArcPointer[TestPki]

    def __init__(out self, pki: ArcPointer[TestPki]):
        """The logic of the Rust test coordinator, issuing from the CA of `pki` and reading its clock: a nonce of 32 bytes
        and no limit on the pending requests."""
        self._state = ArcPointer[_ModelState](_ModelState(False))
        self._pki = pki.copy()

    @staticmethod
    def double(pki: ArcPointer[TestPki]) -> CoordinatorModel:
        """The defaults of the Rust gRPC test double and no logic: an `Enroll` is pending under the hash of the CSR's key
        with no check of the request, an unsigned `Poll` gives a nonce of 32 bytes of 9, a signed one is pending, a `Renew`
        answers the certificate `a renewed certificate` with the bundle `a bundle`, a `Heartbeat` answers nothing. Scripts and
        the record work as in the logic mode."""
        var model = CoordinatorModel(pki)
        model._state[].double = True
        return model^

    # -- the operator's side

    def approve(self, host_id: String) raises BadName:
        """Approves every pending request as `host_id`."""
        var id = HostId.parse(host_id)
        self._state[].lock.lock()
        for i in range(len(self._state[].rows)):
            if self._state[].rows[i].state == _PENDING:
                self._state[].rows[i].state = _APPROVED
                self._state[].rows[i].host_id = id.as_str()
        self._state[].lock.unlock()

    def deny(self, reason: String):
        """Denies every pending request with `reason`."""
        self._state[].lock.lock()
        for i in range(len(self._state[].rows)):
            if self._state[].rows[i].state == _PENDING:
                self._state[].rows[i].state = _DENIED
                self._state[].rows[i].reason = reason.copy()
        self._state[].lock.unlock()

    # -- scripts and knobs

    def script_heartbeat(self, var answer: Scripted[HeartbeatResponse]):
        """The next `Heartbeat` is answered with `answer`; scripts are consumed in call order."""
        self._state[].lock.lock()
        self._state[].heartbeats.append(answer^)
        self._state[].lock.unlock()

    def script_enroll(self, var answer: Scripted[EnrollResponse]):
        """The next `Enroll` is answered with `answer`."""
        self._state[].lock.lock()
        self._state[].enrolls.append(answer^)
        self._state[].lock.unlock()

    def script_poll(self, var answer: Scripted[PollResponse]):
        """The next `Poll` of either kind is answered with `answer`."""
        self._state[].lock.lock()
        self._state[].polls.append(answer^)
        self._state[].lock.unlock()

    def script_renew(self, var answer: Scripted[RenewResponse]):
        """The next `Renew` is answered with `answer`."""
        self._state[].lock.lock()
        self._state[].renews.append(answer^)
        self._state[].lock.unlock()

    def set_unsigned_poll_answer(self, var answer: Optional[PollResponse]):
        """Answers every unsigned poll with `answer` instead of a nonce, until it is set to none."""
        self._state[].lock.lock()
        self._state[].unsigned_answer = answer^
        self._state[].lock.unlock()

    def set_signed_poll_answer(self, var answer: Optional[PollResponse]):
        """Answers every signed poll with `answer` once its nonce, row and signature checked, until it is set to none."""
        self._state[].lock.lock()
        self._state[].signed_answer = answer^
        self._state[].lock.unlock()

    def set_answer_id(self, var request_id: Optional[String]):
        """Answers every `Enroll` with this request id instead of the key's, until it is set to none."""
        self._state[].lock.lock()
        self._state[].answer_id = request_id^
        self._state[].lock.unlock()

    def set_nonce_len(self, n: Int):
        """The length of the nonces given. The proto says 16 to 64; it is not clamped, so a test may break it."""
        self._state[].lock.lock()
        self._state[].nonce_len = n
        self._state[].lock.unlock()

    def set_pending_limit(self, var n: Optional[Int]):
        """An `Enroll` of a new request while `n` requests are pending is refused `pending_full`; the pending ones are kept."""
        self._state[].lock.lock()
        self._state[].pending_limit = n^
        self._state[].lock.unlock()

    def set_renew_refusal(self, var token: Optional[String]):
        """A `Renew` of an enrolled key is refused FAILED_PRECONDITION with this token, until it is set to none."""
        self._state[].lock.lock()
        self._state[].renew_refusal = token^
        self._state[].lock.unlock()

    def set_approve_on_mac_nonce(self, var host_id: Optional[String]):
        """An `Enroll` that carries a Mac nonce approves its pending request as this host id (and answers it decided)."""
        self._state[].lock.lock()
        self._state[].approve_on_mac_nonce = host_id^
        self._state[].lock.unlock()

    def lose_reply_of(self, rpc: Int):
        """The next call of `rpc` (`RPC_ENROLL`, `RPC_POLL` for the unsigned poll, `RPC_POLL_SIGNED`, `RPC_RENEW`) does its
        work and then answers that its reply was lost, once. A scripted or persistent answer is never lost."""
        self._state[].lock.lock()
        self._state[].lose = rpc
        self._state[].lock.unlock()

    def script_issue(self, var certificate_der: List[UInt8], host_id: String):
        """The next issuance for `host_id` (for any host, when it is empty) returns `certificate_der` instead of a
        certificate of the CA: the way a test hands the host a wrong certificate."""
        self._state[].lock.lock()
        self._state[].issues.append(_ScriptedIssue(certificate_der^, host_id.copy()))
        self._state[].lock.unlock()

    # -- the record

    def calls(self) -> List[Call]:
        """Every request received so far, in order."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def issued_for(self, request_id: String) -> Optional[List[UInt8]]:
        """The certificate (DER) last issued for the request `request_id`; none when there is none."""
        self._state[].lock.lock()
        var out = Optional[List[UInt8]]()
        var at = self._state[].find(request_id)
        if at >= 0 and Bool(self._state[].rows[at].issued):
            out = Optional[List[UInt8]](self._state[].rows[at].issued.value().der.copy())
        self._state[].lock.unlock()
        return out^

    # -- the RPCs

    def heartbeat(self, request: HeartbeatRequest) raises Refusal -> HeartbeatResponse:
        """The scripted answer, else an empty `HeartbeatResponse`."""
        self._state[].lock.lock()
        var answer = Optional[HeartbeatResponse]()
        var refusal = Optional[Refusal]()
        try:
            answer = Optional[HeartbeatResponse](self._state[].heartbeat(request))
        except e:
            refusal = Optional[Refusal](e)
        self._state[].lock.unlock()
        if refusal:
            raise refusal.take()
        return answer.take()

    def enroll(self, request: EnrollRequest) raises Refusal -> EnrollResponse:
        """Answers an `Enroll`: the scripted answer, else the logic of the mode."""
        self._state[].lock.lock()
        var answer = Optional[EnrollResponse]()
        var refusal = Optional[Refusal]()
        try:
            answer = Optional[EnrollResponse](self._state[].enroll(self._pki, request))
        except e:
            refusal = Optional[Refusal](e)
        self._state[].lock.unlock()
        if refusal:
            raise refusal.take()
        return answer.take()

    def poll(self, request: PollRequest) raises Refusal -> PollResponse:
        """Answers a `Poll`, unsigned (a challenge) or signed (its checks, then the state of its request)."""
        self._state[].lock.lock()
        var answer = Optional[PollResponse]()
        var refusal = Optional[Refusal]()
        try:
            answer = Optional[PollResponse](self._state[].poll(self._pki, request))
        except e:
            refusal = Optional[Refusal](e)
        self._state[].lock.unlock()
        if refusal:
            raise refusal.take()
        return answer.take()

    def renew(self, request: RenewRequest) raises Refusal -> RenewResponse:
        """Answers a `Renew`: a certificate for the key of an enrolled host."""
        self._state[].lock.lock()
        var answer = Optional[RenewResponse]()
        var refusal = Optional[Refusal]()
        try:
            answer = Optional[RenewResponse](self._state[].renew(self._pki, request))
        except e:
            refusal = Optional[Refusal](e)
        self._state[].lock.unlock()
        if refusal:
            raise refusal.take()
        return answer.take()
