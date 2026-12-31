# =============================================================================
# test_approve.mojo -- `Enrollment.Approve` as a plain function over the store: the key hash an approval names, what one
# approval records and audits, `replace`, duplicate claims, every field's refusal, every refusal of the store, a store that
# fails, and the quoting of a host's claims in the audit.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/enrollment/tests/approve.rs (`rpc_approve_with_a_different_key_is_refused_and_
# audited`, `approval_with_another_requests_key_hash_is_refused`, `approval_with_the_right_key_records_host_role_services_
# and_approver`, `replace_revokes_the_old_host_and_is_audited`, `duplicate_claim_request_needs_an_explicit_replace`) and
# approve_refusals.rs (`invalid_host_id_role_and_service_are_refused_with_their_own_tokens`, `every_refusal_of_the_store_is_
# audited_and_changes_nothing`, `a_store_that_fails_refuses_store_failed_and_approves_nothing`, `the_stores_own_refusals_
# keep_their_tokens`, `an_approvals_audit_quotes_the_claims`). The calls are `approve(enrollment, input, held, by)` over an
# in-memory enrollment; the audit is read from the ops port's entries. The host groups are in test_approve_groups.mojo.
#
# Not ported:
# - approve.rs `racing_approve_rpcs_for_one_host_id_admit_one`: it races two threads; the store-level race is the enrollment
#   store's `test_records_raced`.
# - approve.rs `an_approval_whose_audit_did_not_land_is_audited_at_the_next_start` and `an_approval_older_than_the_audit_kept_
#   is_not_audited_again`, and approve_refusals.rs `a_start_that_cannot_read_what_it_would_audit_again_audits_nothing_again`:
#   the start-up repair of the audit belongs to the Coordinator (step H9).
# - What the Rust tests assert of the operator's `assign` audit entry and of the services assigned to the host: the services
#   assignment is the Coordinator's.
# - approve_refusals.rs: the `unmanaged` service case of the first test (the coordinator's `known` filter is the
#   Coordinator's) and the log-line assertions of the third (the log has no capture sink).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.store_errors import ApproveError, MacNonceRefusal, StoreError as EnrollStoreError
from hostkeeper_enrollment.store_reject import deny
from hostkeeper_enrollment.testing import NOW, HostKey, host_id
from hostkeeper_proto.agent import Claims, PollRequest, PollState
from hostkeeper_proto.enrollment import EnrollmentRefusal, ListPendingRequest, PendingEnrollment

from hostkeeper_coordinator_enrollment.approve import ApproveInput, approve, approve_refusal_of, token_of
from hostkeeper_coordinator_enrollment.identity import Admission, identity_of
from hostkeeper_coordinator_enrollment.pending_list import list_pending
from hostkeeper_coordinator_enrollment.testing import Rig, approval, enroll_request, enrolled, signed_poll


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _text(value: Optional[String]) -> String:
    if value:
        return String("some:") + value.value()
    return String("none")


def _none() -> Optional[HostGroups]:
    return Optional[HostGroups]()


def _tried(mut rig: Rig[MemoryRecords], input: ApproveInput) raises -> String:
    """The token the approval is refused with, or `approved`."""
    try:
        _ = approve(rig.enrollment, input, _none(), "operator")
    except refusal:
        return token_of(refusal)
    return String("approved")


def _after(rig: Rig[MemoryRecords], skip: Int) raises -> List[AuditEntry]:
    var all = rig.ops.entries()
    var out = List[AuditEntry]()
    for i in range(skip, len(all)):
        out.append(all[i].copy())
    return out^


def _check(entry: AuditEntry, by: String, action: String, node: Optional[String], reason: String) raises:
    assert_equal(entry.by, by)
    assert_equal(entry.action, action)
    assert_equal(_text(entry.node_id), _text(node))
    assert_equal(_text(entry.reason), String("some:") + reason)


def _refused_line(entry: AuditEntry, node: Optional[String], reason: String) raises:
    _check(entry, "operator", "enroll_approve_refused", node, reason)


def _post(mut rig: Rig[MemoryRecords], key: HostKey, machine: String) raises:
    _ = rig.enrollment.enroll(enroll_request(key, machine))


def _approved_reason(key: HostKey, machine: String) raises -> String:
    return String("request ") + key.key_hash().to_hex() + "; role storage; services kbf; claims machine_id=" + machine + "; new rack"


def _admitted(mut rig: Rig[MemoryRecords], der: List[UInt8]) raises -> Bool:
    """Whether the certificate names an enrolled host that is not denied (a refusal is not admitted either)."""
    try:
        return Int(identity_of(rig.enrollment, Span(der)).kind) == Int(Admission.ADMITTED)
    except refusal:
        return False


def _poll(mut rig: Rig[MemoryRecords], key: HostKey) raises -> PollRequest:
    """A `Poll` of the key's request, signed over the nonce the coordinator gave."""
    var id = key.key_hash()
    var challenge = rig.enrollment.poll(PollRequest(id.to_hex(), List[UInt8](), List[UInt8]()))
    return signed_poll(key, id, Span(challenge.nonce))


def _flag(listed: List[PendingEnrollment], id: String) -> Int:
    """0 when the request is not listed, 1 when it is listed as no duplicate claim, 2 when it is listed as one."""
    for i in range(len(listed)):
        if listed[i].request_id == id:
            if listed[i].duplicate_claim:
                return 2
            return 1
    return 0


def _listed(mut rig: Rig[MemoryRecords]) raises -> List[PendingEnrollment]:
    var response = list_pending(rig.enrollment, ListPendingRequest(0, "", False), rig.ops.records(), rig.clock.now_unix())
    return response.requests.copy()


# Proves: an approval whose key hash is not the request's (another request's, or the request's with its last bit flipped) is
# refused `key_mismatch` both times, writes no approval and no host, leaves the request pending, and is audited
# `enroll_approve_refused` by the operator about the host named, with the token and the request.
# Catches: a key hash not compared, compared by a prefix, or compared after the approval is written.
def test_approve_with_a_different_key_is_refused_and_audited() raises:
    var rig = Rig[MemoryRecords].memory()
    var one = HostKey.new()
    var two = HostKey.new()
    _post(rig, one, "machine-1")
    var before = len(rig.ops.entries())
    var flipped = one.key_hash().as_bytes()
    flipped[31] = flipped[31] ^ 0x01
    var near = KeyHash.from_bytes(Span(flipped)).value().to_hex()
    var wrong = List[String]()
    wrong.append(two.key_hash().to_hex())
    wrong.append(near)
    for i in range(len(wrong)):
        var input = approval(one, "s1")
        input.key_sha256 = wrong[i]
        assert_equal(_tried(rig, input), "key_mismatch")
    var view = rig.enrollment.store.request(one.key_hash(), NOW).value().copy()
    assert_equal(view.state, "pending")
    assert_false(Bool(rig.enrollment.store.enrolled_host(host_id("s1"))))
    assert_equal(len(rig.enrollment.store.recorded_approvals()), 0)
    var lines = _after(rig, before)
    assert_equal(len(lines), 2)
    var reason = String("key_mismatch; request ") + one.key_hash().to_hex()
    for i in range(len(lines)):
        _refused_line(lines[i], Optional[String]("s1"), reason)


# Proves: the id of one pending request with the key hash of another is refused `key_mismatch` both ways round, both stay
# pending, and the request's own pair approves.
# Catches: an approval looked up by the key hash alone, or by the request id alone.
def test_approval_with_another_requests_key_hash_is_refused() raises:
    var rig = Rig[MemoryRecords].memory()
    var one = HostKey.new()
    var two = HostKey.new()
    _post(rig, one, "machine-1")
    _post(rig, two, "machine-2")
    var crossed = approval(one, "s1")
    crossed.key_sha256 = two.key_hash().to_hex()
    assert_equal(_tried(rig, crossed), "key_mismatch")
    crossed = approval(two, "s1")
    crossed.key_sha256 = one.key_hash().to_hex()
    assert_equal(_tried(rig, crossed), "key_mismatch")
    assert_equal(len(rig.enrollment.store.pending(NOW)), 2)
    assert_equal(_tried(rig, approval(two, "s1")), "approved")


# Proves: an approval with the right key records the host id, role, services (a service named once), approver, time, reason
# and the claims of the request; the audit gets one `enroll_approve` entry by the operator about the host, whose reason is
# `request <id>; role storage; services kbf; claims machine_id=machine-1; new rack`; the host holds its role; nothing is
# listed as waiting any more; and the next poll issues a certificate that names the host id and the role.
# Catches: an approval that does not feed issuance, records the host id, role, services or approver wrongly, or audits
# without the operator's name.
def test_approval_with_the_right_key_records_host_role_services_and_approver() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _post(rig, key, "machine-1")
    var before = len(rig.ops.entries())
    var approved = approve(rig.enrollment, approval(key, "s1"), _none(), "operator")
    assert_equal(approved.host_id.as_str(), "s1")
    assert_false(approved.replaced)
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    _check(lines[0], "operator", "enroll_approve", Optional[String]("s1"), _approved_reason(key, "machine-1"))
    var recorded = rig.enrollment.store.recorded_approvals()
    assert_equal(len(recorded), 1)
    assert_true(recorded[0].request_id == key.key_hash())
    assert_equal(recorded[0].host_id, "s1")
    assert_equal(recorded[0].role, "storage")
    assert_equal(recorded[0].host_group, "")
    assert_equal(len(recorded[0].services), 1)
    assert_equal(recorded[0].services[0], "kbf")
    assert_false(recorded[0].replace)
    assert_equal(recorded[0].approver, "operator")
    assert_equal(recorded[0].approved_unix, NOW)
    assert_equal(recorded[0].reason, "new rack")
    assert_equal(recorded[0].claims.machine_id, "machine-1")
    assert_false(recorded[0].mac_nonce)
    assert_equal(rig.enrollment.store.enrolled_host(host_id("s1")).value().role.as_str(), "storage")
    assert_equal(len(_listed(rig)), 0)
    var issued = rig.enrollment.poll(_poll(rig, key))
    assert_equal(issued.state.value, PollState.POLL_STATE_ISSUED)
    assert_equal(issued.host_id, "s1")
    var admitted = identity_of(rig.enrollment, Span(issued.certificate_der))
    assert_equal(Int(admitted.kind), Int(Admission.ADMITTED))
    assert_equal(admitted.identity.value().host_id.as_str(), "s1")
    assert_equal(admitted.identity.value().role.as_str(), "storage")


# Proves: `replace` takes a host id from the key that holds it: without it the second key is refused `host_id_taken`; with it
# the approval is audited `enroll_replace`, the first key's certificate names the host no more, the second key is issued a
# different certificate that does.
# Catches: `replace` leaving the old host's certificate accepted, issuing for the old key, or going unaudited, and a host id
# taken without `replace`.
def test_replace_revokes_the_old_host_and_is_audited() raises:
    var rig = Rig[MemoryRecords].memory()
    var first = HostKey.new()
    var second = HostKey.new()
    var old = enrolled(rig, first, "machine-1", "s1")
    assert_true(_admitted(rig, old))
    _post(rig, second, "machine-2")
    assert_equal(_tried(rig, approval(second, "s1")), "host_id_taken")
    var before = len(rig.ops.entries())
    var replacing = approval(second, "s1")
    replacing.replace = True
    var approved = approve(rig.enrollment, replacing, _none(), "operator")
    assert_equal(approved.host_id.as_str(), "s1")
    assert_true(approved.replaced)
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    _check(lines[0], "operator", "enroll_replace", Optional[String]("s1"), _approved_reason(second, "machine-2"))
    assert_false(_admitted(rig, old))
    var issued = rig.enrollment.poll(_poll(rig, second))
    assert_equal(issued.state.value, PollState.POLL_STATE_ISSUED)
    assert_true(issued.certificate_der != old)
    var admitted = identity_of(rig.enrollment, Span(issued.certificate_der))
    assert_equal(Int(admitted.kind), Int(Admission.ADMITTED))
    assert_equal(admitted.identity.value().host_id.as_str(), "s1")


# Proves: a second host that presents a machine id another request has is listed as a duplicate claim (the first is not), a
# plain approval of it is refused `duplicate_claim` and audited with the host named, no host is written, and an explicit
# `replace` approves it.
# Catches: the `duplicate_claim` flag being cosmetic.
def test_duplicate_claim_request_needs_an_explicit_replace() raises:
    var rig = Rig[MemoryRecords].memory()
    var first = HostKey.new()
    var clone = HostKey.new()
    _post(rig, first, "machine-1")
    _post(rig, clone, "machine-1")
    var listed = _listed(rig)
    assert_equal(_flag(listed, first.key_hash().to_hex()), 1)
    assert_equal(_flag(listed, clone.key_hash().to_hex()), 2)
    var before = len(rig.ops.entries())
    assert_equal(_tried(rig, approval(clone, "s2")), "duplicate_claim")
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    _refused_line(lines[0], Optional[String]("s2"), String("duplicate_claim; request ") + clone.key_hash().to_hex())
    assert_false(Bool(rig.enrollment.store.enrolled_host(host_id("s2"))))
    var replacing = approval(clone, "s2")
    replacing.replace = True
    assert_equal(_tried(rig, replacing), "approved")


# Proves: each edge of the host id, role, service, request id, key hash and reason is refused with its own token (the host id
# `invalid_host_id`, the role `invalid_role`, a service `invalid_service`, the reason, the key hash and the request id
# `invalid_request`), each refusal is audited with the request it names (none for a request id that is no id) and changes
# nothing, and the longest valid values approve, a service named twice recorded once.
# Catches: a field's rule left to the store, or refused with another field's token.
def test_invalid_host_id_role_and_service_are_refused_with_their_own_tokens() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _post(rig, key, "machine-1")
    var id = key.key_hash().to_hex()
    var base = approval(key, "s1")
    var inputs = List[ApproveInput]()
    var tokens = List[String]()
    var hosts = List[String]()
    hosts.append(_repeat("a", 64))
    hosts.append("-s1")
    hosts.append("s1-")
    hosts.append("S1")
    hosts.append("s_1")
    hosts.append("")
    for i in range(len(hosts)):
        var input = base.copy()
        input.host_id = hosts[i]
        inputs.append(input^)
        tokens.append("invalid_host_id")
    var roles = List[String]()
    roles.append("")
    roles.append("1storage")
    roles.append("Storage")
    roles.append("storage-")
    roles.append(_repeat("a", 33))
    for i in range(len(roles)):
        var input = base.copy()
        input.role = roles[i]
        inputs.append(input^)
        tokens.append("invalid_role")
    var services = List[List[String]]()
    for name in ["kbf/x", "-kbf"]:
        var one = List[String]()
        one.append(String(name))
        services.append(one^)
    var with_empty = List[String]()
    with_empty.append("kbf")
    with_empty.append("")
    services.append(with_empty^)
    for i in range(len(services)):
        var input = base.copy()
        input.services = services[i].copy()
        inputs.append(input^)
        tokens.append("invalid_service")
    var reasons = List[String]()
    reasons.append("bad\nreason")
    reasons.append(_repeat("x", 257))
    for i in range(len(reasons)):
        var input = base.copy()
        input.reason = reasons[i]
        inputs.append(input^)
        tokens.append("invalid_request")
    var shouted = base.copy()
    shouted.key_sha256 = id.upper()
    inputs.append(shouted^)
    tokens.append("invalid_request")

    var before = len(rig.ops.entries())
    for i in range(len(inputs)):
        assert_equal(_tried(rig, inputs[i]), tokens[i], String("case ") + String(i))
    var lines = _after(rig, before)
    assert_equal(len(lines), len(tokens))
    for i in range(len(lines)):
        _refused_line(lines[i], Optional[String](), tokens[i] + "; request " + id)

    # A request id that is no id is refused, and audited without one.
    before = len(rig.ops.entries())
    var bad_ids = List[String]()
    bad_ids.append("not-hex")
    bad_ids.append(id.upper())
    bad_ids.append("")
    for i in range(len(bad_ids)):
        var input = base.copy()
        input.request_id = bad_ids[i]
        assert_equal(_tried(rig, input), "invalid_request")
    lines = _after(rig, before)
    assert_equal(len(lines), 3)
    for i in range(len(lines)):
        _refused_line(lines[i], Optional[String](), "invalid_request")

    assert_equal(rig.enrollment.store.request(key.key_hash(), NOW).value().state, "pending")
    assert_equal(len(rig.enrollment.store.recorded_approvals()), 0)

    # The longest host id, the longest role and reason, and a service named twice approve.
    var longest = base.copy()
    longest.host_id = _repeat("a", 63)
    longest.role = String("a") + _repeat("b", 31)
    longest.services = List[String]()
    longest.services.append("kbf")
    longest.services.append("kbf")
    longest.reason = _repeat("x", 256)
    assert_equal(_tried(rig, longest), "approved")
    var recorded = rig.enrollment.store.recorded_approvals()
    assert_equal(len(recorded), 1)
    assert_equal(len(recorded[0].services), 1)
    assert_equal(recorded[0].services[0], "kbf")
    assert_equal(token_of(EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_PENDING_FULL)), "pending_full")


# Proves: an unknown request is refused `unknown_request`, one no longer pending `not_pending`, a denied host id `denied`
# and a renewal named under another host id `invalid_host_id`; each is audited `enroll_approve_refused` with the token and
# the request, the renewal's with the host id named, and none of them writes a host (the denied host stays denied).
# Catches: a refusal of the store mapped to another token, or a refused approval that changes anything but the audit.
def test_every_refusal_of_the_store_is_audited_and_changes_nothing() raises:
    var rig = Rig[MemoryRecords].memory()
    var never = HostKey.new()
    assert_equal(_tried(rig, approval(never, "s9")), "unknown_request")

    var twice = HostKey.new()
    _post(rig, twice, "machine-2")
    assert_equal(_tried(rig, approval(twice, "s2")), "approved")
    assert_equal(_tried(rig, approval(twice, "s3")), "not_pending")

    var old = HostKey.new()
    var new = HostKey.new()
    _ = enrolled(rig, old, "machine-4", "s4")
    assert_true(deny(rig.enrollment.store, host_id("s4")))
    _post(rig, new, "machine-5")
    assert_equal(_tried(rig, approval(new, "s4")), "denied")

    var renewing = HostKey.new()
    _ = enrolled(rig, renewing, "machine-6", "s6")
    var renewal = enroll_request(renewing, "machine-6")
    renewal.renewal_of = "s6"
    _ = rig.enrollment.enroll(renewal^)
    var before = len(rig.ops.entries())
    assert_equal(_tried(rig, approval(renewing, "s7")), "invalid_host_id")
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    _refused_line(lines[0], Optional[String]("s7"), String("invalid_host_id; request ") + renewing.key_hash().to_hex())

    var refused = 0
    var all = rig.ops.entries()
    for i in range(len(all)):
        if all[i].action == "enroll_approve_refused":
            refused += 1
    assert_equal(refused, 4)
    for host in ["s3", "s7", "s9"]:
        assert_false(Bool(rig.enrollment.store.enrolled_host(host_id(String(host)))))
    assert_true(rig.enrollment.store.is_denied(host_id("s4")))


# Proves: a store whose read of the pending request fails, and then one whose lock fails, each answer `store_failed`
# (audited with the request and the host named), and neither leaves an approval behind: no approval is recorded and the
# request is still pending.
# Catches: a failure of the store answered as anything but `store_failed`, or one that leaves an approval behind.
def test_a_store_that_fails_refuses_store_failed_and_approves_nothing() raises:
    var records = MemoryRecords()
    var rig = Rig[MemoryRecords].over(records.copy(), NOW)
    var key = HostKey.new()
    _post(rig, key, "machine-1")
    var before = len(rig.ops.entries())
    # The read of the pending request (1), then the store's lock (2).
    for n in range(1, 3):
        records.fail_at(records.count() + n)
        assert_equal(_tried(rig, approval(key, "s1")), "store_failed", String("operation ") + String(n))
    var lines = _after(rig, before)
    assert_equal(len(lines), 2)
    for i in range(len(lines)):
        _refused_line(lines[i], Optional[String]("s1"), String("store_failed; request ") + key.key_hash().to_hex())
    assert_equal(len(rig.enrollment.store.recorded_approvals()), 0)
    assert_equal(rig.enrollment.store.request(key.key_hash(), NOW).value().state, "pending")
    assert_equal(_tried(rig, approval(key, "s1")), "approved")


# Proves: each error of the store's approval maps to the token its operator refusal has (unknown request, key mismatch, not
# pending, host id taken, denied, a renewal of another host and an approval that names the group a host is not in), and a
# Mac nonce refusal or a failure of the store is `store_failed`.
# Catches: a refusal of the store's own checks, found under its lock where the coordinator's read did not, mapped to
# another token.
def test_the_stores_own_refusals_keep_their_tokens() raises:
    assert_equal(token_of(approve_refusal_of(ApproveError.unknown_request())), "unknown_request")
    assert_equal(token_of(approve_refusal_of(ApproveError.key_mismatch())), "key_mismatch")
    assert_equal(token_of(approve_refusal_of(ApproveError.not_pending("Issued"))), "not_pending")
    assert_equal(token_of(approve_refusal_of(ApproveError.host_id_taken())), "host_id_taken")
    assert_equal(token_of(approve_refusal_of(ApproveError.denied())), "denied")
    assert_equal(token_of(approve_refusal_of(ApproveError.renewal_of_other_host())), "invalid_host_id")
    assert_equal(token_of(approve_refusal_of(ApproveError.duplicate_claim())), "duplicate_claim")
    assert_equal(token_of(approve_refusal_of(ApproveError.host_group_differs("web", "db"))), "host_group_differs")
    assert_equal(token_of(approve_refusal_of(ApproveError.of_nonce(MacNonceRefusal(MacNonceRefusal.USED)))), "store_failed")
    assert_equal(token_of(approve_refusal_of(ApproveError.of_store(EnrollStoreError.io("memory/serial", "gone")))), "store_failed")


# Proves: an approval's audit quotes the claims the host made, each named, the addresses joined by a comma, every character
# that is not printable ASCII written `?` and each claim cut at 64 bytes.
# Catches: a host's claims put in the audit as they came.
def test_an_approvals_audit_quotes_the_claims() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    var request = enroll_request(key, "unused")
    var addresses = List[String]()
    addresses.append("192.0.2.10")
    addresses.append("2001:db8::10")
    request.claims = Optional[Claims](Claims("m 1é", _repeat("D", 70), "", addresses^, "", "", ""))
    _ = rig.enrollment.enroll(request^)
    var before = len(rig.ops.entries())
    _ = approve(rig.enrollment, approval(key, "s1"), _none(), "operator")
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    var reason = String("request ") + key.key_hash().to_hex() + "; role storage; services kbf; claims machine_id=m?1? dmi_serial=" + _repeat("D", 64) + " addresses=192.0.2.10,2001:db8::10; new rack"
    _check(lines[0], "operator", "enroll_approve", Optional[String]("s1"), reason)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
