# =============================================================================
# store_nonce.mojo -- Mac nonces in the enrollment store: issuing one, and judging one an approval presents.
# =============================================================================
#
# The port of the store's part of crates/hostkeeper-enrollment/src/enroll/mac_nonce.rs (`issue_mac_nonce`,
# `mac_nonce_verdict`). `MacNonceHash` is record_key.mojo's, `MacNonceRefusal` store_errors.mojo's and the validity constant
# `MAC_NONCE_VALID_SECS` records.mojo's.
#
# A nonce is kept by its SHA-256 only, with the serial it was issued for, the request it was issued for (its key hash), and
# when. It is good for `MAC_NONCE_VALID_SECS` from its issue and for one approval, of that request only; a nonce with no request
# is judged without it. The approval consumes it in the commit that marks its request approved (store_approve.mojo).
#
# Differences from the Rust code:
# - `issue_mac_nonce` takes the request as `Optional[KeyHash]` (none: the nonce names no request, as one written before the
#   field), and its arguments in the order hash, serial, request, now.
# - The verdict is a struct (`NonceVerdict`) holding the refusal or the nonce, where Rust has a nested `Result`.
# - A nonce read is not schema-checked, as in Rust (the Rust file layer checks it; the fake holds typed records).
# =============================================================================

from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.record_key import MacNonceHash, Record, RecordKey, Seen
from hostkeeper_enrollment.records import MAC_NONCE_VALID_SECS, Records, SCHEMA
from hostkeeper_enrollment.store_core import Decide, EnrollmentStore, decided
from hostkeeper_enrollment.store_errors import MacNonceRefusal, StoreError
from hostkeeper_enrollment_store.store import MacNonce


struct NonceVerdict(Copyable, Movable):
    """What the store says of a nonce presented with an approval: the refusal, or the nonce as it was read."""

    var refusal: Optional[MacNonceRefusal]
    var nonce: Optional[MacNonce]

    def __init__(out self, refusal: MacNonceRefusal):
        self.refusal = Optional[MacNonceRefusal](refusal)
        self.nonce = Optional[MacNonce]()

    def __init__(out self, var nonce: MacNonce):
        self.refusal = Optional[MacNonceRefusal]()
        self.nonce = Optional[MacNonce](nonce^)


def _saturating_sub(a: UInt64, b: UInt64) -> UInt64:
    if a > b:
        return a - b
    return 0


def mac_nonce_verdict[
    R: Records
](
    store: EnrollmentStore[R],
    hash: MacNonceHash,
    request: KeyHash,
    serial: String,
    now: UInt64,
    mut seen: List[Seen],
) raises StoreError -> NonceVerdict:
    """Whether the nonce of SHA-256 `hash` approves the request `request`, claiming `serial`, at `now`: the nonce, or the
    refusal, checked in this order: unknown, expired, used, wrong serial, wrong request. A nonce that names no request is not
    checked for it; one whose request field is not a key hash approves no request. The nonce read is noted in `seen`."""
    var held = store.records.mac_nonce(hash)
    var key = RecordKey.mac_nonce(hash)
    if held:
        seen.append(Seen.of(key^, Record.of_mac_nonce(hash, held.value().copy())))
    else:
        seen.append(Seen.absent(key^))
    if not held:
        return NonceVerdict(MacNonceRefusal(MacNonceRefusal.UNKNOWN))
    var nonce = held.take()
    if _saturating_sub(now, nonce.issued_unix) > MAC_NONCE_VALID_SECS:
        return NonceVerdict(MacNonceRefusal(MacNonceRefusal.EXPIRED))
    if len(nonce.consumed_by) != 0:
        return NonceVerdict(MacNonceRefusal(MacNonceRefusal.USED))
    if nonce.serial != serial:
        return NonceVerdict(MacNonceRefusal(MacNonceRefusal.WRONG_SERIAL))
    var bound = len(nonce.request_id) == 0
    if not bound:
        var named = KeyHash.from_bytes(Span(nonce.request_id))
        bound = Bool(named) and named.value().equals_in_constant_time(request)
    if not bound:
        return NonceVerdict(MacNonceRefusal(MacNonceRefusal.WRONG_REQUEST))
    return NonceVerdict(nonce^)


struct _IssueNonce(Copyable, Decide, Movable):
    var hash: MacNonceHash
    var serial: String
    var request: Optional[KeyHash]
    var now: UInt64
    var issued: Bool

    def __init__(
        out self, hash: MacNonceHash, serial: String, request: Optional[KeyHash], now: UInt64
    ):
        self.hash = hash.copy()
        self.serial = serial.copy()
        self.request = request.copy()
        self.now = now
        self.issued = False

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        self.issued = False
        if store.records.mac_nonce(self.hash):
            return
        var request_id = List[UInt8]()
        if self.request:
            request_id = self.request.value().as_bytes()
        var nonce = MacNonce(
            SCHEMA, self.hash.as_bytes(), self.serial.copy(), self.now, List[UInt8](), request_id^
        )
        var seen = List[Seen]()
        seen.append(Seen.absent(RecordKey.mac_nonce(self.hash)))
        var writes = List[Record]()
        writes.append(Record.of_mac_nonce(self.hash, nonce))
        store.commit(seen, writes)
        self.issued = True


def issue_mac_nonce[
    R: Records
](
    mut store: EnrollmentStore[R],
    hash: MacNonceHash,
    serial: String,
    request: Optional[KeyHash],
    now: UInt64,
) raises StoreError -> Bool:
    """Records the nonce of SHA-256 `hash`, issued at `now` (unix seconds) for the Mac of `serial` and its pending request
    `request` (the request's key hash): it approves that request only. Returns False, and changes nothing, when a nonce of
    that hash exists already (consumed or not): it is never issued again."""
    var body = _IssueNonce(hash, serial, request, now)
    var failure = decided(store, body)
    if failure:
        raise failure.take()
    return body.issued
