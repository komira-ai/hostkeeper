# =============================================================================
# test_audit.mojo -- the audit of a request's life: the request, the operator's approval, the certificate's first issue, a renewal
# and a second request, each one entry in order, at the time the enrollment's clock says, and none carrying a CSR, a key, a nonce or
# a signature.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/tests/audit.rs, test by test:
#
#   enrollment_lifecycle_is_audited                                         -> test_enrollment_lifecycle_is_audited
#   a_renewal_request_names_its_host_and_a_duplicate_claim_says_so          -> test_a_renewal_request_names_its_host_and_a_duplicate_claim_says_so
#
# What differs from the Rust file, and why:
#
# - The Rust lifecycle test reads the entries back through the coordinator's `Audit.List` (the ops store, step H9) and the approval
#   goes through the coordinator's operator service, which also writes the `assign` entry of the host's placement. Here the audit
#   goes to the `EnrollmentOps` port (the ops store is not in Mojo yet), whose in-memory `MemoryOps` keeps the entries and the time each was written at, and
#   the approval is the plain `approve` function; so the entries are the same minus `assign` (the operator service's, H11) and the
#   actors are the entries' `by` names (`coordinator`, and the operator's name for the approval) instead of the numbered Actor.
# - The serial numbers are read from the certificates (the audit must say the serial the certificate has) rather than written as
#   3 and 4: the Rust coordinator took serial 2 for its server certificate at its start, and which serial an enrollment starts at is
#   not this test's subject.
# - Beyond the Rust file: an audit that cannot be written (the ops port fails) never fails the call it records (failures
#   are logged, never raised), and the next entry is written.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower
from crypto.cert import X509Certificate, x509_parse_certificate

from hostkeeper_coordinator_enrollment.approve import ApproveInput, approve
from hostkeeper_coordinator_enrollment.testing import (
    Rig,
    enroll_request,
    enrolled,
)
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.testing import HostKey, NOW
from hostkeeper_proto.agent import EnrollState, PollRequest, PollState, RenewRequest

comptime TestRig = Rig[MemoryRecords]
comptime OPERATOR = "operator"
comptime COORDINATOR = "coordinator"


def _unsigned(key: HostKey) raises -> PollRequest:
    return PollRequest(key.key_hash().to_hex(), List[UInt8](), List[UInt8]())


def _serial(der: List[UInt8]) raises -> UInt64:
    var cert = x509_parse_certificate(Span(der))
    var out = UInt64(0)
    for i in range(len(cert.serial_number)):
        out = out * 256 + UInt64(cert.serial_number[i])
    return out


def _approval(key: HostKey, host: String) raises -> ApproveInput:
    """The operator's approval of `key`'s request as `host`, a storage host running `kbf`."""
    var services = List[String]()
    services.append("kbf")
    return ApproveInput(
        key.key_hash().to_hex(),
        key.key_hash().to_hex(),
        host,
        "storage",
        services^,
        False,
        "new rack",
        "",
        OPERATOR,
    )


def _check(
    entry: AuditEntry, by: String, action: String, node: Optional[String], reason: String, label: String
) raises:
    assert_equal(entry.by, by, label)
    assert_equal(entry.action, action, label)
    if node:
        assert_true(Bool(entry.node_id), label)
        assert_equal(entry.node_id.value(), node.value(), label)
    else:
        assert_false(Bool(entry.node_id), label)
    assert_true(Bool(entry.reason), label)
    assert_equal(entry.reason.value(), reason, label)


def _requested(key: HostKey, host: Optional[String], state: String) raises -> String:
    """The reason of a new request of `key`: round 0, or round 1 when it renews `host`."""
    var round = 1 if host else 0
    return String("request ", key.key_hash().to_hex(), "; round ", round, "; ", state)


# Proves: a request, its approval, the first poll that takes the certificate, a renewal and a second request are audited
# `enroll_requested`, `enroll_approve`, `enroll_issued`, `cert_renewed`, `enroll_requested`, in that order, under `coordinator` (the
# approval under the operator's name), naming the host once there is one, each at the time of the enrollment's clock (NOW + 10, 20,
# 30, 40, 50); a repost of a request, a later poll of an issued request, and a poll still pending write nothing; the serials in the
# entries are the certificates' own; and no reason holds the CSR, the public key, a poll nonce or signature, or a certificate.
# Catches: a state change left out of the audit, an entry for every repost or poll, an entry named after the host's claim instead of
# who made the change, an entry at another time than the enrollment's clock, and a secret in a reason.
def test_enrollment_lifecycle_is_audited() raises:
    var rig = TestRig.memory()
    var before = len(rig.ops.entries())
    var key = HostKey.new()
    var request = enroll_request(key, "machine-1")

    rig.clock.set(NOW + 10)
    _ = rig.enrollment.enroll(request)
    _ = rig.enrollment.enroll(request)
    var waiting = rig.enrollment.poll(_unsigned(key))
    assert_true(len(waiting.nonce) > 0)
    var pending_nonce = waiting.nonce.copy()
    var pending_signature = key.sign_poll(key.key_hash(), Span(pending_nonce))
    var pending = rig.enrollment.poll(
        PollRequest(key.key_hash().to_hex(), pending_nonce.copy(), pending_signature.copy())
    )
    assert_equal(pending.state.number(), PollState.POLL_STATE_PENDING)

    rig.clock.set(NOW + 20)
    _ = approve(rig.enrollment, _approval(key, "s1"), Optional[HostGroups](), OPERATOR)

    rig.clock.set(NOW + 30)
    var challenge = rig.enrollment.poll(_unsigned(key))
    var nonce = challenge.nonce.copy()
    var signature = key.sign_poll(key.key_hash(), Span(nonce))
    var issued = rig.enrollment.poll(
        PollRequest(key.key_hash().to_hex(), nonce.copy(), signature.copy())
    )
    assert_equal(issued.state.number(), PollState.POLL_STATE_ISSUED)
    var again_nonce = rig.enrollment.poll(_unsigned(key)).nonce.copy()
    var again = rig.enrollment.poll(
        PollRequest(
            key.key_hash().to_hex(),
            again_nonce.copy(),
            key.sign_poll(key.key_hash(), Span(again_nonce)),
        )
    )
    assert_true(again.certificate_der == issued.certificate_der)

    rig.clock.set(NOW + 40)
    var renewed = rig.enrollment.renew(
        Span(issued.certificate_der), RenewRequest(key.pending_csr())
    )

    rig.clock.set(NOW + 50)
    var other = HostKey.new()
    var second = enroll_request(other, "machine-2")
    second.image = "hostkeeper-image-2"
    _ = rig.enrollment.enroll(second)

    var entries = rig.ops.entries()
    var times = rig.ops.times()
    assert_equal(len(entries) - before, 5)
    assert_equal(len(times), len(entries))
    var id = key.key_hash().to_hex()
    var none = Optional[String]()
    var s1 = Optional[String]("s1")
    _check(entries[before], COORDINATOR, "enroll_requested", none, _requested(key, none, "pending"), "requested")
    _check(
        entries[before + 1],
        OPERATOR,
        "enroll_approve",
        s1,
        String("request ", id, "; role storage; services kbf; claims machine_id=machine-1; new rack"),
        "approved",
    )
    _check(
        entries[before + 2],
        COORDINATOR,
        "enroll_issued",
        s1,
        String("request ", id, "; round 0; serial ", _serial(issued.certificate_der)),
        "issued",
    )
    _check(
        entries[before + 3],
        COORDINATOR,
        "cert_renewed",
        s1,
        String("serial ", _serial(renewed.certificate_der)),
        "renewed",
    )
    _check(entries[before + 4], COORDINATOR, "enroll_requested", none, _requested(other, none, "pending"), "second")
    assert_true(_serial(renewed.certificate_der) != _serial(issued.certificate_der))

    var offsets: List[UInt64] = [10, 20, 30, 40, 50]
    for i in range(5):
        assert_equal(times[before + i], NOW + offsets[i], String(i))

    var secrets = List[String]()
    secrets.append(hex_lower(Span(request.csr_der)))
    var pending_csr = key.pending_csr()
    secrets.append(hex_lower(Span(pending_csr)))
    secrets.append(hex_lower(Span(nonce)))
    secrets.append(hex_lower(Span(pending_nonce)))
    secrets.append(hex_lower(Span(signature)))
    secrets.append(hex_lower(Span(pending_signature)))
    secrets.append(hex_lower(Span(issued.certificate_der)))
    secrets.append(hex_lower(Span(renewed.certificate_der)))
    for i in range(before, len(entries)):
        var reason = entries[i].reason.value()
        for s in range(len(secrets)):
            assert_false(String(secrets[s][byte=:32]) in reason, reason)


# Proves: a renewal request of an enrolled host (`renewal_of`) is audited naming the host, in the next round (`round 1`); a request
# whose machine id another request holds is audited as `duplicate_claim`, round 0, naming no host; a request the store refuses (a CSR
# that is none) writes nothing.
# Catches: a renewal audited without its host, a duplicate claim audited as pending, and an entry for a request the store refused.
def test_a_renewal_request_names_its_host_and_a_duplicate_claim_says_so() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    _ = enrolled(rig, key, "machine-1", "s1")
    var before = len(rig.ops.entries())

    var renewal = enroll_request(key, "machine-1")
    renewal.renewal_of = "s1"
    var answer = rig.enrollment.enroll(renewal)
    assert_equal(answer.state.number(), EnrollState.ENROLL_STATE_PENDING)
    var twin = HostKey.new()
    var duplicate = rig.enrollment.enroll(enroll_request(twin, "machine-1"))
    assert_equal(duplicate.state.number(), EnrollState.ENROLL_STATE_DUPLICATE_CLAIM)
    var broken = enroll_request(HostKey.new(), "machine-3")
    broken.csr_der = List[UInt8]()
    broken.csr_der.append(0x30)
    var refused = False
    try:
        _ = rig.enrollment.enroll(broken)
    except:
        refused = True
    assert_true(refused)

    var entries = rig.ops.entries()
    assert_equal(len(entries) - before, 2)
    var none = Optional[String]()
    _check(
        entries[before],
        COORDINATOR,
        "enroll_requested",
        Optional[String]("s1"),
        _requested(key, Optional[String]("s1"), "pending"),
        "renewal",
    )
    _check(
        entries[before + 1],
        COORDINATOR,
        "enroll_requested",
        none,
        _requested(twin, none, "duplicate_claim"),
        "duplicate",
    )


# Proves: an audit entry the ops port cannot write does not fail the call that made it: the Enroll is answered and recorded, the
# entry is missing, and the next request is audited as usual.
# Catches: an audit failure turned into a failed Enroll (a host could not enroll while the audit store is down), and an audit
# failure that stops later entries from being written.
def test_an_audit_that_cannot_be_written_does_not_fail_the_call() raises:
    var rig = TestRig.memory()
    var first = HostKey.new()
    var second = HostKey.new()
    var third = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(first, "machine-1"))
    assert_equal(len(rig.ops.entries()), 1)

    rig.ops.fail_at(2)
    var answer = rig.enrollment.enroll(enroll_request(second, "machine-2"))
    assert_equal(answer.state.number(), EnrollState.ENROLL_STATE_PENDING)
    assert_equal(len(rig.ops.entries()), 1)
    assert_equal(len(rig.enrollment.store.pending(rig.clock.now_unix())), 2)

    _ = rig.enrollment.enroll(enroll_request(third, "machine-3"))
    var entries = rig.ops.entries()
    assert_equal(len(entries), 2)
    _check(
        entries[1],
        COORDINATOR,
        "enroll_requested",
        Optional[String](),
        _requested(third, Optional[String](), "pending"),
        "third",
    )


# Proves: an approval answers the audit entry it wrote, as the ops port numbered it (`enroll_approve`, by the operator, with the
# approval's reason), the same entry the port holds; the answer of an approval whose entry the port could not write carries none.
# Catches: an approval that audits but hides the entry from the operator's answer, or one that answers an entry it never wrote.
def test_an_approval_answers_the_entry_it_wrote() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(key, "machine-1"))
    var approved = approve(rig.enrollment, _approval(key, "s1"), Optional[HostGroups](), OPERATOR)
    var entries = rig.ops.entries()
    assert_true(Bool(approved.entry))
    assert_equal(approved.entry.value().action, "enroll_approve")
    assert_equal(approved.entry.value().by, OPERATOR)
    assert_equal(approved.entry.value().seq, entries[len(entries) - 1].seq)

    var second = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(second, "machine-2"))
    rig.ops.fail_at(len(rig.ops.entries()) + 1)
    var unwritten = approve(rig.enrollment, _approval(second, "s2"), Optional[HostGroups](), OPERATOR)
    assert_false(Bool(unwritten.entry))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
