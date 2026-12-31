# =============================================================================
# store_issue.mojo -- issuing a host certificate from the store, and the signed nonce of a poll.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/src/enroll/issue.rs (`issue`, `issue_once`, `IssuedCertificate`) and
# crates/hostkeeper-enrollment/src/enroll/poll.rs (`poll_message`, `verify_poll`).
#
# One certificate per request id and round. In one decision: a serial is taken and reserved in the request unless the request
# already holds one; the certificate is signed with it; the certificate's record is written and the request marked issued, in
# one commit that lands only when the request, its certificate's record and its host's deny row are as read. Of two coordinators
# issuing one request at once, the second to reserve finds the serial reserved and signs with it, and the second to record
# its certificate finds the first one's recorded and returns it, so both return the same bytes and one says it was the first.
#
# Differences from the Rust code:
# - The signer is `Ca[C]` of issue.mojo, read for the call (`ca.issue_host`), as the Rust `dyn Signer` is. `Ca` is not copyable, so
#   `issue` runs the decision loop itself (the same loop as `store_core.decided`) instead of through a `Decide` struct.
# - `verify_poll` takes `now` and answers the request's view (the Rust answers nothing): the callers need the state, and the
#   record is read once either way. It does not read `now`.
# - A signing failure is `IssueError.of_sign`; it ends the decision at once, never retried, as in Rust.
# =============================================================================

from hostkeeper_enrollment.issue import Ca, Certificate
from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.record_key import Record, RecordKey, Seen
from hostkeeper_enrollment.records import DECISION_RUNS, MAX_NONCE_BYTES, MIN_NONCE_BYTES, Records, SCHEMA
from hostkeeper_enrollment.rows import (
    RequestRow,
    RequestView,
    STATE_DENIED,
    STATE_EXPIRED,
    STATE_ISSUED,
    is_waiting_state,
    state_debug,
    view_of_request,
)
from hostkeeper_enrollment.store_core import EnrollmentStore, corrupt
from hostkeeper_enrollment.store_errors import (
    IssueError,
    PollError,
    REASON_APPROVED_NO_HOST,
    REASON_ISSUED_FILE_GONE,
    StoreError,
)
from hostkeeper_enrollment.validity import UnixClock
from hostkeeper_enrollment_store.store import Issued, Request
from log import ArgStr, Field, debug

comptime POLL_DOMAIN = "hostkeeper-enroll-poll-v1"
"""The domain that starts every poll message."""


@fieldwise_init
struct IssuedCertificate(Copyable, Movable):
    """A host certificate the store issued."""

    var request_id: KeyHash
    var round: UInt32
    var host_id: HostId
    var serial: UInt64
    var not_after: UInt64
    """Unix seconds."""
    var certificate_der: List[UInt8]
    """The certificate, DER: the same bytes on every call for one request id and round."""
    var first: Bool
    """The request became issued at this call: its certificate was signed now, or was signed before a crash and is recorded
    issued now. Decided by a write that lands only on the request as read, so one call per request and round says so."""


def poll_message(id: KeyHash, nonce: Span[UInt8, _]) -> List[UInt8]:
    """The bytes a poll for request `id` with `nonce` signs: the domain, 0x00, the id as 64 lower-case hex characters, 0x00, the
    nonce."""
    var message = List[UInt8]()
    for byte in String(POLL_DOMAIN).as_bytes():
        message.append(byte)
    message.append(0)
    for byte in id.to_hex().as_bytes():
        message.append(byte)
    message.append(0)
    for i in range(len(nonce)):
        message.append(nonce[i])
    return message^


def _view_of(request_id: KeyHash, host_id: HostId, issued: Issued, first: Bool) -> IssuedCertificate:
    return IssuedCertificate(
        request_id.copy(),
        issued.round,
        host_id,
        issued.serial,
        issued.not_after,
        issued.certificate_der.copy(),
        first,
    )


def _issue_once[
    R: Records, C: UnixClock
](
    mut store: EnrollmentStore[R],
    ca: Ca[C],
    request_id: KeyHash,
    mut refusal: Optional[IssueError],
    mut out: Optional[IssuedCertificate],
) raises StoreError:
    """One decision of `issue`: its answer in `out`, or the refusal of the operation in `refusal`; a store failure is raised."""
    refusal = Optional[IssueError]()
    out = Optional[IssuedCertificate]()
    var seen = List[Seen]()
    var found = store.saw_request(request_id, seen)
    if not found:
        refusal = Optional[IssueError](IssueError.unknown_request())
        return
    var row = found.take()
    if row.state == STATE_DENIED:
        refusal = Optional[IssueError](IssueError.denied())
        return
    # An expired request is not approved either, and never will be: its host polls "pending" until it posts its key again,
    # which starts the request over.
    if is_waiting_state(row.state) or row.state == STATE_EXPIRED:
        refusal = Optional[IssueError](IssueError.not_approved(state_debug(row.state)))
        return
    var named = row.host_id()
    if not named:
        raise corrupt(row.place, String(REASON_APPROVED_NO_HOST))
    var host_id = named.value()
    if store.saw_denied(host_id, seen):
        refusal = Optional[IssueError](IssueError.denied())
        return
    var round = row.pb.round
    var recorded = store.saw_issued(request_id, seen)
    if recorded and recorded.value().round == round:
        var first = row.state != STATE_ISSUED
        if first:
            row.set_state(STATE_ISSUED)
            var writes = List[Record]()
            writes.append(Record.of_request(row.pb))
            store.commit(seen, writes)
        out = Optional[IssuedCertificate](_view_of(request_id, host_id, recorded.value(), first))
        return
    if row.state == STATE_ISSUED:
        raise corrupt(row.place, String(REASON_ISSUED_FILE_GONE))
    if row.pb.serial == 0:
        row.pb.serial = store.records.take_serial(seen, Optional[Request](row.pb.copy()))
        # The request is now as reserved: what the certificate's commit expects of it.
        var reserved = List[Seen]()
        for i in range(len(seen)):
            if seen[i].key.kind != RecordKey.REQUEST:
                reserved.append(seen[i].copy())
        reserved.append(Seen.of(RecordKey.request(request_id), Record.of_request(row.pb.copy())))
        seen = reserved^
    var made = Optional[Certificate]()
    try:
        made = Optional[Certificate](ca.issue_host(host_id, row.key, store.host_validity_secs, row.pb.serial))
    except e:
        refusal = Optional[IssueError](IssueError.of_sign(e))
        return
    var certificate = made.take()
    var issued = Issued(
        SCHEMA,
        request_id.as_bytes(),
        round,
        certificate.serial,
        certificate.der.copy(),
        host_id.as_str(),
        certificate.not_after,
    )
    row.set_state(STATE_ISSUED)
    var writes = List[Record]()
    writes.append(Record.of_issued(issued))
    writes.append(Record.of_request(row.pb))
    store.commit(seen, writes)
    out = Optional[IssuedCertificate](_view_of(request_id, host_id, issued, True))


def issue[
    R: Records, C: UnixClock
](mut store: EnrollmentStore[R], ca: Ca[C], id: KeyHash) raises IssueError -> IssuedCertificate:
    """The certificate of the approved request `id`, made by `ca` at the first call of its round, valid
    `store.host_validity_secs` from then, and read back at every later one (a poll issues lazily).

    Raises `NOT_APPROVED` while the request waits for an operator, or after it expired (the poll answers "pending"), `DENIED`
    when the request or its host is denied, `UNKNOWN_REQUEST`, `SIGN`, and `STORE`, also for an issued request whose certificate
    record is gone (nothing is signed again)."""
    var refusal = Optional[IssueError]()
    var out = Optional[IssuedCertificate]()
    for attempt in range(DECISION_RUNS):
        try:
            _ = store.records.lock()
        except e:
            raise IssueError.of_store(e)
        var done = False
        try:
            _issue_once(store, ca, id, refusal, out)
            done = True
        except e:
            if not e.raced() or attempt == DECISION_RUNS - 1:
                raise IssueError.of_store(e)
            debug[
                "another writer changed a record this decision read: again",
                "hostkeeper_enrollment.store_issue",
            ](Field("run", ArgStr(String(attempt + 1))))
        if done:
            break
    if refusal:
        raise refusal.take()
    return out.take()


def verify_poll[
    R: Records
](
    store: EnrollmentStore[R],
    id: KeyHash,
    nonce: Span[UInt8, _],
    signature: Span[UInt8, _],
    now: UInt64,
) raises PollError -> RequestView:
    """Checks that `signature` is the poll signature of request `id` over `nonce`, made by the key the request was posted with,
    and answers the request. Raises `BAD_NONCE_LENGTH` for a nonce outside 16 to 64 bytes (checked first), `UNKNOWN_REQUEST`,
    `BAD_SIGNATURE`, `STORE`."""
    if len(nonce) < MIN_NONCE_BYTES or len(nonce) > MAX_NONCE_BYTES:
        raise PollError.bad_nonce_length(len(nonce))
    var row = Optional[RequestRow]()
    try:
        row = store.load_request(id)
    except e:
        raise PollError.of_store(e)
    if not row:
        raise PollError.unknown_request()
    if not row.value().key.verify(Span(poll_message(id, nonce)), signature):
        raise PollError.bad_signature()
    try:
        return view_of_request(row.value().pb, now)
    except e:
        raise PollError.of_store(e)
