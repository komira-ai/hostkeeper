# =============================================================================
# test_store_issue.mojo -- polling and issuing in the enrollment store: the poll's
# signed message, the certificate a poll returns again, the validity a store issues
# for, one certificate and one serial per request and round, and the host
# certificate read back only when this CA signed it.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/tests/store.rs (`a_poll_signature_is_
# checked_over_the_documented_message_and_nothing_else`, `a_poll_after_issue_returns_
# the_same_certificate`, `a_store_issues_host_certificates_for_the_validity_it_was_
# given`), tests/records.rs (`one_certificate_and_one_serial_per_request_and_round_
# over_the_files_and_the_fake`, the fake's half) and tests/reads.rs (`a_host_
# certificate_is_read_back_only_when_this_ca_signed_it`), over `MemoryRecords` (the
# Mojo coordinator serves Postgres only: "a file" is a record, and a store "opened
# again" is a second store over a copy of the records handle). The CA is the fixture
# CA of `fixtures/ca` read through `testing.fixture_ca`, its clock a `SettableClock`;
# nothing here reads the wall clock. Certificates are parsed back with komira's
# `crypto.cert`.
#
# Not ported, by reason:
# - records.rs: the files half of the one-certificate test (`FileRecords`, Decision
#   D5: the Mojo coordinator serves Postgres only), and the second `Kept` it loops over.
# - store.rs `a_poll_after_issue_returns_the_same_certificate`: the removal of the
#   certificate's file is the removal of the certificate's record (`forget_issued`).
# - reads.rs `a_host_certificate_is_read_back_only_when_this_ca_signed_it`: the
#   server certificate names DNS names alone (komira's template has no IP subjectAltName).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import DerTime, x509_parse_certificate

from hostkeeper_enrollment.bundle import CaBundle
from hostkeeper_enrollment.issue import Ca, HOST_VALIDITY_SECS
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.profile import P256Key
from hostkeeper_enrollment.records import (
    FIRST_SERIAL,
    MAX_NONCE_BYTES,
    MIN_NONCE_BYTES,
)
from hostkeeper_enrollment.record_key import Record, Seen
from hostkeeper_enrollment.rows import RequestView, STATE_APPROVED
from hostkeeper_enrollment.store_approve import approve
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_errors import (
    IssueError,
    PollError,
    REASON_ISSUED_FILE_GONE,
    StoreError,
)
from hostkeeper_enrollment.store_issue import (
    IssuedCertificate,
    POLL_DOMAIN,
    issue,
    poll_message,
    verify_poll,
)
from hostkeeper_enrollment.store_post import allocate_serial, post
from hostkeeper_enrollment.store_reject import deny
from hostkeeper_enrollment.testing import (
    HostKey,
    NOW,
    SettableClock,
    decision,
    fixture_ca,
    forget_issued,
    host_id,
    new_request,
    renewal_request,
)
from hostkeeper_enrollment_store.store import RequestState

comptime Store = EnrollmentStore[MemoryRecords]


def _store(records: MemoryRecords) -> Store:
    """A store over the records: a second one over a copy of the handle is the same store opened again."""
    return Store(records.copy())


def _unix(t: DerTime) -> UInt64:
    """The unix seconds of a certificate's time (days from civil, Howard Hinnant)."""
    var y = Int(t.year)
    var m = Int(t.month)
    var d = Int(t.day)
    if m <= 2:
        y -= 1
    var era = y // 400
    var yoe = y - era * 400
    var doy = (153 * ((m + 9) % 12) + 2) // 5 + d - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    var days = era * 146097 + doe - 719468
    return UInt64(days * 86400 + Int(t.hour) * 3600 + Int(t.minute) * 60 + Int(t.second))


def _post(mut store: Store, key: HostKey, machine_id: String) raises -> KeyHash:
    return post(store, new_request(key, machine_id), NOW).view.request_id.copy()


def _view(mut store: Store, id: KeyHash, now: UInt64) raises -> RequestView:
    var held = store.request(id, now)
    if not held:
        raise Error(String("no request ") + id.to_hex())
    return held.take()


def _poll_refusal(
    mut store: Store, id: KeyHash, nonce: List[UInt8], signature: List[UInt8]
) raises -> PollError:
    var caught = Optional[PollError]()
    try:
        _ = verify_poll(store, id, Span(nonce), Span(signature), NOW)
    except e:
        caught = Optional[PollError](e^)
    if not caught:
        raise Error("the poll was accepted")
    return caught.take()


def _issue_refusal(mut store: Store, ca: Ca[SettableClock], id: KeyHash) raises -> IssueError:
    var caught = Optional[IssueError]()
    try:
        _ = issue(store, ca, id)
    except e:
        caught = Optional[IssueError](e^)
    if not caught:
        raise Error("a certificate was issued")
    return caught.take()


def _filled(byte: UInt8, count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(count):
        out.append(byte)
    return out^


def _concat3(a: List[UInt8], b: List[UInt8], c: List[UInt8]) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(a.copy())
    out.extend(b.copy())
    out.extend(c.copy())
    return out^


def _text(value: String) -> List[UInt8]:
    return List[UInt8](value.as_bytes())


def _zero() -> List[UInt8]:
    var out = List[UInt8]()
    out.append(0)
    return out^


def _approved(mut store: Store, host: String) raises -> KeyHash:
    """A request of a new key for `host`, posted and approved."""
    var id = _post(store, HostKey.new(), host)
    _ = approve(store, id, id, decision(host, False), NOW)
    return id^


def _same_issue(a: IssuedCertificate, b: IssuedCertificate) -> Bool:
    """Everything of two answers but `first`."""
    return (
        a.request_id == b.request_id
        and a.round == b.round
        and a.host_id == b.host_id
        and a.serial == b.serial
        and a.not_after == b.not_after
        and a.certificate_der == b.certificate_der
    )


# Proves: the poll message is the domain, a zero byte, the 64-digit request id, a
# zero byte and the nonce, and a signature of that message by the request's key
# verifies; a signature of the bare nonce, of another request's message, of the
# message without its separators or without its domain, by another key, or that is
# no signature is refused `bad_signature`; a nonce of 15 or 65 bytes is refused with
# `the nonce is N bytes, not 16 to 64` even with a good signature, and one of 16 or 64
# is read; a poll for an id nothing was posted under is `unknown_request`.
# Catches: a poll message that leaves out the domain, a separator or the request id,
# a signature by another key being accepted, and a nonce outside 16 to 64 bytes read.
def test_a_poll_signature_is_checked_over_the_documented_message_and_nothing_else() raises:
    var store = _store(MemoryRecords())
    var key = HostKey.new()
    var id = _post(store, key, "m-1")
    var other_id = _post(store, HostKey.new(), "m-2")
    var nonce = _filled(7, 32)
    var message = poll_message(id, Span(nonce))
    var documented = _concat3(
        _concat3(_text(POLL_DOMAIN), _zero(), _text(id.to_hex())), _zero(), nonce
    )
    assert_equal(message, documented)
    assert_equal(POLL_DOMAIN, "hostkeeper-enroll-poll-v1")
    var prefix = _concat3(_text(POLL_DOMAIN), _zero(), List[UInt8]())
    assert_equal(List[UInt8](message[: len(prefix)]), prefix)
    _ = verify_poll(store, id, Span(nonce), Span(key.sign(Span(message))), NOW)

    var no_separators = _concat3(_text(POLL_DOMAIN), _text(id.to_hex()), nonce)
    var no_domain = _concat3(_concat3(_zero(), _text(id.to_hex()), _zero()), nonce, List[UInt8]())
    var refused = List[List[UInt8]]()
    refused.append(key.sign(Span(nonce)))
    refused.append(key.sign(Span(poll_message(other_id, Span(nonce)))))
    refused.append(key.sign(Span(no_separators)))
    refused.append(key.sign(Span(no_domain)))
    refused.append(HostKey.new().sign(Span(message)))
    refused.append(_text("not a signature"))
    for i in range(len(refused)):
        var err = _poll_refusal(store, id, nonce, refused[i])
        assert_equal(err.kind, PollError.BAD_SIGNATURE, String(i))
        assert_equal(err.token(), "bad_signature", String(i))
        assert_equal(
            String(err),
            "bad_signature: the signature does not verify under the request's key",
        )
    var lengths = List[Int]()
    lengths.append(MIN_NONCE_BYTES - 1)
    lengths.append(MAX_NONCE_BYTES + 1)
    for i in range(len(lengths)):
        var short = _filled(1, lengths[i])
        var signature = key.sign(Span(poll_message(id, Span(short))))
        var err = _poll_refusal(store, id, short, signature)
        assert_equal(err.kind, PollError.BAD_NONCE_LENGTH, String(lengths[i]))
        assert_equal(err.token(), "bad_signature")
        assert_equal(
            String(err),
            "bad_signature: the nonce is "
            + String(lengths[i])
            + " bytes, not 16 to 64",
        )
    assert_equal(MIN_NONCE_BYTES, 16)
    assert_equal(MAX_NONCE_BYTES, 64)
    var bounds = List[Int]()
    bounds.append(MIN_NONCE_BYTES)
    bounds.append(MAX_NONCE_BYTES)
    for i in range(len(bounds)):
        var bound = _filled(2, bounds[i])
        _ = verify_poll(
            store, id, Span(bound), Span(key.sign(Span(poll_message(id, Span(bound))))), NOW
        )  # a nonce at a bound
    var unknown = KeyHash.of_spki(String("no such key").as_bytes())
    var missing = _poll_refusal(
        store, unknown, nonce, key.sign(Span(poll_message(unknown, Span(nonce))))
    )
    assert_equal(missing.kind, PollError.UNKNOWN_REQUEST)
    assert_equal(missing.token(), "unknown_request")


# Proves: an approved request is issued once (`first`), a later issue of it, also
# from a store opened again and with the CA's clock moved on, returns the same
# certificate bytes, serial, host id, validity and round and is not `first`; the
# first certificate has serial 2, the host id, a validity of seven days from the
# issue and round 0; the request reads as issued and the next serial is 3; a pending
# request cannot be issued (`the request is Pending, not approved`), nor an id nothing
# was posted under (`unknown_request`); and an issued request whose certificate
# record is gone is refused as a store failure, never signed again.
# Catches: a second poll that mints a new certificate instead of returning the same
# bytes, a later poll or one after a reopen told it is the first issue, and a
# certificate signed again for a request whose record is gone.
def test_a_poll_after_issue_returns_the_same_certificate() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    var id = _post(store, key, "m-1")
    var pending = _issue_refusal(store, ca, id)
    assert_equal(pending.kind, IssueError.NOT_APPROVED)
    assert_equal(String(pending), "the request is Pending, not approved")
    _ = approve(store, id, id, decision("web-1", False), NOW)
    var first = issue(store, ca, id)
    clock.set(NOW + 3600)
    var second = issue(store, ca, id)
    var reopened = _store(records)
    var third = issue(reopened, ca, id)
    assert_true(first.first)
    assert_false(second.first)
    assert_false(third.first)
    assert_true(_same_issue(first, second))
    assert_true(_same_issue(first, third))
    assert_equal(first.serial, UInt64(2))
    assert_equal(first.host_id.as_str(), "web-1")
    assert_equal(first.not_after, NOW + HOST_VALIDITY_SECS)
    assert_equal(first.round, UInt32(0))
    assert_true(Bool(records.issued(id)))
    assert_equal(_view(store, id, NOW + 3600).state, "issued")
    var unknown = _issue_refusal(store, ca, KeyHash.of_spki(String("no such key").as_bytes()))
    assert_equal(unknown.kind, IssueError.UNKNOWN_REQUEST)
    assert_equal(unknown.token(), "unknown_request")
    assert_equal(allocate_serial(store), UInt64(3))
    # An issued request whose certificate record is gone is refused, never signed again.
    forget_issued(records, id)
    var gone = _issue_refusal(store, ca, id)
    assert_equal(gone.kind, IssueError.STORE)
    assert_equal(gone.store.value().detail, REASON_ISSUED_FILE_GONE)
    assert_equal(gone.token(), "store_failed")


# Proves: a store issues host certificates for the validity it was given (60 seconds
# and the seven-day default both appear in the certificate's `notBefore` and
# `notAfter` and in the answer); a validity of 0 seconds, or one second over the
# seven-day cap, is refused with the CA's reason, writes no certificate and leaves
# the request approved; and the same request is issued once a validity the CA takes
# is given.
# Catches: a store that issues for another time than the validity it was given (or
# than seven days when given none), and one given a validity the CA refuses that
# writes a certificate anyway.
def test_a_store_issues_host_certificates_for_the_validity_it_was_given() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var records = MemoryRecords()
    var store = _store(records)
    assert_equal(store.host_validity_secs, HOST_VALIDITY_SECS)
    var secs_list = List[UInt64]()
    secs_list.append(60)
    secs_list.append(HOST_VALIDITY_SECS)
    var hosts = List[String]()
    hosts.append("web-1")
    hosts.append("web-2")
    var ids = List[KeyHash]()
    for n in range(len(secs_list)):
        var id = _approved(store, hosts[n])
        ids.append(id.copy())
        var sized = _store(records).with_host_validity_secs(secs_list[n])
        assert_equal(sized.host_validity_secs, secs_list[n])
        var issued = issue(sized, ca, id)
        assert_equal(issued.not_after, NOW + secs_list[n], String(secs_list[n]))
        var parsed = x509_parse_certificate(Span(issued.certificate_der))
        assert_equal(_unix(parsed.not_before), NOW, String(secs_list[n]))
        assert_equal(_unix(parsed.not_after), NOW + secs_list[n], String(secs_list[n]))
    var id = _approved(store, "web-3")
    var refused_secs = List[UInt64]()
    refused_secs.append(0)
    refused_secs.append(HOST_VALIDITY_SECS + 1)
    for n in range(len(refused_secs)):
        var sized = _store(records).with_host_validity_secs(refused_secs[n])
        var err = _issue_refusal(sized, ca, id)
        assert_equal(err.kind, IssueError.SIGN, String(refused_secs[n]))
        if refused_secs[n] == 0:
            assert_equal(String(err), "a certificate needs a validity of at least one second")
        else:
            assert_equal(
                String(err),
                "validity_over_cap: 604801 seconds asked for, at most 604800 allowed",
            )
        assert_equal(_view(store, id, NOW).state, "approved", String(refused_secs[n]))
    assert_true(Bool(records.issued(ids[0])))
    assert_true(Bool(records.issued(ids[1])))
    assert_false(Bool(records.issued(id)))  # no certificate of a refused validity
    var last = _store(records).with_host_validity_secs(60)
    assert_equal(issue(last, ca, id).not_after, NOW + 60)  # issued at last


# Proves: one certificate and one serial are made per request and round: the first
# issue signs with the first serial, a repeat and a repeat after a restart give the
# same bytes and serial and are not the first, a second request gets the next serial,
# and a renewal's round gets a serial of its own and a certificate of its own, after
# which the next serial taken is the one after.
# Catches: a certificate signed twice, or a serial taken twice, for one request and
# round.
def test_one_certificate_and_one_serial_per_request_and_round_over_the_fake() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    var id = _post(store, key, "m-1")
    _ = approve(store, id, id, decision("web-1", False), NOW)
    var first = issue(store, ca, id)
    assert_true(first.first)
    assert_equal(first.serial, FIRST_SERIAL)
    var again = issue(store, ca, id)
    var reopened = _store(records)
    var restarted = issue(reopened, ca, id)
    assert_false(again.first)
    assert_false(restarted.first)
    assert_true(_same_issue(first, again))
    assert_true(_same_issue(first, restarted))

    var next_store = _store(records)
    var other = HostKey.new()
    var second = _post(next_store, other, "m-2")
    _ = approve(next_store, second, second, decision("web-2", False), NOW)
    assert_equal(issue(next_store, ca, second).serial, FIRST_SERIAL + 1)

    var renewed = post(next_store, renewal_request(key, "m-1", "web-1"), NOW)
    assert_true(renewed.view.request_id == id)
    assert_equal(renewed.view.round, UInt32(1))
    _ = approve(next_store, id, id, decision("web-1", False), NOW)
    var next = issue(next_store, ca, id)
    assert_true(next.first)
    assert_equal(next.round, UInt32(1))
    assert_equal(next.serial, FIRST_SERIAL + 2)
    assert_true(next.certificate_der != first.certificate_der)
    assert_equal(allocate_serial(next_store), FIRST_SERIAL + 3)


# Proves: the CA's bundle reads a host certificate back (its host id and its key)
# only when this CA signed it as a host's client certificate: another CA's
# certificate for the same host and key, this CA's server certificate, bytes that
# are no certificate, and a bundle that is no CA certificate all read as none.
# Catches: a certificate read as a host's when another CA signed it, when it is the
# coordinator's server certificate, when it is not a certificate, or when the bundle
# is not a CA certificate; and a host certificate of this CA read with the wrong host
# or key.
def test_a_host_certificate_is_read_back_only_when_this_ca_signed_it() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var other = Ca[SettableClock].make(SettableClock(NOW))
    var key = HostKey.new()
    var spki = key.spki()
    var p256 = P256Key.from_spki(Span(spki))
    var host = ca.issue_host(host_id("web-1"), p256, HOST_VALIDITY_SECS, 7)
    var bundle = ca.bundle()
    var read = bundle.host_certificate(Span(host.der))
    assert_true(Bool(read))
    assert_equal(read.value().host_id.as_str(), "web-1")
    assert_true(read.value().key == p256)

    var foreign = other.issue_host(host_id("web-1"), p256, HOST_VALIDITY_SECS, 7)
    assert_false(Bool(bundle.host_certificate(Span(foreign.der))))

    var names = List[String]()
    names.append("coordinator.example")
    var server = ca.issue_server(p256, names, 3600, 8)
    assert_false(Bool(bundle.host_certificate(Span(server.der))))
    assert_false(Bool(bundle.host_certificate(Span(_text("not a certificate")))))

    var not_a_ca = CaBundle.of(_text("not a certificate"))
    assert_false(Bool(not_a_ca.host_certificate(Span(host.der))))


def _unsettle(records: MemoryRecords, id: KeyHash) raises:
    """Writes the request `id` back as approved, as a writer that did not see its certificate would leave it."""
    var held = records.request(id)
    var pb = held.take()
    pb.state = RequestState(STATE_APPROVED)
    var writes = List[Record]()
    writes.append(Record.of_request(pb))
    records.commit(List[Seen](), writes)


# Proves: a request left approved for a host that is denied is refused `denied` and no certificate is signed or kept; a request
# left approved with its certificate already kept answers that certificate (not signed again, the first answer of the request
# since it was left) and marks the request issued again.
# Catches: a host denied after its request was approved that is still issued a certificate, and a certificate signed twice for
# a request whose state was written back.
def test_a_request_left_approved_is_refused_for_a_denied_host_and_answered_from_its_certificate() raises:
    var ca = fixture_ca(SettableClock(NOW))
    var records = MemoryRecords()
    var store = _store(records)
    var denied_id = _approved(store, "web-1")
    assert_true(deny(store, host_id("web-1")))
    _unsettle(records, denied_id)
    var refused = _issue_refusal(store, ca, denied_id)
    assert_equal(refused.kind, IssueError.DENIED)
    assert_false(Bool(records.issued(denied_id)))

    var id = _approved(store, "web-2")
    var first = issue(store, ca, id)
    assert_true(first.first)
    _unsettle(records, id)
    var again = issue(store, ca, id)
    assert_true(again.first)
    assert_true(_same_issue(first, again))
    assert_equal(_view(store, id, NOW).state, "issued")
    assert_false(issue(store, ca, id).first)


# Proves: an issue and a poll over records whose first operation fails are refused as store failures (`store_failed`), the
# failure naming the operation, and a poll of a request whose renewal names a host id that is not one is refused as a store
# failure naming the request's record, though its signature is good.
# Catches: a failure of the records answered as a certificate or as a poll of a request that does not exist, and a request that
# names no host to renew read as a request of no renewal.
def test_an_issue_and_a_poll_over_failing_or_corrupt_records_are_store_failures() raises:
    var ca = fixture_ca(SettableClock(NOW))
    var records = MemoryRecords()
    var store = _store(records)
    var key = HostKey.new()
    var id = _post(store, key, "m-1")
    _ = approve(store, id, id, decision("web-1", False), NOW)

    records.reset_count()
    records.fail_at(records.count() + 1)
    var issue_refused = _issue_refusal(store, ca, id)
    records.fail_at(0)
    assert_equal(issue_refused.kind, IssueError.STORE)
    assert_equal(issue_refused.token(), "store_failed")
    assert_equal(String(issue_refused.store.value()), "cannot use memory/lock: injected failure at operation 1")

    var nonce = _filled(7, 16)
    var signature = key.sign_poll(id, Span(nonce))
    records.reset_count()
    records.fail_at(records.count() + 1)
    var poll_refused = _poll_refusal(store, id, nonce, signature)
    records.fail_at(0)
    assert_equal(poll_refused.kind, PollError.STORE)
    assert_equal(String(poll_refused.store.value()), "cannot use memory/request: injected failure at operation 1")

    var held = records.request(id)
    var pb = held.take()
    pb.renewal_of = String("NOT A HOST ID!")
    var writes = List[Record]()
    writes.append(Record.of_request(pb))
    records.commit(List[Seen](), writes)
    var corrupt = _poll_refusal(store, id, nonce, signature)
    assert_equal(corrupt.kind, PollError.STORE)
    assert_equal(corrupt.store.value().kind, StoreError.CORRUPT)
    assert_equal(corrupt.store.value().path, "memory/requests/" + id.to_hex())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
