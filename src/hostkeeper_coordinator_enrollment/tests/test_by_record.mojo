# =============================================================================
# test_by_record.mojo -- approval by the host inventory: a record that names a role is the approval of the host it was
# entered for, so a request that matches it exactly, while its window is open, is approved with no `Approve` call, when it is
# posted and when the record is entered after it. The conditions that leave a request to an operator are
# test_by_record_waits.mojo's.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/enrollment/tests/by_record.rs: `one_exact_match_within_the_window_enrolls_with_no_
# approve_call`, `a_used_record_approves_nothing_again_and_a_second_request_is_a_duplicate_claim`, `a_match_after_the_window_
# is_pending_and_the_window_ends_at_its_end`, `two_matching_records_are_ambiguous_and_the_request_is_pending`, `the_bmc_mac_
# must_be_claimed_and_agree`, `a_mac_serial_match_approves`, `a_renewal_waits_for_an_operator`, `a_host_id_another_key_holds_
# leaves_the_request_pending` and `an_operator_approval_does_not_mark_the_record_used`; and, re-expressed, two tests that the
# Rust test makes through `AddRecord` (`a_record_added_after_the_request_was_posted_approves_it`, `a_contested_record_
# approves_neither_request_until_one_is_rejected`): the coordinator's `AddRecord` is `ops.add_record` followed by
# `approve_matching`, which these tests call. The windows are the record's `approve_until_unix` (a day after NOW, as a record
# added with no window asked for), judged at the enrollment's clock, which the test sets.
#
# Not ported:
# - by_record.rs `open_record_reopens_a_closed_record_and_approves_the_waiting_request` and `open_record_of_a_used_record_
#   is_refused_record_used`: `OpenRecord` is an operator service (step H11).
# - The log-line assertion of `a_host_id_another_key_holds_leaves_the_request_pending` (the log has no capture sink); its
#   outcomes are asserted.
# - by_record_repair.rs: the start-up repair of the auto approvals belongs to the Coordinator (step H9).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.platform import Platform
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.testing import NOW, HostKey, host_id
from hostkeeper_proto.agent import Claims, EnrollRequest, EnrollResponse, EnrollState, PollRequest, PollState
from hostkeeper_proto.enrollment import (
    InventoryMatch,
    ListPendingRequest,
    PendingEnrollment,
    RecordState,
    RejectRequest,
)

from hostkeeper_coordinator_enrollment.approve import approve
from hostkeeper_coordinator_enrollment.by_record import ByRecord, approve_matching
from hostkeeper_coordinator_enrollment.identity import Admission, identity_of
from hostkeeper_coordinator_enrollment.inventory_match import state_at
from hostkeeper_coordinator_enrollment.pending_list import list_pending
from hostkeeper_coordinator_enrollment.reject import reject
from hostkeeper_coordinator_enrollment.testing import Rig, approval, enroll_request, enrolled, mac_request, signed_poll

comptime DB1_DATA = "0c:c4:7a:00:00:02"
comptime DB1_BMC = "0c:c4:7a:00:00:01"
comptime DB2_DATA = "0c:c4:7a:00:00:12"
comptime DB3_DATA = "0c:c4:7a:00:00:22"
comptime DAY: UInt64 = 86_400


def _text(value: Optional[String]) -> String:
    if value:
        return String("some:") + value.value()
    return String("none")


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _record(host: String, role: String, data: List[String], bmc: String, serial: String, until: UInt64) -> InventoryRecord:
    """A record of `host` as `AddRecord` makes it: entered by the operator at NOW, no approval used it."""
    return InventoryRecord(
        host, role, "", data.copy(), bmc, serial, "", "operator", NOW, until, Optional[RecordUse](), Optional[Platform]()
    )


def _add(mut rig: Rig[MemoryRecords], host: String, data: List[String], bmc: String) raises:
    """Enters the storage host `host` with a window a day long from NOW."""
    rig.ops.add_record(_record(host, "storage", data, bmc, "", NOW + DAY))


def _claiming(key: HostKey, machine: String, addresses: List[String], bmc: String) raises -> EnrollRequest:
    var request = enroll_request(key, machine)
    request.claims = Optional[Claims](Claims(machine, "", "", addresses.copy(), "", "", bmc))
    return request^


def _post(mut rig: Rig[MemoryRecords], request: EnrollRequest) raises -> EnrollResponse:
    return rig.enrollment.enroll(request)


def _state(rig: Rig[MemoryRecords], key: HostKey) raises -> String:
    return rig.enrollment.store.request(key.key_hash(), rig.clock.now_unix()).value().state


def _host(rig: Rig[MemoryRecords], key: HostKey) raises -> String:
    """The host id the request was approved as, empty for none."""
    var view = rig.enrollment.store.request(key.key_hash(), rig.clock.now_unix()).value().copy()
    if view.host_id:
        return view.host_id.value().as_str()
    return String()


def _record_of(rig: Rig[MemoryRecords], host: String) raises -> InventoryRecord:
    var all = rig.ops.records()
    for i in range(len(all)):
        if all[i].host_id == host:
            return all[i].copy()
    raise Error(String("no record of ") + host)


def _record_state(rig: Rig[MemoryRecords], host: String) raises -> Int:
    return state_at(_record_of(rig, host), rig.clock.now_unix()).value


def _shown(mut rig: Rig[MemoryRecords], key: HostKey) raises -> PendingEnrollment:
    """The one pending request of `key`, as `Enrollment.List` shows it."""
    var hex = key.key_hash().to_hex()
    var response = list_pending(rig.enrollment, ListPendingRequest(0, "", False), rig.ops.records(), rig.clock.now_unix())
    for i in range(len(response.requests)):
        if response.requests[i].request_id == hex:
            return response.requests[i].copy()
    raise Error(String("request ") + hex + " is not listed")


def _none() -> Optional[HostGroups]:
    return Optional[HostGroups]()


def _poll(mut rig: Rig[MemoryRecords], key: HostKey) raises -> PollRequest:
    var id = key.key_hash()
    var challenge = rig.enrollment.poll(PollRequest(id.to_hex(), List[UInt8](), List[UInt8]()))
    return signed_poll(key, id, Span(challenge.nonce))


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


# Proves: a request that matches a record that names a role exactly, within its window, is approved by the coordinator when
# it is posted, with no `Approve` call: the answer is unspecified (poll it), the approval is the record's host id and role,
# bound to the SHA-256 of the request's key (that key's `Poll` is issued the certificate, and another key is not the host),
# no service is assigned, the approval is by `inventory` with the reason `approved by its inventory record db-1`, and the
# audit holds `enrollment.auto_approved` by `inventory` in the exact text, between the new request and the issue.
# Catches: an exact match left to an operator, an approval bound to a key other than the request's, an auto approval audited
# under another approver or text.
def test_one_exact_match_within_the_window_enrolls_with_no_approve_call() raises:
    var rig = Rig[MemoryRecords].memory()
    _add(rig, "db-1", _strings(DB1_DATA), DB1_BMC)
    var key = HostKey.new()
    var before = len(rig.ops.entries())

    var answer = _post(rig, _claiming(key, "m-1", _strings(DB1_DATA), DB1_BMC))

    assert_equal(answer.state.value, EnrollState.ENROLL_STATE_UNSPECIFIED)
    assert_equal(answer.request_id, key.key_hash().to_hex())
    assert_equal(_state(rig, key), "approved")
    assert_equal(_host(rig, key), "db-1")
    var role = rig.enrollment.store.host_role_for(host_id("db-1"), key.key_hash())
    assert_equal(role.value().as_str(), "storage")
    assert_false(Bool(rig.enrollment.store.host_role_for(host_id("db-1"), HostKey.new().key_hash())))
    var approvals = rig.enrollment.store.recorded_approvals()
    assert_equal(len(approvals), 1)
    assert_equal(approvals[0].approver, "inventory")
    assert_equal(approvals[0].host_id, "db-1")
    assert_equal(approvals[0].role, "storage")
    assert_equal(len(approvals[0].services), 0)
    assert_false(approvals[0].replace)
    assert_equal(approvals[0].approved_unix, NOW)
    assert_equal(approvals[0].reason, "approved by its inventory record db-1")

    var issued = rig.enrollment.poll(_poll(rig, key))
    assert_equal(issued.state.value, PollState.POLL_STATE_ISSUED)
    assert_equal(issued.host_id, "db-1")
    var admitted = identity_of(rig.enrollment, Span(issued.certificate_der))
    assert_equal(Int(admitted.kind), Int(Admission.ADMITTED))
    assert_equal(admitted.identity.value().host_id.as_str(), "db-1")
    assert_equal(admitted.identity.value().role.as_str(), "storage")

    var lines = _after(rig, before)
    assert_equal(len(lines), 3)
    var id = key.key_hash().to_hex()
    _check(lines[0], "coordinator", "enroll_requested", Optional[String](), String("request ") + id + "; round 0; pending")
    _check(
        lines[1],
        "inventory",
        "enrollment.auto_approved",
        Optional[String]("db-1"),
        String("request ")
        + id
        + "; record db-1; role storage; services none; claims machine_id=m-1 addresses="
        + DB1_DATA
        + "; approved by its inventory record db-1",
    )
    assert_equal(lines[2].by, "coordinator")
    assert_equal(lines[2].action, "enroll_issued")
    assert_equal(_text(lines[2].node_id), "some:db-1")
    assert_true(lines[2].reason.value().startswith(String("request ") + id + "; round 0; serial "))


# Proves: the approval uses the record: it is used by the request at the time, still inside its window, and a second request
# that claims the record's MAC is not approved by it but is a `duplicate_claim`, which still needs `Approve` with `replace`;
# the first key still holds the host id.
# Catches: a record that approves again after its use, or a second claim of an enrolled host's address taken for a new host.
def test_a_used_record_approves_nothing_again_and_a_second_request_is_a_duplicate_claim() raises:
    var rig = Rig[MemoryRecords].memory()
    _add(rig, "db-1", _strings(DB1_DATA), "")
    var first = HostKey.new()
    _ = _post(rig, _claiming(first, "m-1", _strings(DB1_DATA), ""))
    rig.clock.set(NOW + 5)

    var record = _record_of(rig, "db-1")
    assert_true(Bool(record.used))
    assert_equal(record.used.value().request_id, first.key_hash().to_hex())
    assert_equal(record.used.value().at_unix, NOW)
    assert_equal(record.approve_until_unix, NOW + DAY)
    assert_equal(_record_state(rig, "db-1"), RecordState.RECORD_STATE_USED)

    var second = HostKey.new()
    var answer = _post(rig, _claiming(second, "m-2", _strings(DB1_DATA), ""))
    assert_equal(answer.state.value, EnrollState.ENROLL_STATE_DUPLICATE_CLAIM)
    assert_equal(_state(rig, second), "duplicate_claim")
    assert_equal(_host(rig, second), "")
    assert_equal(rig.enrollment.store.enrolled_host(host_id("db-1")).value().role.as_str(), "storage")
    assert_equal(rig.enrollment.store.host_role_for(host_id("db-1"), first.key_hash()).value().as_str(), "storage")


# Proves: a request that matches the record after its window ended waits for an operator: pending, listed matched against a
# closed record with its end; the window is open while the time is before its end (one second before: approved) and closed
# at it.
# Catches: an off-by-one at the end of the window, or a closed record that approves.
def test_a_match_after_the_window_is_pending_and_the_window_ends_at_its_end() raises:
    var rig = Rig[MemoryRecords].memory()
    _add(rig, "db-1", _strings(DB1_DATA), "")
    _add(rig, "db-2", _strings(DB2_DATA), "")

    rig.clock.set(NOW + DAY - 1)
    var inside = HostKey.new()
    var answer = _post(rig, _claiming(inside, "m-1", _strings(DB1_DATA), ""))
    assert_equal(answer.state.value, EnrollState.ENROLL_STATE_UNSPECIFIED)
    assert_equal(_state(rig, inside), "approved")

    rig.clock.set(NOW + DAY)
    var at_the_end = HostKey.new()
    answer = _post(rig, _claiming(at_the_end, "m-2", _strings(DB2_DATA), ""))
    assert_equal(answer.state.value, EnrollState.ENROLL_STATE_PENDING)
    assert_equal(_state(rig, at_the_end), "pending")
    assert_equal(_host(rig, at_the_end), "")
    var shown = _shown(rig, at_the_end)
    assert_equal(shown.inventory_match.value, InventoryMatch.INVENTORY_MATCH_MATCHED)
    assert_equal(shown.record_host_id, "db-2")
    assert_equal(shown.record_state.value, RecordState.RECORD_STATE_CLOSED)
    assert_equal(shown.record_approve_until_unix, NOW + DAY)
    assert_equal(_record_state(rig, "db-2"), RecordState.RECORD_STATE_CLOSED)


# Proves: a request that claims the addresses of two records is ambiguous and waits for an operator, whatever the windows:
# it is listed ambiguous with both candidates, in order, and no record's state or window.
# Catches: an ambiguous request approved by one of its candidates, or shown as matched to one.
def test_two_matching_records_are_ambiguous_and_the_request_is_pending() raises:
    var rig = Rig[MemoryRecords].memory()
    _add(rig, "db-1", _strings(DB1_DATA), "")
    _add(rig, "db-2", _strings(DB2_DATA), "")
    var key = HostKey.new()

    var answer = _post(rig, _claiming(key, "m-1", _strings(DB1_DATA, DB2_DATA), ""))

    assert_equal(answer.state.value, EnrollState.ENROLL_STATE_PENDING)
    assert_equal(_state(rig, key), "pending")
    assert_equal(_host(rig, key), "")
    var shown = _shown(rig, key)
    assert_equal(shown.inventory_match.value, InventoryMatch.INVENTORY_MATCH_AMBIGUOUS)
    assert_equal(len(shown.candidate_host_ids), 2)
    assert_equal(shown.candidate_host_ids[0], "db-1")
    assert_equal(shown.candidate_host_ids[1], "db-2")
    assert_equal(shown.record_state.value, RecordState.RECORD_STATE_UNSPECIFIED)
    assert_equal(shown.record_approve_until_unix, 0)


# Proves: when the record holds a BMC MAC the request must claim it: a request that claims another BMC MAC does not match the
# record at all, one that claims none matches it without being exact and waits (the match for the operator is stricter than
# what the list shows), and one that claims the same BMC MAC, in any spelling, is approved.
# Catches: a BMC MAC that is not compared, a missing BMC claim taken as a mismatch, or one spelling of a MAC not equal to
# another.
def test_the_bmc_mac_must_be_claimed_and_agree() raises:
    var rig = Rig[MemoryRecords].memory()
    _add(rig, "db-1", _strings(DB1_DATA), DB1_BMC)
    _add(rig, "db-2", _strings(DB2_DATA), "0c:c4:7a:00:00:11")
    _add(rig, "db-3", _strings(DB3_DATA), "0c:c4:7a:00:00:21")

    var other = HostKey.new()
    _ = _post(rig, _claiming(other, "m-1", _strings(DB1_DATA), "0c:c4:7a:00:00:99"))
    assert_equal(_state(rig, other), "pending")
    assert_equal(_shown(rig, other).inventory_match.value, InventoryMatch.INVENTORY_MATCH_UNMATCHED)
    assert_equal(_record_state(rig, "db-1"), RecordState.RECORD_STATE_OPEN)

    var silent = HostKey.new()
    _ = _post(rig, _claiming(silent, "m-2", _strings(DB2_DATA), ""))
    assert_equal(_state(rig, silent), "pending")
    var shown = _shown(rig, silent)
    # Matched against an open record, and still waiting.
    assert_equal(shown.inventory_match.value, InventoryMatch.INVENTORY_MATCH_MATCHED)
    assert_equal(shown.record_state.value, RecordState.RECORD_STATE_OPEN)
    assert_equal(_record_state(rig, "db-2"), RecordState.RECORD_STATE_OPEN)

    var agreeing = HostKey.new()
    var answer = _post(rig, _claiming(agreeing, "m-3", _strings(DB3_DATA), "0C-C4-7A-00-00-21"))
    assert_equal(answer.state.value, EnrollState.ENROLL_STATE_UNSPECIFIED)
    assert_equal(_state(rig, agreeing), "approved")
    assert_equal(_host(rig, agreeing), "db-3")


# Proves: a Mac's request is approved by the record that holds its serial (letters compared without case), with no MAC to
# agree, as the host and role of the record, and the record is used.
# Catches: a Mac request left to an operator, or a serial compared with its case.
def test_a_mac_serial_match_approves() raises:
    var rig = Rig[MemoryRecords].memory()
    rig.ops.add_record(_record("mac-1", "build", List[String](), "", "C02XK1ABJG5J", NOW + DAY))
    var key = HostKey.new()
    var no_nonce = List[UInt8]()

    var answer = _post(rig, mac_request(key, "m-mac", "c02xk1abjg5j", Span(no_nonce)))

    assert_equal(answer.state.value, EnrollState.ENROLL_STATE_UNSPECIFIED)
    assert_equal(_state(rig, key), "approved")
    assert_equal(_host(rig, key), "mac-1")
    assert_equal(rig.enrollment.store.host_role_for(host_id("mac-1"), key.key_hash()).value().as_str(), "build")
    assert_equal(_record_state(rig, "mac-1"), RecordState.RECORD_STATE_USED)


# Proves: a record entered after the daemon posted its request approves it when the coordinator tries the pending requests
# that match the new record (`approve_matching`): the request is approved as the record's host and the record is used, and
# the daemon's next poll is issued.
# Catches: a request that waits for ever because its record came second.
def test_a_record_added_after_the_request_was_posted_approves_it() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    var answer = _post(rig, _claiming(key, "m-1", _strings(DB1_DATA), ""))
    assert_equal(answer.state.value, EnrollState.ENROLL_STATE_PENDING)
    var before = len(rig.ops.entries())

    var record = _record("db-1", "storage", _strings(DB1_DATA), "", "", NOW + DAY)
    rig.ops.add_record(record.copy())
    var tried = approve_matching(rig.enrollment, record, _none(), rig.ops.records(), NOW)

    assert_equal(len(tried), 1)
    assert_equal(Int(tried[0].kind), Int(ByRecord.APPROVED))
    assert_equal(_state(rig, key), "approved")
    assert_equal(_host(rig, key), "db-1")
    assert_equal(_record_state(rig, "db-1"), RecordState.RECORD_STATE_USED)
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    assert_equal(lines[0].action, "enrollment.auto_approved")
    assert_equal(rig.enrollment.poll(_poll(rig, key)).state.value, PollState.POLL_STATE_ISSUED)


# Proves: two pending requests that match one record contest it, so neither is approved by it (entering the record tries both
# and neither wins), each is listed contested by the other with the record open; once an operator rejects one, the other,
# posted again, is approved.
# Catches: a contested record that approves one of its requests, or a contest that outlives the rejection.
def test_a_contested_record_approves_neither_request_until_one_is_rejected() raises:
    var rig = Rig[MemoryRecords].memory()
    var first = HostKey.new()
    var second = HostKey.new()
    _ = _post(rig, _claiming(first, "m-1", _strings(DB1_DATA), ""))
    _ = _post(rig, _claiming(second, "m-2", _strings(DB1_DATA), ""))

    # Both waited before the record was entered; entering it tries both, and neither wins.
    var record = _record("db-1", "storage", _strings(DB1_DATA), "", "", NOW + DAY)
    rig.ops.add_record(record.copy())
    var tried = approve_matching(rig.enrollment, record, _none(), rig.ops.records(), NOW)

    assert_equal(len(tried), 2)
    for i in range(len(tried)):
        assert_equal(Int(tried[i].kind), Int(ByRecord.WAITS))
    assert_equal(_state(rig, first), "pending")
    assert_equal(_state(rig, second), "pending")
    var shown = _shown(rig, first)
    assert_equal(len(shown.contested_by), 1)
    assert_equal(shown.contested_by[0], second.key_hash().to_hex())
    assert_equal(shown.record_state.value, RecordState.RECORD_STATE_OPEN)
    assert_equal(_record_state(rig, "db-1"), RecordState.RECORD_STATE_OPEN)

    _ = reject(rig.enrollment, RejectRequest(second.key_hash().to_hex(), ""), "operator")
    var again = _post(rig, _claiming(first, "m-1", _strings(DB1_DATA), ""))

    assert_equal(again.state.value, EnrollState.ENROLL_STATE_UNSPECIFIED)
    assert_equal(_state(rig, first), "approved")
    assert_equal(_host(rig, first), "db-1")


# Proves: a renewal is never approved by a record, even one that matches it exactly in an open window: it waits for an
# operator, who approves it as the host it renews; the record stays open.
# Catches: a renewal approved under the host id of a record it matches.
def test_a_renewal_waits_for_an_operator() raises:
    var rig = Rig[MemoryRecords].memory()
    var renewing = HostKey.new()
    _ = enrolled(rig, renewing, "m-renew", "s6")
    _add(rig, "db-1", _strings(DB1_DATA), "")
    var renewal = _claiming(renewing, "m-renew", _strings(DB1_DATA), "")
    renewal.renewal_of = "s6"

    var answer = _post(rig, renewal)

    assert_equal(answer.state.value, EnrollState.ENROLL_STATE_PENDING)
    assert_equal(_state(rig, renewing), "pending")
    assert_equal(_record_state(rig, "db-1"), RecordState.RECORD_STATE_OPEN)


# Proves: a host id another key holds is not taken by a record: the store refuses the approval, the request stays pending,
# nothing is audited as an auto approval (the only entry is the new request), and the record stays open and unused.
# Catches: a record that takes over an enrolled host's id, or a refused auto approval that audits or uses the record.
def test_a_host_id_another_key_holds_leaves_the_request_pending() raises:
    var rig = Rig[MemoryRecords].memory()
    var holder = HostKey.new()
    _ = enrolled(rig, holder, "m-holder", "db-1")
    _add(rig, "db-1", _strings(DB1_DATA), "")
    var key = HostKey.new()
    var before = len(rig.ops.entries())

    var answer = _post(rig, _claiming(key, "m-1", _strings(DB1_DATA), ""))

    assert_equal(answer.state.value, EnrollState.ENROLL_STATE_PENDING)
    assert_equal(_state(rig, key), "pending")
    assert_equal(_host(rig, key), "")
    assert_equal(_record_state(rig, "db-1"), RecordState.RECORD_STATE_OPEN)
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    assert_equal(lines[0].action, "enroll_requested")
    assert_equal(_shown(rig, key).record_state.value, RecordState.RECORD_STATE_OPEN)


# Proves: an approval an operator makes does not use the record, and the one host per host id keeps the record from approving
# a second key: a request that waited for lack of a BMC MAC is approved by the operator as the record's host id (the host id
# left empty), the record stays open and unused, and the request that then claims everything the record holds is a duplicate
# claim, the addresses being bound to the host the operator approved.
# Catches: an operator approval that marks a record used, or a record that approves a second key for the same host id.
def test_an_operator_approval_does_not_mark_the_record_used() raises:
    var rig = Rig[MemoryRecords].memory()
    _add(rig, "db-1", _strings(DB1_DATA), DB1_BMC)
    var silent = HostKey.new()
    _ = _post(rig, _claiming(silent, "m-1", _strings(DB1_DATA), ""))
    assert_equal(_state(rig, silent), "pending")

    var input = approval(silent, "")
    input.services = List[String]()
    input.reason = "checked by hand"
    var approved = approve(rig.enrollment, input, _none(), "operator")
    assert_equal(approved.host_id.as_str(), "db-1")
    var record = _record_of(rig, "db-1")
    assert_false(Bool(record.used))
    assert_equal(_record_state(rig, "db-1"), RecordState.RECORD_STATE_OPEN)

    var exact = HostKey.new()
    # The MACs are now bound to the host the operator approved: a duplicate claim, not approved.
    var answer = _post(rig, _claiming(exact, "m-2", _strings(DB1_DATA), DB1_BMC))
    assert_equal(answer.state.value, EnrollState.ENROLL_STATE_DUPLICATE_CLAIM)
    assert_equal(_state(rig, exact), "duplicate_claim")
    assert_equal(_host(rig, exact), "")
    assert_equal(_record_state(rig, "db-1"), RecordState.RECORD_STATE_OPEN)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
