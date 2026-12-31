# =============================================================================
# enroller.mojo -- the enroller: one step of enrollment or renewal at a time
# (`Enroller.run_once`), and the loop that paces the steps (`run_loop`).
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/enroller.rs. What a step does depends
# on the pki directory and on the wall clock; the rows are tried in this order:
#
#   | `current`                                   | step                                   |
#   |---------------------------------------------|----------------------------------------|
#   | none                                        | enroll with the pending key (made first when missing) |
#   | not of the pinned CA, or not for client authentication | enroll again with the same key, `renewal_of` the host |
#   | expired (past `not_after`)                  | enroll again with the same key, `renewal_of` the host |
#   | valid, not as the CA issues it now          | `Renew` at once, once per generation   |
#   | valid, a renewal asked on the host          | `Renew` at once                        |
#   | valid, from the middle of it on             | `Renew`, signed by the key the host holds |
#   | valid, before the middle of it              | nothing (`Outcome.IDLE`)               |
#
# The order of the checks before anything is sent, for every step that talks to the coordinator: first the coordinator's
# CA, against the pinned `ca_sha256` (a mismatch is `EnrollError.UNTRUSTED_COORDINATOR`: nothing is sent, and no key is
# made); then the key, which for a host not yet enrolled is read from the pending key or made and written durably, and
# only after that write returned is the request built and posted. A failed write posts nothing, and neither do claims
# the host cannot give. A request is posted once per key (and `renewal_of`), and then polled: an unsigned poll gets a
# nonce, a poll signed by the request key gets the answer. On a Mac, a step that enrolls also reads the managed
# preferences a one-time nonce may be left in; when they hold a nonce for this step's request that this enroller has
# not posted, the step posts `Enroll` again, the same request with `mac_nonce` set, before it polls. Only the SHA-256 of
# a posted nonce is kept, and no line or error carries a byte of it. An issued certificate is checked and stored as a
# new generation; one that fails a check leaves the pki directory as it was.
#
# Where the port differs from the Rust, because Mojo differs: the ports are type parameters of `Enroller`, the three
# closures of `run_loop` are the trait `RunHooks`, `run_once` raises an `EnrollError` where Rust returns a `Result`, and
# a step that enrolls again for a held generation reads its key a second time from the PKCS#8 bytes the generation was
# read from (a `HostKey` is not copied).
# =============================================================================

from hostkeeper_steps.clock import StepClock

from hostkeeper_enroll.claims import ClaimsError, ClaimsSource
from hostkeeper_enroll.enroller_types import (
    EnrollError,
    Enrollment,
    Fit,
    Held,
    Identity,
    NOT_ENROLLED,
    Outcome,
    Ports,
    ProtocolError,
    RETRY_SECS,
    Settings,
    StepResult,
)
from hostkeeper_enroll.key import Entropy, HostKey
from hostkeeper_enroll.managed import ManagedNonce, ManagedPreferences, read_nonce
from hostkeeper_enroll.renewal import RenewalState
from hostkeeper_enroll.store_types import KeyFrom, Store, StoreLock, Stored
from hostkeeper_enroll.validity import WallClock, expired, renewal_due
from hostkeeper_enroll.verify import Refusal, Verified, certifies, check, sha256_hex
from hostkeeper_enroll.verify import verify as verify_issued
from hostkeeper_enroll.wire import (
    Claims,
    CoordinatorEnroll,
    EnrollAnswer,
    EnrollRequest,
    HostId,
    Issued,
    MacNonce,
    NONCE_MAX,
    NONCE_MIN,
    Poll,
    PollAnswer,
    RenewAnswer,
    RenewRequest,
    RequestId,
    poll_message,
)
from hostkeeper_enroll.wire import EnrollState


trait RunHooks(Deinitable, Movable):
    """What `Enroller.run_loop` calls: where its lines go, who sees each step, and whether to go on. The three closures
    of the Rust `run_loop`."""

    def log(mut self, line: String):
        """Gets a step's line, only when it differs from the line of the step before."""
        ...

    def seen(mut self, step: StepResult, enrollment: Enrollment):
        """Gets what each step came to with the host's enrollment, after the renewal state noted it and before the
        sleep."""
        ...

    def keep_going(mut self) -> Bool:
        """Asked before each step; the loop ends when it answers `False`."""
        ...


@fieldwise_init
struct Posted(Copyable, Movable):
    """The request already posted by this process: its id and its `renewal_of`."""

    var id: RequestId
    var renewal_of: Optional[HostId]


struct Polled(Movable):
    """The poll's answer, once it is neither an error nor a denial: still pending, or a certificate."""

    var issued: Optional[Issued]

    def __init__(out self, var issued: Optional[Issued]):
        self.issued = issued^


struct Enroller[
    C: CoordinatorEnroll,
    S: Store,
    K: ClaimsSource,
    E: Entropy,
    W: WallClock,
    T: StepClock,
    M: ManagedPreferences,
](Movable):
    """Enrollment and renewal of one host."""

    var settings: Settings
    var ports: Ports[Self.C, Self.S, Self.K, Self.E, Self.W, Self.T, Self.M]
    var posted: Optional[Posted]
    """The request already posted by this process, with its `renewal_of`; cleared when a certificate is installed or an
    issued one turned out expired, so the next request is posted again."""
    var returning: Optional[HostId]
    """The host an issued certificate named when it expired before it could be installed: the pending key returns as
    `renewal_of` that host."""
    var nonce_posted: Optional[List[UInt8]]
    """The SHA-256 of the last Mac nonce this process posted, so each is posted once."""
    var answered: Optional[UInt64]
    """The generation the coordinator last answered for: the one this enroller last stored, or the one whose renewal it
    refused. That generation is not renewed early for being unlike what the CA issues now."""
    var _lock: StoreLock

    def __init__(
        out self,
        var settings: Settings,
        var ports: Ports[Self.C, Self.S, Self.K, Self.E, Self.W, Self.T, Self.M],
        var lock: StoreLock,
    ):
        self.settings = settings^
        self.ports = ports^
        self.posted = Optional[Posted]()
        self.returning = Optional[HostId]()
        self.nonce_posted = Optional[List[UInt8]]()
        self.answered = Optional[UInt64]()
        self._lock = lock^

    @staticmethod
    def open(
        var settings: Settings,
        var ports: Ports[Self.C, Self.S, Self.K, Self.E, Self.W, Self.T, Self.M],
    ) raises EnrollError -> Self:
        """Takes the store lock, refused when another enroller holds it, and finishes or discards what a crash left in
        the pki directory. The lock is held until the enroller is dropped."""
        var lock: StoreLock
        try:
            lock = ports.store.open()
        except e:
            raise EnrollError.from_store(e)
        return Self(settings^, ports^, lock^)

    def run_once(mut self) raises EnrollError -> Outcome:
        """One step; see the head of this file."""
        var current = self._held()
        if not current:
            return self._enroll(Optional[Held]())
        var held = current.take()
        if held.fit == Fit(Fit.RETURN):
            return self._enroll(Optional[Held](held^))
        if expired(self.ports.wall, held.not_after):
            return self._enroll(Optional[Held](held^))
        if held.fit == Fit(Fit.UNLIKE) and not self._answered_for(held.number):
            return self._renew(held^)
        if self._renewal_asked():
            return self._renew(held^)
        if renewal_due(self.ports.wall, held.not_before, held.not_after):
            return self._renew(held^)
        return Outcome.idle()

    def run_loop[H: RunHooks](mut self, mut hooks: H, renewal: RenewalState):
        """Runs `run_once` while `keep_going` says so, sleeping `RETRY_SECS` on the clock after each step. A step's line
        goes to `log` only when it differs from the line of the step before: a host waiting for approval logs
        `NOT_ENROLLED` once. After each step, before the sleep, `renewal` notes the end of the current certificate and
        the step's error, and `seen` is given what the step came to with the host's enrollment."""
        var last = Optional[String]()
        while hooks.keep_going():
            var step = StepResult.done(Outcome.idle())
            try:
                step = StepResult.done(self.run_once())
            except e:
                step = StepResult.failed(e^)
            var line = describe(step)
            if not _same_line(line, last):
                if line:
                    hooks.log(line.value())
                last = line.copy()
            var enrollment = self.enrollment()
            renewal.record(step, enrollment)
            hooks.seen(step, enrollment)
            self.ports.clock.sleep_secs(RETRY_SECS)

    def enrollment(self) -> Enrollment:
        """The host's enrollment, read from the pki directory as a step reads it: the current generation as `run_once`
        parses it, else the pending key. Changes nothing but what reading the pending key makes durable."""
        try:
            return self._read_enrollment()
        except e:
            return Enrollment.unreadable(String(e))

    def _read_enrollment(self) raises EnrollError -> Enrollment:
        var current = self._held()
        if current:
            var held = current.take()
            if held.fit == Fit(Fit.RETURN):
                raise EnrollError.corrupt(held.number)
            return Enrollment.enrolled(held.host_id, held.not_after)
        var pending: Optional[List[UInt8]]
        try:
            pending = self.ports.store.pending_key()
        except e:
            raise EnrollError.from_store(e)
        if not pending:
            return Enrollment.unenrolled()
        var der = pending.take()
        var key: HostKey
        try:
            key = HostKey.from_pkcs8(Span(der))
        except e:
            raise EnrollError.from_key(e)
        return Enrollment.pending(key.request_id())

    def confirm_generation(mut self, used: UInt64) raises EnrollError:
        """Removes the generations older than generation `used`, when `used` is still current: to be called with the
        generation a heartbeat or renewal succeeded with, so a generation that has not worked is never the only one
        left, and a late confirmation of an older generation removes nothing."""
        try:
            self.ports.store.prune(used)
        except e:
            raise EnrollError.from_store(e)

    def _answered_for(self, number: UInt64) -> Bool:
        if not self.answered:
            return False
        return self.answered.value() == number

    def _renewal_asked(self) raises EnrollError -> Bool:
        try:
            return self.ports.store.renewal_asked()
        except e:
            raise EnrollError.from_store(e)

    def _held(self) raises EnrollError -> Optional[Held]:
        """The current generation, read and parsed."""
        var stored: Optional[Stored]
        try:
            stored = self.ports.store.current()
        except e:
            raise EnrollError.from_store(e)
        if not stored:
            return Optional[Held]()
        var generation = stored.take()
        var number = generation.number
        var held = read_held(generation^, self.settings.ca_sha256.as_str())
        if not held:
            raise EnrollError.corrupt(number)
        return held^

    def _check_trust(mut self) raises EnrollError:
        """Checks the coordinator's CA against the pin; nothing is sent before this passes."""
        var der: List[UInt8]
        try:
            der = self.ports.coordinator.presented_ca_der()
        except e:
            raise EnrollError.from_transport(e)
        var presented = sha256_hex(Span(der))
        if presented != self.settings.ca_sha256.as_str():
            raise EnrollError.untrusted_coordinator(presented)

    def _pending_key(mut self) raises EnrollError -> HostKey:
        """The pending key; made, and written durably, when there is none."""
        var found: Optional[List[UInt8]]
        try:
            found = self.ports.store.pending_key()
        except e:
            raise EnrollError.from_store(e)
        if found:
            var der = found.take()
            try:
                return HostKey.from_pkcs8(Span(der))
            except e:
                raise EnrollError.from_key(e)
        var key: HostKey
        try:
            key = HostKey.generate(self.ports.entropy)
        except e:
            raise EnrollError.from_key(e)
        var der = key.pkcs8_der()
        try:
            self.ports.store.write_pending_key(Span(der))
        except e:
            raise EnrollError.from_store(e)
        return key^

    def _enroll(mut self, var renewal: Optional[Held]) raises EnrollError -> Outcome:
        """Enrolls with the pending key, or with the key of `renewal` for a host that expired."""
        self._check_trust()
        var key: HostKey
        var source: KeyFrom
        var renewal_of: Optional[HostId]
        if renewal:
            var held = renewal.take()
            try:
                key = HostKey.from_pkcs8(Span(held.key_der))
            except e:
                raise EnrollError.from_key(e)
            source = KeyFrom.generation(held.number)
            renewal_of = Optional[HostId](held.host_id)
        else:
            key = self._pending_key()
            source = KeyFrom.pending()
            renewal_of = self.returning.copy()
        var id = key.request_id()
        var mac_nonce = self._unposted_nonce(id)
        if (not self._is_posted(id, renewal_of)) or Bool(mac_nonce):
            var csr: List[UInt8]
            try:
                csr = key.csr_der()
            except e:
                raise EnrollError.from_key(e)
            var claims = self._claims()
            var request = EnrollRequest(
                csr^, claims^, self.settings.image.copy(), renewal_of.copy(), mac_nonce.copy()
            )
            var answer: EnrollAnswer
            try:
                answer = self.ports.coordinator.enroll(request)
            except e:
                raise EnrollError.from_transport(e)
            if request.mac_nonce:
                self.nonce_posted = Optional[List[UInt8]](request.mac_nonce.value().digest())
            if answer.request_id != id:
                raise EnrollError.from_protocol(ProtocolError.other_request(id, answer.request_id))
            if answer.state.kind == EnrollState.DENIED:
                raise EnrollError.denied(answer.state.reason.value())
            self.posted = Optional[Posted](Posted(id, renewal_of.copy()))
        var polled = self._poll(key, id)
        if not polled.issued:
            return Outcome.pending()
        var issued = polled.issued.take()
        try:
            var identity = self._store(issued, key, source, renewal_of)
            self.posted = Optional[Posted]()
            self.returning = Optional[HostId]()
            return Outcome.enrolled(identity^)
        except e:
            self._note_expired(e, issued)
            raise e^

    def _claims(self) raises EnrollError -> Claims:
        try:
            return self.ports.claims.claims()
        except e:
            raise EnrollError.from_claims(e)

    def _is_posted(self, id: RequestId, renewal_of: Optional[HostId]) -> Bool:
        """Whether `self.posted` is the request of `id` with this `renewal_of`."""
        if not self.posted:
            return False
        ref posted = self.posted.value()
        if posted.id != id:
            return False
        if Bool(posted.renewal_of) != Bool(renewal_of):
            return False
        if posted.renewal_of:
            return posted.renewal_of.value() == renewal_of.value()
        return True

    def _unposted_nonce(self, id: RequestId) -> Optional[MacNonce]:
        """The nonce of the managed preferences when it is for the request `id` and was not posted yet; `None` without
        managed preferences, or when they cannot be read or used."""
        if not self.ports.managed:
            return Optional[MacNonce]()
        var bytes: List[UInt8]
        try:
            bytes = self.ports.managed.value().read()
        except:
            return Optional[MacNonce]()
        var managed = Optional[ManagedNonce]()
        try:
            managed = Optional[ManagedNonce](read_nonce(Span(bytes)))
        except:
            return Optional[MacNonce]()
        var found = managed.take()
        var fresh = True
        if self.nonce_posted:
            fresh = self.nonce_posted.value() != found.nonce.digest()
        if found.request_id == id and fresh:
            return Optional[MacNonce](found.nonce.copy())
        return Optional[MacNonce]()

    def _note_expired(mut self, error: EnrollError, issued: Issued):
        """After a refusal of an issued certificate as expired (approved, then not installed until past its end): the
        next step posts again, as `renewal_of` the host it named, so that one approval returns the key the host
        holds."""
        if error.kind != EnrollError.REFUSED:
            return
        ref refusal = error.refusal.value()
        if refusal.kind != Refusal.NOT_VALID_NOW:
            return
        if expired(self.ports.wall, refusal.not_after):
            self.posted = Optional[Posted]()
            self.returning = HostId.new(issued.host_id)

    def _poll(mut self, key: HostKey, id: RequestId) raises EnrollError -> Polled:
        """An unsigned poll for the nonce, then the poll signed by `key`."""
        var unsigned = Poll(id, List[UInt8](), List[UInt8]())
        var first: PollAnswer
        try:
            first = self.ports.coordinator.poll(unsigned)
        except e:
            raise EnrollError.from_transport(e)
        if first.kind != PollAnswer.CHALLENGE:
            raise EnrollError.from_protocol(ProtocolError.no_challenge())
        var nonce = first.nonce.copy()
        if len(nonce) < NONCE_MIN or len(nonce) > NONCE_MAX:
            raise EnrollError.from_protocol(ProtocolError.nonce_length(len(nonce)))
        var message = poll_message(id, Span(nonce))
        var signature: List[UInt8]
        try:
            signature = key.sign(Span(message))
        except e:
            raise EnrollError.from_key(e)
        var signed = Poll(id, nonce^, signature^)
        var answer: PollAnswer
        try:
            answer = self.ports.coordinator.poll(signed)
        except e:
            raise EnrollError.from_transport(e)
        if answer.kind == PollAnswer.PENDING:
            return Polled(Optional[Issued]())
        if answer.kind == PollAnswer.ISSUED:
            return Polled(answer.certificate.copy())
        if answer.kind == PollAnswer.DENIED:
            raise EnrollError.denied(answer.reason.value())
        raise EnrollError.from_protocol(ProtocolError.challenge_again())

    def _renew(mut self, var held: Held) raises EnrollError -> Outcome:
        """Renews the certificate of `held`, signed by its key."""
        self._check_trust()
        var csr: List[UInt8]
        try:
            csr = held.key.csr_der()
        except e:
            raise EnrollError.from_key(e)
        var request = RenewRequest(held.host_id, csr^)
        var answer: RenewAnswer
        try:
            answer = self.ports.coordinator.renew(request)
        except e:
            raise EnrollError.from_transport(e)
        if answer.kind == RenewAnswer.REFUSED:
            self.answered = Optional[UInt64](held.number)
            self._clear_ask()
            raise EnrollError.renew_refused(answer.reason.value())
        var issued = answer.certificate.take()
        var identity = self._store(issued, held.key, KeyFrom.generation(held.number), Optional[HostId](held.host_id))
        return Outcome.renewed(identity^)

    def _store(
        mut self, issued: Issued, key: HostKey, source: KeyFrom, held: Optional[HostId]
    ) raises EnrollError -> Identity:
        """Checks `issued` and stores it as a new generation."""
        var verified: Verified
        try:
            verified = verify_issued(issued, key, self.settings.ca_sha256.as_str(), held, self.ports.wall)
        except e:
            raise EnrollError.from_refusal(e)
        var stored = Optional[Stored]()
        try:
            stored = Optional[Stored](
                self.ports.store.write_generation(issued.cert_pem, issued.ca_bundle_pem, source)
            )
        except e:
            # An error once `current` started to switch may hide a published generation: it is this certificate's when
            # `current` holds it.
            var now = Optional[Stored]()
            try:
                now = self.ports.store.current()
            except:
                pass
            if now and now.value().cert_pem == issued.cert_pem:
                stored = now^
            else:
                raise EnrollError.from_store(e)
        var written = stored.take()
        self.answered = Optional[UInt64](written.number)
        self._clear_ask()
        return Identity(
            verified.host_id,
            written.number,
            verified.not_before,
            verified.not_after,
            written.cert_path(),
            written.ca_path(),
            written.key_path(),
        )

    def _clear_ask(self):
        """Removes the renewal asked on the host, which a stored generation or a refusal answered. It is cleanup, as
        removing a finished pending key is: a failure is not reported, and the next step, finding the ask still there,
        renews once more and removes it then."""
        try:
            self.ports.store.clear_renewal()
        except:
            pass


def read_held(var stored: Stored, pin: String) -> Optional[Held]:
    """A stored generation as a certificate of this host and its key; `None` when it is not one. Its subject must name a
    host and it must certify the key stored beside it. One that also passes every check of the verifier but the validity
    window (an expired generation is still the host's, for `renewal_of`) against its own CA bundle and the pin is
    `Fit.AS_ISSUED` or `Fit.UNLIKE`; one refused only for its CA or for client authentication is `Fit.RETURN`; any other
    refusal is `None`."""
    var key: HostKey
    try:
        key = HostKey.from_pkcs8(Span(stored.key_der))
    except:
        return Optional[Held]()
    var certified = certifies(stored.cert_pem, key)
    if not certified:
        return Optional[Held]()
    var found = certified.take()
    var issued = Issued(found.host_id.as_str(), stored.cert_pem.copy(), stored.ca_pem.copy())
    var fit = Fit(Fit.RETURN)
    try:
        var verified = check(issued, key, pin, Optional[HostId]())
        if verified.as_issued:
            fit = Fit(Fit.AS_ISSUED)
        else:
            fit = Fit(Fit.UNLIKE)
    except refusal:
        if (
            refusal.kind == Refusal.NO_PINNED_CA
            or refusal.kind == Refusal.ISSUER
            or refusal.kind == Refusal.NOT_SIGNED_BY_CA
            or refusal.kind == Refusal.NO_CLIENT_AUTH
        ):
            fit = Fit(Fit.RETURN)
        else:
            return Optional[Held]()
    return Optional[Held](
        Held(stored.number, found.host_id, found.not_before, found.not_after, key^, stored.key_der.copy(), fit)
    )


def _same_line(a: Optional[String], b: Optional[String]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    if a:
        return a.value() == b.value()
    return True


def describe(result: StepResult) -> Optional[String]:
    """The line a step logs; `None` for a quiet step."""
    if result.error:
        return Optional[String](String(result.error.value()))
    ref outcome = result.outcome.value()
    if outcome.kind == Outcome.IDLE:
        return Optional[String]()
    if outcome.kind == Outcome.PENDING:
        return Optional[String](String(NOT_ENROLLED))
    ref identity = outcome.identity.value()
    if outcome.kind == Outcome.ENROLLED:
        return Optional[String](
            "enrolled as " + identity.host_id.subject() + " (generation " + String(identity.generation) + ")"
        )
    return Optional[String](
        "renewed the certificate of " + identity.host_id.subject() + " (generation " + String(identity.generation) + ")"
    )
