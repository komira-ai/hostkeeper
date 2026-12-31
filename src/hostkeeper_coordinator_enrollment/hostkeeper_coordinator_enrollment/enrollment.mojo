# =============================================================================
# enrollment.mojo -- the coordinator's enrollment: the store, the CA, the clock, the poll nonces, and the calls of a host.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/mod.rs and rpc.rs (docs/design/hostkeeper-design.md, sections
# 4.4, 5.7, 6.1 and 8.8): how a host gets and keeps its certificate, and what the heartbeat path asks of the enrollment
# store. The CA and the store are `hostkeeper_enrollment`'s; this struct is the coordinator's side of them:
#
#   * `Enrollment`: the store, the CA, the clock, the poll nonces, the ops port it audits through and the request TTL of
#     one coordinator;
#   * `enroll`, `poll`, `renew` and `call`: `Enroll`, `Poll` and `Renew` of `hostkeeper.agent.v1.Coordinator` over the
#     protobuf messages, and `call`, which answers one encoded call from a peer, refusing a `Renew` without a client
#     certificate before its body is decoded (rpc.mojo holds `Method`, `MAX_MESSAGE_BYTES` and the decoding);
#   * the heartbeat path's marks: `report_live`, `note_heartbeat`, `note_serving`, `note_running`, `note_bmc`, `retire` and
#     the question `is_duplicate`; who a certificate names and whether its host is admitted are `identity_of` and
#     `admission_of` (identity.mojo), over this struct.
#
# The coordinator's own enrollment changes are audited through the `EnrollmentOps` port under the name `coordinator`: a new
# request (`enroll_requested`; a repost of a request is not one), a request's certificate issued for the first time
# (`enroll_issued`, once per request and round, as the store decides by a write that lands only on the request as read) and
# a renewal (`cert_renewed`). The entry names the host when there is one, and its reason holds the request id, the round and
# the serial: never the CSR, a key, a nonce or a signature. An audit that cannot be written is logged and never fails the
# call it records (`audit_to`).
#
# Differences from the Rust:
#   * Generic over the store's records `R`, the clock `C`, the ops port `O` and the random source `G`: Mojo has no trait
#     object. A call that changes something takes `mut self` (the Rust takes `&self` and locks); there are no threads in
#     this step.
#   * No server certificate file, no `renew_server`, no `server_certificate` status: the file is the listener's and the
#     decision is `ServerFile.keep` over its bytes (server_file.mojo). No `desired` store: the host groups an
#     approval places by are given to each call that approves, so `held_groups` is not a method; the approval
#     `enroll` tries (below) is made by a coordinator that holds no group.
#   * Rust `Coordinator::enroll` tries a request that stays pending against the host inventory
#     (`Enrollment::approve_by_record`), under the fleet's lock; here `Enrollment.enroll` does it, over the ops port's records
#     (`approve_posted`, posted.mojo, over by_record_parts.mojo), as `Coordinator::enroll` does. `enrolled` is the Rust `Enrollment::enrolled`: the post
#     alone.
#   * The Rust `forget_updating` (the fleet's, step H9) is not ported; `note_running` and `note_bmc` take the store's own
#     report types.
#   * `with_host_role_uri_prefix` is `Ca.with_host_role_uri_prefix` on the `ca` field; the builders here are those of
#     the store (`with_max_pending`, `with_host_validity_secs`) and the request TTL.
# =============================================================================

from log import ArgStr, ArgU64, Field, debug, error, info, warn
from proto_codec import Serializable, encode_proto

from hostkeeper_coordinator_enrollment.errors import (
    RpcError,
    refusal_of_ca,
    refusal_of_enroll,
    refusal_of_issue,
    refusal_of_poll,
    refusal_of_profile,
    refusal_of_store,
)
from hostkeeper_coordinator_enrollment.expiry import DEFAULT_REQUEST_TTL_SECS
from hostkeeper_coordinator_enrollment.host_names import store_host
from hostkeeper_coordinator_enrollment.ops import (
    ACTION_CERT_RENEWED,
    ACTION_ENROLL_ISSUED,
    ACTION_ENROLL_REQUESTED,
    ACTOR,
    EnrollmentOps,
    audit_to,
)
from hostkeeper_coordinator_enrollment.posted import approve_posted
from hostkeeper_coordinator_enrollment.random import Nonces, RandomSource
from hostkeeper_coordinator_enrollment.rpc import (
    Enrolled,
    MAX_MESSAGE_BYTES,
    Method,
    decode_message,
)
from hostkeeper_coordinator_enrollment.server_file import pem
from hostkeeper_enrollment.bundle import CaBundle
from hostkeeper_enrollment.issue import Ca, Certificate
from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.profile import VerifiedRequest, check_request
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.store_core import EnrollmentStore, NewRequest
from hostkeeper_enrollment.store_errors import IssueError
from hostkeeper_enrollment.store_issue import IssuedCertificate, issue, verify_poll
from hostkeeper_enrollment.rows import RequestView
from hostkeeper_enrollment.store_post import Posted, post, renewal_serial
from hostkeeper_enrollment.store_reject import retire as store_retire
from hostkeeper_enrollment.store_running import (
    RunningReport,
    note_bmc as store_note_bmc,
    note_heartbeat as store_note_heartbeat,
    note_running as store_note_running,
    note_serving as store_note_serving,
    report_live as store_report_live,
)
from hostkeeper_enrollment.validity import UnixClock
from hostkeeper_enrollment_store.store import Claims as StoreClaims, RunningBmc
from hostkeeper_proto.agent import (
    CoordinatorRefusal,
    EnrollRequest,
    EnrollResponse,
    EnrollState,
    PollRequest,
    PollResponse,
    PollState,
    RenewRequest,
    RenewResponse,
)
from hostkeeper_wire.names import HostId as WireHostId

comptime _MODULE = "hostkeeper_coordinator_enrollment.enrollment"

def _refused(refusal: Int) -> RpcError:
    return RpcError.refused(CoordinatorRefusal(refusal))


struct Enrollment[R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource](Movable):
    """The coordinator's enrollment: its store, its CA, its wall clock, its poll nonces, the request TTL, the ops port it
    audits in and the random source of its nonces."""

    var store: EnrollmentStore[Self.R]
    """The enrollment store, over the records of the database (or the fake)."""
    var ca: Ca[Self.C]
    """The CA that signs the certificates of hosts."""
    var clock: Self.C
    """The wall clock: requests are posted, audited and issued at the time it reads."""
    var ops: Self.O
    """The port the audit entries and the inventory records' used marks go through."""
    var random: Self.G
    """The source of the poll nonces."""
    var nonces: Nonces
    """The nonces given and not yet taken."""
    var request_ttl_secs: UInt64
    """How long a request waits for an operator before it expires, in seconds."""

    def __init__(
        out self,
        var store: EnrollmentStore[Self.R],
        var ca: Ca[Self.C],
        var clock: Self.C,
        var ops: Self.O,
        var random: Self.G,
    ):
        """The enrollment of `store` and `ca`, posting requests at the time `clock` reads, auditing through `ops`, with poll
        nonces drawn from `random`."""
        self.store = store^
        self.ca = ca^
        self.clock = clock^
        self.ops = ops^
        self.random = random^
        self.nonces = Nonces()
        self.request_ttl_secs = DEFAULT_REQUEST_TTL_SECS

    def with_request_ttl(var self, secs: UInt64) -> Self:
        """The same enrollment, expiring a request no operator approved within `secs` seconds."""
        self.request_ttl_secs = secs
        return self^

    def with_host_validity_secs(var self, secs: UInt64) -> Self:
        """The same enrollment, issuing and renewing host certificates valid `secs` from their signing
        (`--host-cert-validity-secs`); the daemon renews at half that."""
        self.store.host_validity_secs = secs
        return self^

    def with_max_pending(var self, n: Int) -> Self:
        """The same enrollment, letting at most `n` requests wait for an operator (`--max-pending-enrollments`); a request
        over it is refused `pending_full`."""
        self.store.max_pending = n
        return self^

    def ca_bundle(self) -> CaBundle:
        """The CA certificate and its SHA-256."""
        return self.ca.bundle()

    # -- The heartbeat path ----------------------------------------------------------------------------------------

    def is_duplicate(mut self, host: WireHostId) -> Bool:
        """Whether `host` is marked duplicate (two live daemons on one host id): it is ordered nothing. A host the store
        cannot read counts as duplicate (logged), so a broken row orders nothing rather than everything."""
        var id = store_host(host)
        if not id:
            return False
        try:
            return self.store.is_duplicate(id.value(), self.clock.now_unix())
        except e:
            error["cannot read a host: ordered nothing", _MODULE](
                Field("why", ArgStr(String(e))), Field("host_id", ArgStr(host.as_str()))
            )
            return True

    def report_live(mut self, host: WireHostId, machine_id: String):
        """Records that the daemon on machine `machine_id` speaks for `host` now: two machines within one window mark the
        host duplicate. A host the store never approved (a certificate of the farm CA) is not tracked."""
        var id = store_host(host)
        if not id:
            return
        try:
            _ = store_report_live(self.store, id.value(), machine_id, self.clock.now_unix())
        except e:
            debug["a live report was not recorded", _MODULE](
                Field("why", ArgStr(String(e))), Field("host_id", ArgStr(host.as_str()))
            )

    def note_heartbeat(mut self, host: WireHostId):
        """Records that a heartbeat of `host` was accepted now: the first since its approval is kept with the host. A store
        that cannot be written is logged, and the next heartbeat tries again."""
        var id = store_host(host)
        if not id:
            return
        try:
            store_note_heartbeat(self.store, id.value(), self.clock.now_unix())
        except e:
            warn["a first heartbeat was not recorded", _MODULE](
                Field("why", ArgStr(String(e))), Field("host_id", ArgStr(host.as_str()))
            )

    def note_serving(mut self, host: WireHostId):
        """Records that a heartbeat of `host` accepted now reported a service the coordinator manages for the host installed
        and healthy: the first since its approval is kept with the host."""
        var id = store_host(host)
        if not id:
            return
        try:
            store_note_serving(self.store, id.value(), self.clock.now_unix())
        except e:
            warn["a first serving heartbeat was not recorded", _MODULE](
                Field("why", ArgStr(String(e))), Field("host_id", ArgStr(host.as_str()))
            )

    def note_running(mut self, host: WireHostId, running: RunningReport):
        """Records that a heartbeat of `host` accepted now said the host runs `running`: it is kept with the host when it
        differs from what the host record holds."""
        var id = store_host(host)
        if not id:
            return
        try:
            store_note_running(self.store, id.value(), running.copy(), self.clock.now_unix())
        except e:
            warn["what a host runs was not recorded", _MODULE](
                Field("why", ArgStr(String(e))), Field("host_id", ArgStr(host.as_str()))
            )

    def note_bmc(mut self, host: WireHostId, bmc: Optional[RunningBmc]):
        """Records that a heartbeat of `host` accepted now reported the host's BMC `bmc`: it is kept with the host when it
        differs from the one the host record holds."""
        var id = store_host(host)
        if not id:
            return
        try:
            store_note_bmc(self.store, id.value(), bmc.copy(), self.clock.now_unix())
        except e:
            warn["a host's BMC was not recorded", _MODULE](
                Field("why", ArgStr(String(e))), Field("host_id", ArgStr(host.as_str()))
            )

    def retire(mut self, host: WireHostId):
        """Records that the retiring `host` reported its update record final and its slot was freed: its deny row becomes
        final, and its heartbeats are refused before they are read."""
        var id = store_host(host)
        if not id:
            return
        try:
            _ = store_retire(self.store, id.value())
        except e:
            error["cannot mark a retired host final", _MODULE](
                Field("why", ArgStr(String(e))), Field("host_id", ArgStr(host.as_str()))
            )

    # -- The calls of a host ---------------------------------------------------------------------------------------

    def call(
        mut self, method: Method, body: Span[UInt8, _], peer_der: Optional[List[UInt8]]
    ) raises RpcError -> List[UInt8]:
        """Answers one call of `method` by a peer whose client certificate is `peer_der` (None for no certificate) and whose
        request is `body`: the encoded response, or why not. A `Renew` without a client certificate is refused `forbidden`
        before the body is decoded; a body larger than `MAX_MESSAGE_BYTES`, or not the method's message, is `malformed`."""
        if method.needs_certificate() and not peer_der:
            raise _refused(CoordinatorRefusal.COORDINATOR_REFUSAL_FORBIDDEN)
        if len(body) > MAX_MESSAGE_BYTES:
            raise RpcError.malformed()
        if method.kind == Method.ENROLL:
            var answer = self.enroll(decode_message[EnrollRequest](body))
            return Self._encoded(answer)
        if method.kind == Method.POLL:
            var answer = self.poll(decode_message[PollRequest](body))
            return Self._encoded(answer)
        var request = decode_message[RenewRequest](body)
        var answer = self.renew(Span(peer_der.value()), request)
        return Self._encoded(answer)

    @staticmethod
    def _encoded[M: Serializable](answer: M) raises RpcError -> List[UInt8]:
        try:
            return encode_proto(answer)
        except e:
            error["an answer could not be encoded", _MODULE](Field("why", ArgStr(String(e))))
            raise RpcError.internal()

    def enroll(mut self, request: EnrollRequest) raises RpcError -> EnrollResponse:
        """`Enroll` ([`enrolled`]), answered; a request that stays pending is then tried against the host inventory (the
        records of the ops port): one the inventory approves is answered as one already approved (`unspecified`: poll it).

        Raises `bad_csr`, `key_not_p256`, `renewal_not_allowed`, `pending_full`, or `RpcError.internal()`."""
        var done = self.enrolled(request)
        if done.response.state.number() == EnrollState.ENROLL_STATE_PENDING:
            if approve_posted(self.store, self.ops, done.request_id, self.clock.now_unix()):
                done.response.state = EnrollState(EnrollState.ENROLL_STATE_UNSPECIFIED)
        return done.response.copy()

    def enrolled(mut self, request: EnrollRequest) raises RpcError -> Enrolled:
        """`Enroll`: records the request of the CSR's key (its id is the key's SHA-256, computed here), pending until an
        operator approves it. The same key again is the same request. A new request while the pending queue is full is
        refused `pending_full`. A `mac_nonce` in the request is read and ignored: nothing approves a request by it.

        Raises `bad_csr`, `key_not_p256`, `renewal_not_allowed` (also for a `renewal_of` that is no host id), `pending_full`,
        or `RpcError.internal()`."""
        var renewal_of = Optional[HostId]()
        if request.renewal_of.byte_length() > 0:
            try:
                renewal_of = Optional[HostId](HostId.parse(request.renewal_of))
            except:
                raise _refused(CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED)
        var claims = StoreClaims(
            String(), String(), String(), List[String](), String(), String(), String()
        )
        if request.claims:
            claims = StoreClaims(
                request.claims.value().machine_id.copy(),
                request.claims.value().dmi_serial.copy(),
                request.claims.value().product_uuid.copy(),
                request.claims.value().addresses.copy(),
                request.claims.value().mac_serial.copy(),
                request.claims.value().platform_uuid.copy(),
                request.claims.value().bmc_mac.copy(),
            )
        var now = self.clock.now_unix()
        var posted = Self._posted(self.store, request, claims^, renewal_of^, now)
        if not posted.reposted:
            var state = String("pending")
            if posted.view.state == "duplicate_claim":
                state = String("duplicate_claim")
            var node = Optional[String]()
            if posted.view.renewal_of:
                node = Optional[String](posted.view.renewal_of.value().as_str())
            audit_to(
                self.ops,
                String(ACTOR),
                String(ACTION_ENROLL_REQUESTED),
                node,
                String("request ", posted.view.request_id.to_hex(), "; round ", posted.view.round, "; ", state),
                now,
            )
        # A request already approved, issued or denied is polled for where it stands. A post never answers an expired
        # request: the store starts it over.
        var answer = EnrollState.ENROLL_STATE_UNSPECIFIED
        if posted.view.state == "pending":
            answer = EnrollState.ENROLL_STATE_PENDING
        elif posted.view.state == "duplicate_claim":
            answer = EnrollState.ENROLL_STATE_DUPLICATE_CLAIM
        return Enrolled(
            EnrollResponse(posted.view.request_id.to_hex(), EnrollState(answer)),
            posted.view.request_id.copy(),
        )

    def poll(mut self, request: PollRequest) raises RpcError -> PollResponse:
        """`Poll`. An unsigned one (empty nonce and signature) is answered with a nonce and nothing else. A signed one must
        carry a nonce given for the request and not yet taken (it is taken now) and its signature by the request's key; it is
        answered where the request stands (the certificate is issued at the first poll after approval, the same bytes at
        every later one), with a nonce for the next.

        Raises `unknown_request`, `bad_signature`, or `RpcError.internal()`."""
        var parsed = KeyHash.from_hex(request.request_id)
        if not parsed:
            raise _refused(CoordinatorRefusal.COORDINATOR_REFUSAL_UNKNOWN_REQUEST)
        var id = parsed.take()
        var now = self.clock.now_unix()
        if len(request.nonce) == 0 and len(request.signature) == 0:
            var found = Self._request_of(self.store, id, now)
            if not found:
                raise _refused(CoordinatorRefusal.COORDINATOR_REFUSAL_UNKNOWN_REQUEST)
            var challenge = self._nonce(id)
            return PollResponse(
                PollState(PollState.POLL_STATE_UNSPECIFIED), List[UInt8](), String(), String(), challenge^
            )
        if not self.nonces.accept(id, Span(request.nonce)):
            raise _refused(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE)
        try:
            _ = verify_poll(self.store, id, Span(request.nonce), Span(request.signature), now)
        except e:
            raise refusal_of_poll(e)
        var nonce = self._nonce(id)
        var issued: IssuedCertificate
        try:
            issued = issue(self.store, self.ca, id)
        except e:
            if e.kind == IssueError.NOT_APPROVED:
                return PollResponse(PollState(PollState.POLL_STATE_PENDING), List[UInt8](), String(), String(), nonce^)
            if e.kind == IssueError.DENIED:
                return PollResponse(PollState(PollState.POLL_STATE_DENIED), List[UInt8](), String(), String(), nonce^)
            raise refusal_of_issue(e)
        if issued.first:
            audit_to(
                self.ops,
                String(ACTOR),
                String(ACTION_ENROLL_ISSUED),
                Optional[String](issued.host_id.as_str()),
                String("request ", id.to_hex(), "; round ", issued.round, "; serial ", issued.serial),
                now,
            )
        return PollResponse(
            PollState(PollState.POLL_STATE_ISSUED),
            issued.certificate_der.copy(),
            issued.host_id.as_str(),
            self._ca_pem(),
            nonce^,
        )

    def renew(mut self, peer_der: Span[UInt8, _], request: RenewRequest) raises RpcError -> RenewResponse:
        """`Renew`, by the holder of the client certificate `peer_der`: a new certificate for the host it names and the key it
        certifies, which the CSR must be for.

        Raises `forbidden` (a certificate this CA did not issue to a host, or none), `denied`, `renewal_not_allowed` (a
        duplicate host, a CSR for another key, or a key the host no longer holds), `bad_csr`, `key_not_p256`, or
        `RpcError.internal()`."""
        var current = self.ca.bundle().host_certificate(peer_der)
        if not current:
            raise _refused(CoordinatorRefusal.COORDINATOR_REFUSAL_FORBIDDEN)
        var host = current.value().host_id.copy()
        var now = self.clock.now_unix()
        var denied: Bool
        try:
            denied = self.store.is_denied(host)
        except e:
            raise refusal_of_store(e)
        if denied:
            raise _refused(CoordinatorRefusal.COORDINATOR_REFUSAL_DENIED)
        var duplicate: Bool
        try:
            duplicate = self.store.is_duplicate(host, now)
        except e:
            raise refusal_of_store(e)
        if duplicate:
            raise _refused(CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED)
        var verified: VerifiedRequest
        try:
            verified = check_request(Span(request.csr_der))
        except e:
            raise refusal_of_profile(e)
        var key = verified.key()
        if key != current.value().key:
            raise _refused(CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED)
        # The checks again and the serial in one write: a deny, a duplicate mark or a new key another coordinator records in
        # between refuses the renewal.
        var serial: Optional[UInt64]
        try:
            serial = renewal_serial(self.store, host, key.key_hash())
        except e:
            raise refusal_of_store(e)
        if not serial:
            raise _refused(CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED)
        var certificate: Certificate
        try:
            certificate = self.ca.issue_host(host, key, self.store.host_validity_secs, serial.value())
        except e:
            raise refusal_of_ca(e)
        info["renewed a host certificate", _MODULE](
            Field("host_id", ArgStr(host.as_str())), Field("serial", ArgU64(serial.value()))
        )
        audit_to(
            self.ops,
            String(ACTOR),
            String(ACTION_CERT_RENEWED),
            Optional[String](host.as_str()),
            String("serial ", serial.value()),
            now,
        )
        return RenewResponse(certificate.der.copy(), self._ca_pem())

    # -- Helpers ---------------------------------------------------------------------------------------------------

    @staticmethod
    def _posted(
        mut store: EnrollmentStore[Self.R],
        request: EnrollRequest,
        var claims: StoreClaims,
        var renewal_of: Optional[HostId],
        now: UInt64,
    ) raises RpcError -> Posted:
        try:
            return post(
                store,
                NewRequest(request.csr_der.copy(), claims^, request.image.copy(), renewal_of^, False),
                now,
            )
        except e:
            raise refusal_of_enroll(e)

    @staticmethod
    def _request_of(
        mut store: EnrollmentStore[Self.R], id: KeyHash, now: UInt64
    ) raises RpcError -> Optional[RequestView]:
        try:
            return store.request(id, now)
        except e:
            raise refusal_of_store(e)

    def _nonce(mut self, id: KeyHash) raises RpcError -> List[UInt8]:
        """A new nonce for the request `id`."""
        var nonce = self.nonces.take(self.random, id)
        if not nonce:
            error["no random bytes for a poll nonce", _MODULE]()
            raise RpcError.internal()
        return nonce.take()

    def _ca_pem(self) raises RpcError -> String:
        """The CA certificate as PEM: the bundle `Poll` and `Renew` return. Its encoding cannot fail for a certificate the CA
        made; if it did, the call is `internal` and never answers an empty bundle."""
        try:
            var der = self.ca.bundle().certificate_der()
            return pem("CERTIFICATE", Span(der))
        except:
            raise RpcError.internal()
