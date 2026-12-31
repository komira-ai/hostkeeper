# =============================================================================
# fakes_coordinator.mojo -- the in-memory coordinator the enroller is driven
# with, the wall clock that records who reads it, the shared event log, and the
# constants of the tests' world.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/support.rs, lines 44-52 and
# 260-590: the `Coordinator` behind its `Handle`, the `Wall` and `FakeWall`, the
# constants. The coordinator follows the enrollment contract: it keeps one row
# per request key, gives each nonce once, checks a signed poll against the
# request key, and issues certificates from a test CA.
#
# A fake is a handle: its copies share one state behind an `ArcPointer`, so a
# test keeps one and hands the other to the enroller. Where Rust gives the
# coordinator closures, Mojo has data: the `issue` closure is an `IssueSpec`, the
# `on_enroll` closure is the log and gate the coordinator writes `Enroll` to and
# the `probe_pki` directory whose pending key it reads at each `Enroll`
# (`KeyProbe`), and the Rust public fields are methods.
#
# `FakeWall` and `EventLog` live here, and `fakes` re-exports them, because the
# coordinator reads the wall clock and Mojo has no cyclic imports.
# =============================================================================

from std.memory import ArcPointer

from crypto.cert import csr_parse
from encoding import pem_encode
from sync import SpinMutex

from hostkeeper_enrollment import Ca, CaError, Certificate, HOST_VALIDITY_SECS, HostId as CaHostId, P256Key, UnixClock
from hostkeeper_steps._sys import lstat, read_file, join

from hostkeeper_enroll.testcerts import (
    CertSpec,
    HOST_ROLE_URI,
    T0,
    TAMPER_NONE,
    TAMPER_OUTER_ALGORITHM,
    TAMPER_SIGNATURE_AS_SET,
    TestCa,
    WEEK,
    tampered,
)

from hostkeeper_enroll._certs import pem_certificates, window
from hostkeeper_enroll.key import HostKey
from hostkeeper_enroll.store_types import FaultGate
from hostkeeper_enroll.validity import Site, WallClock
from hostkeeper_enroll.wire import (
    CoordinatorEnroll,
    EnrollAnswer,
    EnrollRequest,
    EnrollState,
    HostId,
    Issued,
    Poll,
    PollAnswer,
    Reason,
    RenewAnswer,
    RenewRequest,
    RequestId,
    TransportError,
)
from crypto.cert import x509_parse_certificate

comptime HOST = "web-1"
"""The host id the tests' operator approves."""

comptime IMAGE = "image-1"
"""The image the tests' enrollers send."""


struct _LogState(Movable):
    var lock: SpinMutex
    var items: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.items = List[String]()


struct EventLog(Copyable, Movable):
    """What a test saw, in order, shared by every copy of the handle."""

    var _state: ArcPointer[_LogState]

    def __init__(out self):
        self._state = ArcPointer[_LogState](_LogState())

    def add(self, text: String):
        """Appends `text`."""
        self._state[].lock.lock()
        self._state[].items.append(text.copy())
        self._state[].lock.unlock()

    def entries(self) -> List[String]:
        """Everything added, in order."""
        self._state[].lock.lock()
        var out = self._state[].items.copy()
        self._state[].lock.unlock()
        return out^


struct _WallState(Movable):
    var lock: SpinMutex
    var now: UInt64
    var sites: List[String]

    def __init__(out self, now: UInt64):
        self.lock = SpinMutex()
        self.now = now
        self.sites = List[String]()


struct FakeWall(Copyable, Movable, UnixClock, WallClock):
    """The wall clock an enroller holds: a time that moves only when a test sets it, and the names of the sites that read
    it. It is also the `UnixClock` of a real CA, which issues from the same time."""

    var _state: ArcPointer[_WallState]

    def __init__(out self):
        self._state = ArcPointer[_WallState](_WallState(T0))

    def set(self, now: UInt64):
        """Moves the clock, and every copy of it."""
        self._state[].lock.lock()
        self._state[].now = now
        self._state[].lock.unlock()

    def peek(self) -> UInt64:
        """The time, read by no site."""
        self._state[].lock.lock()
        var now = self._state[].now
        self._state[].lock.unlock()
        return now

    def sites(self) -> List[String]:
        """The name of every site that read the clock, in order."""
        self._state[].lock.lock()
        var out = self._state[].sites.copy()
        self._state[].lock.unlock()
        return out^

    def now_unix_secs(self, site: Site) -> UInt64:
        self._state[].lock.lock()
        self._state[].sites.append(site.name())
        var now = self._state[].now
        self._state[].lock.unlock()
        return now

    def now_unix(self) -> UInt64:
        return self.peek()


struct Op(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """One call of the enrollment API, for a failure injected at it."""

    comptime ENROLL = Op(0)
    comptime UNSIGNED_POLL = Op(1)
    comptime SIGNED_POLL = Op(2)
    comptime RENEW = Op(3)

    var _id: Int

    def __init__(out self, id: Int):
        self._id = id

    def name(self) -> String:
        """The Rust `Debug` name: `Enroll`, `UnsignedPoll`, `SignedPoll`, `Renew`."""
        if self._id == 0:
            return "Enroll"
        if self._id == 1:
            return "UnsignedPoll"
        if self._id == 2:
            return "SignedPoll"
        return "Renew"

    def __eq__(self, other: Self) -> Bool:
        return self._id == other._id

    def __ne__(self, other: Self) -> Bool:
        return self._id != other._id


struct Row(Copyable, Movable):
    """One request the coordinator holds."""

    comptime PENDING: Int = 0
    comptime APPROVED: Int = 1
    """Approved as the host id in `detail`."""
    comptime DENIED: Int = 2
    """Denied with the reason in `detail`."""

    var id: RequestId
    var spki_der: List[UInt8]
    var state: Int
    var detail: String
    var renewal_of: Optional[HostId]
    var issued: Optional[Issued]

    def __init__(out self, id: RequestId, var spki_der: List[UInt8], renewal_of: Optional[HostId]):
        self.id = id
        self.spki_der = spki_der^
        self.state = Self.PENDING
        self.detail = String()
        self.renewal_of = renewal_of.copy()
        self.issued = Optional[Issued]()


struct IssueSpec(Copyable, Movable):
    """What the coordinator issues, in place of what its CA's profile says: the data form of the Rust `issue` closure. The
    default is the profile: a seven-day certificate from now for the request's key, subject `host:<id>`, the host-role
    URI and the host id as a DNS name, client authentication, and the CA as the bundle."""

    comptime NO_TAMPER: Int = TAMPER_NONE
    comptime SIGNATURE_AS_SET: Int = TAMPER_SIGNATURE_AS_SET
    """The DER SEQUENCE tag of the signature becomes a SET: not an ECDSA signature."""
    comptime OUTER_ALGORITHM_SHA384: Int = TAMPER_OUTER_ALGORITHM
    """The last byte of the outer algorithm field becomes the SHA-384 one, and the signature still verifies."""

    var host_id: Optional[String]
    """The host id the answer names, instead of the approved one."""
    var cert: Optional[CertSpec]
    """The certificate to sign for the key, instead of the profile's."""
    var cert_pem: Optional[String]
    """A certificate to send as it is."""
    var bundle: List[String]
    """The PEMs of the CA bundle, in order; empty is the CA's own."""
    var tamper: Int
    """One of the `tamper` constants, applied to the certificate before it is sent."""
    var spki: Optional[List[UInt8]]
    """Certify this key instead of the request's."""
    var age: UInt64
    """The certificate starts this many seconds before now."""

    def __init__(out self):
        self.host_id = Optional[String]()
        self.cert = Optional[CertSpec]()
        self.cert_pem = Optional[String]()
        self.bundle = List[String]()
        self.tamper = Self.NO_TAMPER
        self.spki = Optional[List[UInt8]]()
        self.age = 0


struct KeyProbe(Copyable, Movable):
    """What the coordinator found of the pending key at an `Enroll`, when its pki directory was named by `set_probe_pki`:
    the key file's mode, the pending directory's mode, and whether the key on disk is the key of the request."""

    var key_mode: Int
    var dir_mode: Int
    var matches_request: Bool

    def __init__(out self, key_mode: Int, dir_mode: Int, matches_request: Bool):
        self.key_mode = key_mode
        self.dir_mode = dir_mode
        self.matches_request = matches_request


def contract_poll_message(request_id: RequestId, nonce: Span[UInt8, _]) -> List[UInt8]:
    """The bytes a poll signs, built here from the contract's literal bytes rather than with the crate's `poll_message`,
    so a change to one side is caught by the other."""
    var message = List[UInt8]()
    var context = "hostkeeper-enroll-poll-v1".as_bytes()
    for i in range(len(context)):
        message.append(context[i])
    message.append(0)
    var id = request_id.as_str()
    var digits = id.as_bytes()
    for i in range(len(digits)):
        message.append(digits[i])
    message.append(0)
    for i in range(len(nonce)):
        message.append(nonce[i])
    return message^


def csr_spki(csr_der: Span[UInt8, _]) raises TransportError -> List[UInt8]:
    """The DER SubjectPublicKeyInfo of a PKCS#10 request, after checking that the request is signed by its own key."""
    try:
        return csr_parse(csr_der).public_key_der.copy()
    except e:
        raise TransportError("not a PKCS#10 request signed by its key: " + String(e))


def not_after_of(pem: String) -> UInt64:
    """The `not_after` of a PEM certificate, 0 when it does not parse."""
    try:
        var certs = pem_certificates(pem)
        var cert = x509_parse_certificate(Span(certs[0]))
        return window(cert)[1]
    except:
        return 0


struct _Coord(Movable):
    var ca: TestCa
    var real_ca: Optional[Ca[FakeWall]]
    var real_serial: UInt64
    var presented: List[UInt8]
    var wall: FakeWall
    var enrolls: List[EnrollRequest]
    var polls: List[Poll]
    var renews: List[RenewRequest]
    var rows: List[Row]
    var nonces: List[List[UInt8]]
    var next_nonce: UInt64
    var nonce_len: Int
    var down: Optional[String]
    var lose_reply: Optional[Op]
    var answer_id: Optional[RequestId]
    var unsigned_answer: Optional[PollAnswer]
    var signed_answer: Optional[PollAnswer]
    var renew_refusal: Optional[Reason]
    var issue: Optional[IssueSpec]
    var nonce_approves: Optional[String]
    var probe_pki: Optional[String]
    var probes: List[KeyProbe]
    var log: Optional[EventLog]
    var gate: Optional[FaultGate]

    def __init__(out self, var ca: TestCa, var wall: FakeWall):
        self.presented = ca.der.copy()
        self.ca = ca^
        self.real_ca = Optional[Ca[FakeWall]]()
        self.real_serial = 1
        self.wall = wall^
        self.enrolls = List[EnrollRequest]()
        self.polls = List[Poll]()
        self.renews = List[RenewRequest]()
        self.rows = List[Row]()
        self.nonces = List[List[UInt8]]()
        self.next_nonce = 0
        self.nonce_len = 32
        self.down = Optional[String]()
        self.lose_reply = Optional[Op]()
        self.answer_id = Optional[RequestId]()
        self.unsigned_answer = Optional[PollAnswer]()
        self.signed_answer = Optional[PollAnswer]()
        self.renew_refusal = Optional[Reason]()
        self.issue = Optional[IssueSpec]()
        self.nonce_approves = Optional[String]()
        self.probe_pki = Optional[String]()
        self.probes = List[KeyProbe]()
        self.log = Optional[EventLog]()
        self.gate = Optional[FaultGate]()


struct FakeCoordinator(CoordinatorEnroll, Copyable, Movable):
    """The in-memory coordinator: a handle whose copies share the requests it holds and everything a test sets. Its
    public fields in Rust are methods here."""

    var _state: ArcPointer[_Coord]

    def __init__(out self, var ca: TestCa, var wall: FakeWall):
        self._state = ArcPointer[_Coord](_Coord(ca^, wall^))

    # ---- what a test sets ----------------------------------------------------------------------------------------

    def approve(self, host_id: String):
        """Approves every pending request as `host_id`."""
        for i in range(len(self._state[].rows)):
            if self._state[].rows[i].state == Row.PENDING:
                self._state[].rows[i].state = Row.APPROVED
                self._state[].rows[i].detail = host_id.copy()

    def deny(self, reason: String):
        """Denies every pending request with `reason`."""
        for i in range(len(self._state[].rows)):
            if self._state[].rows[i].state == Row.PENDING:
                self._state[].rows[i].state = Row.DENIED
                self._state[].rows[i].detail = reason.copy()

    def set_down(self, why: Optional[String]):
        """Every call fails with this transport error, before anything is done."""
        self._state[].down = why.copy()

    def lose_reply(self, op: Optional[Op]):
        """The next call of this operation does its work and then loses its reply."""
        self._state[].lose_reply = op

    def set_nonce_len(self, length: Int):
        """The length of the nonces it gives."""
        self._state[].nonce_len = length

    def set_answer_id(self, id: Optional[RequestId]):
        """Answers `Enroll` with this request id instead of the request's."""
        self._state[].answer_id = id

    def set_unsigned_answer(self, answer: Optional[PollAnswer]):
        """Answers an unsigned poll with this instead of a nonce."""
        self._state[].unsigned_answer = answer.copy()

    def set_signed_answer(self, answer: Optional[PollAnswer]):
        """Answers a signed poll with this, once its signature checked."""
        self._state[].signed_answer = answer.copy()

    def set_renew_refusal(self, reason: Optional[Reason]):
        """Refuses `Renew` with this reason."""
        self._state[].renew_refusal = reason

    def set_issue(self, issue: Optional[IssueSpec]):
        """Makes the certificates as `issue` says; the CA's profile when `None`."""
        self._state[].issue = issue.copy()

    def set_nonce_approves(self, host_id: Optional[String]):
        """Approves a pending request whose `Enroll` carries a Mac nonce as this host id, and answers it decided, as the
        coordinator's Mac path does when its conditions hold."""
        self._state[].nonce_approves = host_id.copy()

    def set_presented(self, der: List[UInt8]):
        """The CA certificate (DER) presented on connection."""
        self._state[].presented = der.copy()

    def set_probe_pki(self, root: Optional[String]):
        """At each `Enroll`, read the pending key of this pki directory and record a `KeyProbe`."""
        self._state[].probe_pki = root.copy()

    def set_log(self, log: Optional[EventLog]):
        """Add `Enroll` to this log at each `Enroll`, before it is answered."""
        if log:
            self._state[].log = Optional[EventLog](log.value().copy())
        else:
            self._state[].log = Optional[EventLog]()

    def set_gate(self, gate: Optional[FaultGate]):
        """Record `Enroll` in this gate's crossings at each `Enroll`, before it is answered."""
        if gate:
            self._state[].gate = Optional[FaultGate](gate.value().copy())
        else:
            self._state[].gate = Optional[FaultGate]()

    def use_real_ca(self) raises CaError -> List[UInt8]:
        """Issues from a real CA of the coordinator's own package, made at the wall clock's time, from now on; presents its
        certificate. Returns that certificate (DER), the one the daemon config pins."""
        var wall = self._state[].wall.copy()
        var ca = Ca[FakeWall].make(wall^)
        var der = ca.bundle().certificate_der()
        self._state[].presented = der.copy()
        self._state[].real_ca = Optional[Ca[FakeWall]](ca^)
        return der^

    # ---- what a test reads ---------------------------------------------------------------------------------------

    def ca_der(self) -> List[UInt8]:
        """The certificate (DER) of the CA that issues, the test CA or the real one."""
        if self._state[].real_ca:
            return self._state[].real_ca.value().bundle().certificate_der()
        return self._state[].ca.der.copy()

    def test_ca(self) -> TestCa:
        """The test CA the coordinator holds (what a host of the pinned CA is signed by)."""
        return self._state[].ca.copy()

    def ca_pem(self) -> String:
        """The certificate of the test CA, PEM."""
        return self._state[].ca.pem.copy()

    def enrolls(self) -> List[EnrollRequest]:
        return self._state[].enrolls.copy()

    def polls(self) -> List[Poll]:
        return self._state[].polls.copy()

    def renews(self) -> List[RenewRequest]:
        return self._state[].renews.copy()

    def rows(self) -> List[Row]:
        """Every request, ordered by request id."""
        return self._state[].rows.copy()

    def probes(self) -> List[KeyProbe]:
        """What each `Enroll` found of the pending key."""
        return self._state[].probes.copy()

    def issued_for(self, spki_der: List[UInt8], host_id: String) raises TransportError -> Issued:
        """What the coordinator would issue now for the key `spki_der` to `host_id`: its profile, or the `IssueSpec` set."""
        return self._issue(spki_der, host_id)

    def add_approved(self, var spki_der: List[UInt8], host_id: String, var issued: Issued):
        """Makes the coordinator know the key `spki_der` as the approved `host_id`, which was issued `issued`: a host
        enrolled by hand."""
        var id = RequestId.of_spki(Span(spki_der))
        var row = Row(id, spki_der^, Optional[HostId]())
        row.state = Row.APPROVED
        row.detail = host_id.copy()
        row.issued = Optional[Issued](issued^)
        _ = self._insert_row(row^)

    # ---- the port ------------------------------------------------------------------------------------------------

    def _up(self) raises TransportError:
        if self._state[].down:
            raise TransportError(self._state[].down.value())

    def _lost(mut self, op: Op) raises TransportError:
        """Raises the loss of the reply to `op` when a test asked for it, once."""
        if self._state[].lose_reply and self._state[].lose_reply.value() == op:
            self._state[].lose_reply = Optional[Op]()
            raise TransportError("the reply to " + op.name() + " was lost")

    def _row_at(self, id: RequestId) -> Int:
        for i in range(len(self._state[].rows)):
            if self._state[].rows[i].id == id:
                return i
        return -1

    def _issue(self, spki_der: List[UInt8], host_id: String) raises TransportError -> Issued:
        """The certificate the coordinator issues for the key `spki_der` to `host_id`."""
        var now = self._state[].wall.peek()
        if self._state[].real_ca:
            return self._issue_real(spki_der, host_id)
        var spec = IssueSpec()
        if self._state[].issue:
            spec = self._state[].issue.value().copy()
        var named = host_id.copy()
        if spec.host_id:
            named = spec.host_id.value().copy()
        var cert_pem: String
        if spec.cert_pem:
            cert_pem = spec.cert_pem.value().copy()
        else:
            var spki = spki_der.copy()
            if spec.spki:
                spki = spec.spki.value().copy()
            var start = now - spec.age
            try:
                if spec.cert:
                    var made = spec.cert.value().copy()
                    made.now = start
                    cert_pem = self._state[].ca.leaf(Span(spki), made)
                else:
                    cert_pem = self._state[].ca.proper(Span(spki), host_id, start)
            except e:
                raise TransportError("the fake coordinator cannot sign: " + String(e))
        if spec.tamper != IssueSpec.NO_TAMPER:
            try:
                var certs = pem_certificates(cert_pem)
                var altered = tampered(Span(certs[0]), spec.tamper)
                cert_pem = pem_encode("CERTIFICATE", Span(altered))
            except e:
                raise TransportError("the fake coordinator cannot alter: " + String(e))
        var bundle = String()
        if len(spec.bundle) == 0:
            bundle = self._state[].ca.pem.copy()
        else:
            for i in range(len(spec.bundle)):
                bundle += spec.bundle[i]
        return Issued(named^, cert_pem^, bundle^)

    def _issue_real(self, spki_der: List[UInt8], host_id: String) raises TransportError -> Issued:
        var key: P256Key
        try:
            key = P256Key.from_spki(Span(spki_der))
        except e:
            raise TransportError("the real CA cannot issue: " + String(e))
        var id: CaHostId
        try:
            id = CaHostId.parse(host_id)
        except e:
            raise TransportError("the real CA cannot issue: " + String(e))
        self._state[].real_serial += 1
        ref ca = self._state[].real_ca.value()
        var certificate: Certificate
        try:
            certificate = ca.issue_host(id, key, HOST_VALIDITY_SECS, self._state[].real_serial)
        except e:
            raise TransportError("the real CA cannot issue: " + String(e))
        try:
            var cert_pem = pem_encode("CERTIFICATE", Span(certificate.der))
            var bundle = pem_encode("CERTIFICATE", Span(ca.bundle().certificate_der()))
            return Issued(host_id.copy(), cert_pem^, bundle^)
        except e:
            raise TransportError("the real CA cannot issue: " + String(e))

    def presented_ca_der(mut self) raises TransportError -> List[UInt8]:
        self._up()
        return self._state[].presented.copy()

    def _probe(self, root: String, request: EnrollRequest) raises TransportError:
        """Records what the pending key looks like on disk."""
        var key_path = join(join(root, "pending"), "key")
        var key_mode = -1
        var dir_mode = -1
        var matches = False
        try:
            var key_stat = lstat(key_path)
            var dir_stat = lstat(join(root, "pending"))
            if key_stat:
                key_mode = key_stat.value().mode & 0o777
            if dir_stat:
                dir_mode = dir_stat.value().mode & 0o777
            var der = read_file(key_path)
            try:
                var key = HostKey.from_pkcs8(Span(der))
                try:
                    matches = key.spki_der() == csr_spki(Span(request.csr_der))
                except:
                    pass
            except:
                pass
        except:
            pass
        self._state[].probes.append(KeyProbe(key_mode, dir_mode, matches))

    def enroll(mut self, request: EnrollRequest) raises TransportError -> EnrollAnswer:
        self._up()
        self._state[].enrolls.append(request.copy())
        if self._state[].log:
            self._state[].log.value().add("Enroll")
        if self._state[].gate:
            self._state[].gate.value().record("Enroll")
        if self._state[].probe_pki:
            self._probe(self._state[].probe_pki.value(), request)
        var now = self._state[].wall.peek()
        var spki_der = csr_spki(Span(request.csr_der))
        var id = RequestId.of_spki(Span(spki_der))
        var at = self._row_at(id)
        if at < 0:
            at = self._insert_row(Row(id, spki_der^, Optional[HostId]()))
        # A return (`renewal_of`) opens a new episode only when the certificate last issued for the key has expired; a
        # repost within an episode keeps its approval.
        var expired = False
        if self._state[].rows[at].issued:
            expired = not_after_of(self._state[].rows[at].issued.value().cert_pem) < now
        if request.renewal_of and expired:
            self._state[].rows[at].state = Row.PENDING
            self._state[].rows[at].detail = String()
            self._state[].rows[at].issued = Optional[Issued]()
            self._state[].rows[at].renewal_of = request.renewal_of.copy()
        if (
            self._state[].nonce_approves
            and request.mac_nonce
            and self._state[].rows[at].state == Row.PENDING
        ):
            self._state[].rows[at].state = Row.APPROVED
            self._state[].rows[at].detail = self._state[].nonce_approves.value().copy()
        var state = EnrollState.pending()
        if self._state[].rows[at].state == Row.APPROVED:
            state = EnrollState.decided()
        elif self._state[].rows[at].state == Row.DENIED:
            var token = Reason.new(self._state[].rows[at].detail)
            if not token:
                raise TransportError("the fake holds a denial that is not a reason token")
            state = EnrollState.denied(token.value())
        var answered = id
        if self._state[].answer_id:
            answered = self._state[].answer_id.value()
        self._lost(Op.ENROLL)
        return EnrollAnswer(answered, state^)

    def _insert_row(self, var row: Row) -> Int:
        """Adds `row` where its id keeps the rows ordered; returns its position."""
        var at = len(self._state[].rows)
        for i in range(len(self._state[].rows)):
            if row.id < self._state[].rows[i].id:
                at = i
                break
        self._state[].rows.insert(at, row^)
        return at

    def poll(mut self, poll: Poll) raises TransportError -> PollAnswer:
        self._up()
        self._state[].polls.append(poll.copy())
        if len(poll.signature) == 0:
            if self._state[].unsigned_answer:
                return self._state[].unsigned_answer.value().copy()
            self._state[].next_nonce += 1
            var counter = List[UInt8]()
            var value = self._state[].next_nonce
            for i in range(8):
                counter.append(UInt8((value >> UInt64(8 * (7 - i))) & 0xFF))
            var nonce = List[UInt8]()
            for i in range(self._state[].nonce_len):
                nonce.append(counter[i % 8])
            self._state[].nonces.append(nonce.copy())
            self._lost(Op.UNSIGNED_POLL)
            return PollAnswer.challenge(nonce^)
        var found = -1
        for i in range(len(self._state[].nonces)):
            if self._state[].nonces[i] == poll.nonce:
                found = i
                break
        if found < 0:
            raise TransportError("a nonce this coordinator did not give, or gave once")
        _ = self._state[].nonces.pop(found)
        var at = self._row_at(poll.request_id)
        if at < 0:
            raise TransportError("no such request")
        var spki_der = self._state[].rows[at].spki_der.copy()
        var verified = False
        try:
            var key = P256Key.from_spki(Span(spki_der))
            var message = contract_poll_message(poll.request_id, Span(poll.nonce))
            verified = key.verify(Span(message), Span(poll.signature))
        except:
            verified = False
        if not verified:
            raise TransportError("the poll is not signed by the request key")
        if self._state[].signed_answer:
            return self._state[].signed_answer.value().copy()
        var answer: PollAnswer
        var state = self._state[].rows[at].state
        if state == Row.PENDING:
            answer = PollAnswer.pending()
        elif state == Row.DENIED:
            var token = Reason.new(self._state[].rows[at].detail)
            if not token:
                raise TransportError("the fake holds a denial that is not a reason token")
            answer = PollAnswer.denied(token.value())
        else:
            var issued: Issued
            if self._state[].rows[at].issued:
                issued = self._state[].rows[at].issued.value().copy()
            else:
                issued = self._issue(spki_der, self._state[].rows[at].detail)
            self._state[].rows[at].issued = Optional[Issued](issued.copy())
            answer = PollAnswer.issued(issued^)
        self._lost(Op.SIGNED_POLL)
        return answer^

    def renew(mut self, request: RenewRequest) raises TransportError -> RenewAnswer:
        self._up()
        self._state[].renews.append(request.copy())
        var enrolled = List[UInt8]()
        var known = False
        for i in range(len(self._state[].rows)):
            ref row = self._state[].rows[i]
            if row.state == Row.APPROVED and row.detail == request.host_id.as_str():
                enrolled = row.spki_der.copy()
                known = True
                break
        if not known:
            raise TransportError("no such host")
        if csr_spki(Span(request.csr_der)) != enrolled:
            raise TransportError("not signed by the enrolled key")
        if self._state[].renew_refusal:
            return RenewAnswer.refused(self._state[].renew_refusal.value())
        var issued = self._issue(enrolled, request.host_id.as_str())
        self._lost(Op.RENEW)
        return RenewAnswer.issued(issued^)
