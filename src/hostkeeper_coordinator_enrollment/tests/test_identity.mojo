# =============================================================================
# test_identity.mojo -- who a client certificate names, whether that host is admitted, and what a denied, a replaced, a duplicate or
# an unreadable host is allowed.
# =============================================================================
#
# The port of the parts of crates/hostkeeper-coordinator/src/enrollment/tests/heartbeat.rs that need the enrollment alone:
#
#   a_denied_host_is_refused_at_handshake_and_cannot_renew                                -> test_a_denied_host_is_refused_and_cannot_renew
#   an_enrolled_certificate_names_its_host_and_a_broken_store_file_fails_closed           -> test_an_enrolled_certificate_names_its_host_and_role
#                                                                                           test_a_host_row_that_cannot_be_read_is_not_admitted
#                                                                                           test_a_deny_row_that_cannot_be_read_is_not_admitted
#   two_live_daemons_on_one_id_are_duplicate                                              -> test_two_live_daemons_on_one_id_are_duplicate
#
# Not ported, and why (the rest of heartbeat.rs is the Coordinator's, steps H9 and H11):
#
# - a_retired_host_mid_update_frees_its_slot_when_final, a_farm_host_is_not_tracked_and_a_final_report_releases_only_a_final_host,
#   a_deny_row_that_cannot_be_made_final_still_frees_the_slot and a_host_is_released_only_when_no_update_or_order_of_it_is_in_flight:
#   fleet slots and the final report of an update (the Coordinator's fleet).
# - The 403 answers of the heartbeat route, its unread body and the heartbeat's reply `nothing` for a duplicate: the HTTP surface and
#   the heartbeat answer (H11, H9). What the enrollment decides is tested instead: the admission, the identity and the renewal.
# - The Rust file corrupts a host file and a deny file on disk (a newer schema); the Mojo records are Postgres rows or the in-memory
#   fake (PLAN S1), so the unreadable record is an injected failure of the store's read (`fail_at`), which fails the Nth counted
#   operation of the look.
# - The Rust `Coordinator::identify` of a store-less coordinator (a plain coordinator holds no enrollment) is the Coordinator's.
# - The restart half of the duplicate test (the mark survives a reopened store) is a file-store case; the Postgres rows' persistence
#   is tested with the records (test_pg_records.mojo, test_records_conformance.mojo).
#
# `identity_of` answers an Admission; a failure to read the store may be raised as an RpcError or answered as not admitted, and what
# the tests hold is that a host that could not be read is never admitted.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.identity import Admission, identity_of
from hostkeeper_coordinator_enrollment.testing import Rig, enroll_request
from hostkeeper_enrollment.issue import Ca, HOST_VALIDITY_SECS
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.profile import check_request
from hostkeeper_enrollment.records import LIVE_WINDOW_SECS
from hostkeeper_enrollment.store_approve import approve as store_approve
from hostkeeper_enrollment.store_reject import deny
from hostkeeper_enrollment.store_running import report_live
from hostkeeper_enrollment.testing import HostKey, NOW, SettableClock, decision, host_id
from hostkeeper_proto.agent import (
    CoordinatorRefusal,
    PollRequest,
    RenewRequest,
)

comptime TestRig = Rig[MemoryRecords]
comptime NOT_ANSWERED = -1


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _unsigned(key: HostKey) raises -> PollRequest:
    return PollRequest(key.key_hash().to_hex(), List[UInt8](), List[UInt8]())


def _web(mut rig: TestRig, key: HostKey, machine_id: String, host: String) raises -> List[UInt8]:
    """`key` enrolled from `machine_id`, approved as `host` (role `web`) and its certificate taken by a poll: the certificate, DER."""
    _ = rig.enrollment.enroll(enroll_request(key, machine_id))
    store_approve(
        rig.enrollment.store,
        key.key_hash(),
        key.key_hash(),
        decision(host, False),
        rig.clock.now_unix(),
    )
    var nonce = rig.enrollment.poll(_unsigned(key)).nonce.copy()
    var id = key.key_hash()
    var issued = rig.enrollment.poll(
        PollRequest(id.to_hex(), nonce.copy(), key.sign_poll(id, Span(nonce)))
    )
    return issued.certificate_der.copy()


def _kind(mut rig: TestRig, der: List[UInt8]) raises -> Int:
    """The kind of the Admission of the certificate, or NOT_ANSWERED when the look raised."""
    try:
        return Int(identity_of(rig.enrollment, Span(der)).kind)
    except:
        return NOT_ANSWERED


def _renew_refusal(mut rig: TestRig, peer: List[UInt8], csr: List[UInt8]) raises -> RpcError:
    var caught = Optional[RpcError]()
    try:
        _ = rig.enrollment.renew(Span(peer), RenewRequest(csr.copy()))
    except e:
        caught = Optional[RpcError](e)
    if not caught:
        raise Error("the Renew was answered")
    return caught.take()


# Proves: the certificate of an approved host is admitted and names `s1` with its role `web`; once the host is denied the same
# certificate is not admitted (`denied`), a host that was not denied is still admitted, and a Renew with the denied host's certificate
# is refused `denied`, while the same Renew before the denial was answered.
# Catches: a denied host answered at its heartbeat, or renewing, with a certificate that has not expired.
def test_a_denied_host_is_refused_and_cannot_renew() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    var certificate = _web(rig, key, "machine-1", "s1")
    var neighbour = HostKey.new()
    var neighbour_certificate = _web(rig, neighbour, "machine-2", "s2")

    var admitted = identity_of(rig.enrollment, Span(certificate))
    assert_equal(admitted.kind, Admission.ADMITTED)
    assert_true(Bool(admitted.identity))
    assert_equal(admitted.identity.value().host_id.as_str(), "s1")
    assert_equal(admitted.identity.value().role.as_str(), "web")
    _ = rig.enrollment.renew(Span(certificate), RenewRequest(key.pending_csr()))

    assert_true(deny(rig.enrollment.store, host_id("s1")))
    assert_equal(_kind(rig, certificate), Int(Admission.DENIED))
    assert_equal(_kind(rig, neighbour_certificate), Int(Admission.ADMITTED))
    assert_equal(
        _renew_refusal(rig, certificate, key.pending_csr()),
        RpcError.refused(CoordinatorRefusal(CoordinatorRefusal.COORDINATOR_REFUSAL_DENIED)),
    )
    # The neighbour is not touched by it.
    _ = rig.enrollment.renew(Span(neighbour_certificate), RenewRequest(neighbour.pending_csr()))


# Proves: a certificate names its host and the role the host was approved for; bytes that are no certificate, a certificate of
# another CA for the same host and key, a certificate of this CA for a host the store holds no approval of, and the certificate of a
# key whose host id an approval with `replace` gave to another key are each not admitted and name nobody (`unknown`), while the
# new key's certificate is admitted as the host.
# Catches: an enrolled certificate read as another host or role, one read without enrollment, a certificate admitted for a host the
# store never approved, and a replaced key still identified as the host.
def test_an_enrolled_certificate_names_its_host_and_role() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    var certificate = _web(rig, key, "machine-1", "s1")
    var look = identity_of(rig.enrollment, Span(certificate))
    assert_equal(look.kind, Admission.ADMITTED)
    assert_equal(look.identity.value().host_id.as_str(), "s1")
    assert_equal(look.identity.value().role.as_str(), "web")

    var not_a_certificate = _bytes("not a certificate")
    assert_equal(_kind(rig, not_a_certificate), Int(Admission.UNKNOWN))

    var csr = key.pending_csr()
    var verified = check_request(Span(csr))
    var stranger = Ca[SettableClock].make(SettableClock(NOW))
    var foreign = stranger.issue_host(host_id("s1"), verified.key(), HOST_VALIDITY_SECS, 9)
    assert_equal(_kind(rig, foreign.der), Int(Admission.UNKNOWN))

    # A certificate this CA signed for a host nobody approved (a certificate of the farm CA is the same case for a host of another
    # CA).
    var ghost = rig.enrollment.ca.issue_host(host_id("ghost"), verified.key(), HOST_VALIDITY_SECS, 99)
    assert_equal(_kind(rig, ghost.der), Int(Admission.UNKNOWN))

    # A new key takes the host id over: the old key's certificate no longer names anyone.
    var second = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(second, "machine-2"))
    store_approve(
        rig.enrollment.store,
        second.key_hash(),
        second.key_hash(),
        decision("s1", True),
        rig.clock.now_unix(),
    )
    assert_equal(_kind(rig, certificate), Int(Admission.UNKNOWN))
    var nonce = rig.enrollment.poll(_unsigned(second)).nonce.copy()
    var id = second.key_hash()
    var issued = rig.enrollment.poll(
        PollRequest(id.to_hex(), nonce.copy(), second.sign_poll(id, Span(nonce)))
    )
    var taken = identity_of(rig.enrollment, Span(issued.certificate_der))
    assert_equal(taken.kind, Admission.ADMITTED)
    assert_equal(taken.identity.value().host_id.as_str(), "s1")


# Proves: when the store cannot read the host's row (the first read of the look fails) the host is not admitted: the look raises or
# answers something other than admitted, and the same certificate is admitted again once the store reads.
# Catches: a host row that cannot be read letting the host be identified, admitted or ordered (an unreadable store must fail
# closed).
def test_a_host_row_that_cannot_be_read_is_not_admitted() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    var certificate = _web(rig, key, "machine-1", "s1")
    rig.enrollment.store.records.reset_count()
    rig.enrollment.store.records.fail_at(1)
    assert_true(_kind(rig, certificate) != Int(Admission.ADMITTED))
    assert_equal(_kind(rig, certificate), Int(Admission.ADMITTED))


# Proves: when the store cannot read the deny row (the second read of the look: the host's row is read first) the host is not
# admitted, and the same certificate is admitted again once the store reads.
# Catches: a deny row that cannot be read letting a possibly denied host be admitted.
def test_a_deny_row_that_cannot_be_read_is_not_admitted() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    var certificate = _web(rig, key, "machine-1", "s1")
    rig.enrollment.store.records.reset_count()
    rig.enrollment.store.records.fail_at(2)
    assert_true(_kind(rig, certificate) != Int(Admission.ADMITTED))
    assert_equal(_kind(rig, certificate), Int(Admission.ADMITTED))


# Proves: two machines reporting one host id within the live window mark the host duplicate (the report that finds the second
# machine answers True, and so does every later report); the mark is read by `is_duplicate`; the host is still identified and
# admitted with its certificate, but a Renew is refused `renewal_not_allowed`; another host is not marked.
# Catches: a host two live daemons speak for being renewed, the duplicate going unmarked when the first report has expired, and a
# duplicate mark that spreads to another host.
def test_two_live_daemons_on_one_id_are_duplicate() raises:
    var rig = TestRig.memory()
    var one = HostKey.new()
    var two = HostKey.new()
    var certificate = _web(rig, one, "machine-1", "s1")
    _ = _web(rig, two, "machine-2", "s2")
    var s1 = host_id("s1")
    assert_false(report_live(rig.enrollment.store, s1, "machine-1", NOW))
    assert_false(report_live(rig.enrollment.store, s1, "machine-1", NOW + 30))
    # A second machine after the window: the first one's report has expired.
    var after = NOW + 30 + LIVE_WINDOW_SECS + 1
    assert_false(report_live(rig.enrollment.store, s1, "machine-2", after))
    var marked = after + LIVE_WINDOW_SECS
    assert_true(report_live(rig.enrollment.store, s1, "machine-1", marked), "two machines within the window")
    assert_true(report_live(rig.enrollment.store, s1, "machine-1", marked))
    assert_true(rig.enrollment.store.is_duplicate(s1, marked))
    assert_false(rig.enrollment.store.is_duplicate(host_id("s2"), marked))

    rig.clock.set(marked)
    assert_equal(_kind(rig, certificate), Int(Admission.ADMITTED))
    assert_equal(
        _renew_refusal(rig, certificate, one.pending_csr()),
        RpcError.refused(
            CoordinatorRefusal(CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED)
        ),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
